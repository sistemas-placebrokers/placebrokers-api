-- Place Brokers PI4: lista de reserva até as 10h (regra aprovada em 21/12/2026; Anexo I, item 13; UC01 e UC08).
-- * Lista principal: quem chega até as 09h05 (antes era 09h). A roleta começa sozinha às 09h05.
-- * Lista de reserva: quem chega das 09h05 às 10h, ou antes disso com a roleta já iniciada pela recepção.
--   A reserva só recebe quando todos da lista principal já receberam 2 leads no dia; aí entra no fim da fila
--   e passa a receber junto com todos.
-- * Depois das 10h a chegada fica marcada, mas sem receber (apto = false). Se o admin liberar no botão "Apto",
--   o corretor entra como reserva (decisão de 21/12: quem chega tarde não passa na frente da reserva).
-- * Domingo continua sem roleta.
-- Aditivo: cria a coluna roleta_chegadas.reserva, troca roleta_registrar_chegada (passa a devolver reserva)
-- e troca roleta_distribuir (igual à 20261219_roleta_aceite_lead.sql, com as duas mudanças marcadas).
-- Rodar ANTES de publicar a API desta versão (ela lê a coluna reserva).
BEGIN;

ALTER TABLE public.roleta_chegadas ADD COLUMN IF NOT EXISTS reserva boolean NOT NULL DEFAULT false;

-- O tipo de retorno muda (coluna reserva), então a função é recriada.
DROP FUNCTION IF EXISTS public.roleta_registrar_chegada(uuid, uuid, timestamptz);

-- Marca a chegada do corretor (idempotente: marcar de novo devolve a mesma posição).
CREATE FUNCTION public.roleta_registrar_chegada(
  p_corretor uuid,
  p_por uuid,
  p_agora timestamptz DEFAULT now()
)
RETURNS TABLE (ordem integer, apto boolean, reserva boolean, chegou_em timestamptz, novo boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $func$
DECLARE
  v_local timestamp := p_agora AT TIME ZONE 'America/Recife';
  v_dia date := (p_agora AT TIME ZONE 'America/Recife')::date;
  v_ordem integer;
  v_apto boolean;
  v_reserva boolean;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.profiles p
     WHERE p.id = p_corretor AND p.cargo = 'corretor'::public.user_role
       AND p.ativo AND p.status::text = 'aprovado'
  ) THEN
    RAISE EXCEPTION 'CORRETOR_INVALIDO' USING ERRCODE = 'P0001';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('roleta:' || v_dia::text));

  RETURN QUERY
    SELECT c.ordem, c.apto, c.reserva, c.chegou_em, false
      FROM public.roleta_chegadas c
     WHERE c.dia = v_dia AND c.corretor_id = p_corretor;
  IF FOUND THEN RETURN; END IF;

  SELECT coalesce(max(c.ordem), 0) + 1 INTO v_ordem FROM public.roleta_chegadas c WHERE c.dia = v_dia;
  -- Principal: até 09h05, com a lista ainda aberta. Reserva: o resto. Recebe (apto): até as 10h.
  v_reserva := v_local::time >= time '09:05'
            OR EXISTS (SELECT 1 FROM public.roleta_dias d WHERE d.dia = v_dia);
  v_apto := extract(isodow FROM v_local) <> 7 AND v_local::time < time '10:00';

  INSERT INTO public.roleta_chegadas (dia, corretor_id, chegou_em, ordem, apto, reserva, marcado_por)
  VALUES (v_dia, p_corretor, p_agora, v_ordem, v_apto, v_reserva, p_por);

  RETURN QUERY SELECT v_ordem, v_apto, v_reserva, p_agora, true;
END;
$func$;

REVOKE ALL ON FUNCTION public.roleta_registrar_chegada(uuid, uuid, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.roleta_registrar_chegada(uuid, uuid, timestamptz) TO service_role;

-- Roleta: igual à 20261219_roleta_aceite_lead.sql, com duas mudanças marcadas (09h05 e reserva).
CREATE OR REPLACE FUNCTION public.roleta_distribuir(p_agora timestamptz DEFAULT now())
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $func$
DECLARE
  v_local timestamp := p_agora AT TIME ZONE 'America/Recife';
  v_dia date := (p_agora AT TIME ZONE 'America/Recife')::date;
  v_dow integer := extract(isodow FROM (p_agora AT TIME ZONE 'America/Recife'))::integer;
  v_abre time;
  v_lead record;
  v_corretor uuid;
  v_ordem integer;
  v_total integer := 0;
  v_prazo integer;
  v_reserva_liberada boolean;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('roleta:' || v_dia::text));
  SELECT r.prazo_aceite_min INTO v_prazo FROM public.roleta_regras r WHERE r.id;
  v_prazo := coalesce(v_prazo, 10);

  -- Prazo vencido sem aceite: o lead sai do corretor e volta para a roleta (qualquer hora do dia).
  -- Quem deixou vencer vai para o fim da fila (fila_seq novo) e o gerente é avisado pela API.
  FOR v_lead IN
    SELECT l.id, l.corretor_id FROM public.leads l
     WHERE l.aceite_ate IS NOT NULL AND l.aceite_ate <= p_agora
       AND l.status = 'novo'::public.lead_status AND l.corretor_id IS NOT NULL
     FOR UPDATE SKIP LOCKED
  LOOP
    UPDATE public.roleta_entregas
       SET venceu_em = p_agora, fila_seq = nextval('public.roleta_fila_seq')
     WHERE lead_id = v_lead.id AND corretor_id = v_lead.corretor_id AND aceito_em IS NULL AND venceu_em IS NULL;

    UPDATE public.leads
       SET corretor_id = NULL, atribuido_em = NULL, notificado_em = NULL, aceite_ate = NULL, atualizado_em = p_agora
     WHERE id = v_lead.id;

    INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao)
    SELECT v_lead.id, NULL, 'observacao',
           'Não foi aceito em ' || v_prazo || ' min por ' || coalesce(nullif(btrim(p.nome), ''), 'o corretor')
           || '. Voltou para a roleta.'
      FROM public.profiles p WHERE p.id = v_lead.corretor_id;
  END LOOP;

  IF v_dow = 7 THEN RETURN 0; END IF;
  v_abre := CASE WHEN v_dow = 6 THEN time '08:00' ELSE time '07:00' END;
  IF v_local::time < v_abre OR v_local::time >= time '18:00' THEN RETURN 0; END IF;

  -- Mudança 1: a lista principal fecha sozinha às 09h05 (antes 09h) se a recepção ainda não iniciou a roleta.
  IF NOT EXISTS (SELECT 1 FROM public.roleta_dias d WHERE d.dia = v_dia) THEN
    IF v_local::time >= time '09:05'
       AND EXISTS (SELECT 1 FROM public.roleta_chegadas c WHERE c.dia = v_dia AND c.apto) THEN
      INSERT INTO public.roleta_dias (dia, iniciada_em, iniciada_por) VALUES (v_dia, p_agora, NULL)
      ON CONFLICT (dia) DO NOTHING;
    ELSE
      RETURN 0;
    END IF;
  END IF;

  FOR v_lead IN
    SELECT l.id, l.empreendimento_id
      FROM public.leads l
     WHERE l.corretor_id IS NULL
       AND l.status = 'novo'::public.lead_status
       AND l.roleta_desde >= p_agora - interval '7 days'
       AND l.roleta_desde <= p_agora
     ORDER BY l.roleta_desde
     FOR UPDATE SKIP LOCKED
  LOOP
    -- Só quem tem foco no empreendimento recebe; sem empreendimento, fica com o admin.
    IF v_lead.empreendimento_id IS NULL THEN CONTINUE; END IF;

    -- Mudança 2: a reserva só recebe quando todos da lista principal (aptos) já receberam 2 leads no dia.
    -- Conta toda entrega do dia, aceita ou vencida. Calculado a cada lead, porque muda durante o laço.
    v_reserva_liberada := NOT EXISTS (
      SELECT 1 FROM public.roleta_chegadas c2
        JOIN public.profiles p2 ON p2.id = c2.corretor_id
       WHERE c2.dia = v_dia AND c2.apto AND NOT c2.reserva
         AND p2.ativo AND p2.cargo = 'corretor'::public.user_role AND p2.status::text = 'aprovado'
         AND (SELECT count(*) FROM public.roleta_entregas e
               WHERE e.dia = v_dia AND e.corretor_id = c2.corretor_id) < 2);

    SELECT c.corretor_id, c.ordem INTO v_corretor, v_ordem
      FROM public.roleta_chegadas c
      JOIN public.profiles p ON p.id = c.corretor_id
     WHERE c.dia = v_dia AND c.apto
       AND (NOT c.reserva OR v_reserva_liberada)
       AND p.ativo AND p.cargo = 'corretor'::public.user_role AND p.status::text = 'aprovado'
       AND EXISTS (
             SELECT 1 FROM public.corretor_focos f
              WHERE f.corretor_id = c.corretor_id AND f.empreendimento_id = v_lead.empreendimento_id)
     -- Fila única: quem não recebeu hoje vem primeiro (na ordem de chegada); depois, quem recebeu (ou deixou
     -- vencer) há mais tempo. Quem foi pulado por falta de foco mantém a vez. A reserva chegou depois, então
     -- entra no fim da ordem de chegada e, liberada, recebe antes de quem já recebeu hoje.
     ORDER BY (SELECT max(e.fila_seq) FROM public.roleta_entregas e
                WHERE e.dia = v_dia AND e.corretor_id = c.corretor_id) NULLS FIRST,
              c.ordem
     LIMIT 1;

    IF v_corretor IS NULL THEN CONTINUE; END IF;

    UPDATE public.leads
       SET corretor_id = v_corretor, atribuido_em = p_agora, roleta_dia = v_dia,
           roleta_corretor_id = v_corretor, roleta_seq = nextval('public.roleta_entrega_seq'),
           aceite_ate = p_agora + make_interval(mins => v_prazo), notificado_em = NULL
     WHERE id = v_lead.id;

    INSERT INTO public.roleta_entregas (lead_id, corretor_id, dia, entregue_em, prazo_ate)
    VALUES (v_lead.id, v_corretor, v_dia, p_agora, p_agora + make_interval(mins => v_prazo));

    INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao)
    VALUES (v_lead.id, NULL, 'observacao',
            'Recebido pela roleta (nº ' || v_ordem || ' da lista de chegada). Prazo para aceitar: ' || v_prazo || ' min.');

    v_total := v_total + 1;
    v_corretor := NULL;
  END LOOP;

  RETURN v_total;
END;
$func$;

REVOKE ALL ON FUNCTION public.roleta_distribuir(timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.roleta_distribuir(timestamptz) TO service_role;

NOTIFY pgrst, 'reload schema';

COMMIT;
