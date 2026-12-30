-- Place Brokers PI4: corretor desativado, os leads vão para a roleta da equipe (regra aprovada em 21/12/2026;
-- Anexo I, item 14; caso de uso UC05). Substitui a regra de 18/12, em que os leads voltavam para a fila geral.
-- * O gerente desativa o corretor (tela Equipe ou direto no Supabase: o gatilho é o mesmo).
-- * Leads abertos (novo e em atendimento) vão para a roleta da equipe desse gerente: só corretores da equipe,
--   pelos focos, marcados "já foi atendido antes" (leads.roleta_equipe_id). Seguem as regras da roleta
--   (horário, lista de chegada, reserva e aceite em 10 minutos), sempre dentro da equipe.
-- * Ninguém da equipe (ativo) com foco no empreendimento, ou lead sem empreendimento: o lead fica com o gerente,
--   que distribui na mão (leads.aguardando_gerente_id). O aviso ao gerente é da API.
-- * Convertidos, perdidos e com venda pendente continuam como hoje (ficam com o corretor).
-- * Corretor sem equipe, ou equipe sem gerente: os leads voltam para a fila geral, como antes.
-- * Cliente que volta pelo site com o corretor desativado continua indo para a fila geral (devolver_lead_roleta).
-- * Fica para depois (depende do painel de lead parado): 72 horas sem movimentar com o novo corretor.
-- Aditivo: cria duas colunas e uma função e troca devolver_lead_roleta, devolver_leads_corretor_desativado
-- e roleta_distribuir (igual à 20261221_roleta_lista_reserva.sql, com as duas mudanças marcadas).
-- Rodar DEPOIS da 20261221_roleta_lista_reserva.sql e ANTES de publicar a API desta versão.
BEGIN;

ALTER TABLE public.leads ADD COLUMN IF NOT EXISTS roleta_equipe_id uuid REFERENCES public.equipes(id) ON DELETE SET NULL;
ALTER TABLE public.leads ADD COLUMN IF NOT EXISTS aguardando_gerente_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL;
CREATE INDEX IF NOT EXISTS leads_aguardando_gerente_idx ON public.leads (aguardando_gerente_id)
  WHERE aguardando_gerente_id IS NOT NULL;

-- Devolver para a fila geral (cliente que volta, corretor sem equipe): igual à 20261219, e limpa a equipe e o gerente.
CREATE OR REPLACE FUNCTION public.devolver_lead_roleta(p_lead_id uuid, p_motivo text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $func$
BEGIN
  UPDATE public.leads
     SET corretor_id = NULL, status = 'novo'::public.lead_status, atribuido_em = NULL, notificado_em = NULL,
         aceite_ate = NULL, roleta_desde = now(), atendido_antes = true, atualizado_em = now(),
         roleta_equipe_id = NULL, aguardando_gerente_id = NULL
   WHERE id = p_lead_id;

  INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao)
  VALUES (p_lead_id, NULL, 'observacao', left(p_motivo, 2000));
END;
$func$;

REVOKE ALL ON FUNCTION public.devolver_lead_roleta(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.devolver_lead_roleta(uuid, text) TO service_role;

-- Lead do corretor desativado: roleta da equipe se alguém da equipe tem foco; senão, fica com o gerente.
-- Devolve 'equipe' ou 'gerente'.
CREATE OR REPLACE FUNCTION public.devolver_lead_equipe(p_lead_id uuid, p_equipe_id uuid, p_gerente_id uuid, p_quem text)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $func$
DECLARE
  v_emp uuid;
  v_tem_foco boolean;
BEGIN
  SELECT l.empreendimento_id INTO v_emp FROM public.leads l WHERE l.id = p_lead_id;
  v_tem_foco := v_emp IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.corretor_focos f
      JOIN public.profiles p ON p.id = f.corretor_id
     WHERE f.empreendimento_id = v_emp
       AND p.equipe_id = p_equipe_id AND p.ativo
       AND p.cargo = 'corretor'::public.user_role AND p.status::text = 'aprovado');

  UPDATE public.leads
     SET corretor_id = NULL, status = 'novo'::public.lead_status, atribuido_em = NULL, notificado_em = NULL,
         aceite_ate = NULL, roleta_desde = now(), atendido_antes = true, atualizado_em = now(),
         roleta_equipe_id = p_equipe_id,
         aguardando_gerente_id = CASE WHEN v_tem_foco THEN NULL ELSE p_gerente_id END
   WHERE id = p_lead_id;

  INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao)
  VALUES (p_lead_id, NULL, 'observacao', left(
    CASE WHEN v_tem_foco
         THEN 'Voltou para a roleta da equipe: ' || p_quem || ' foi desativado.'
         ELSE 'Ficou com o gerente para distribuir: ' || p_quem || ' foi desativado e ninguém da equipe tem foco no empreendimento.'
    END, 2000));

  RETURN CASE WHEN v_tem_foco THEN 'equipe' ELSE 'gerente' END;
END;
$func$;

REVOKE ALL ON FUNCTION public.devolver_lead_equipe(uuid, uuid, uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.devolver_lead_equipe(uuid, uuid, uuid, text) TO service_role;

-- Gatilho de desativação: igual à 20261218, trocando o destino dos leads.
CREATE OR REPLACE FUNCTION public.devolver_leads_corretor_desativado()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $func$
DECLARE
  v_quem text := coalesce(nullif(btrim(NEW.nome), ''), 'O corretor');
  v_equipe uuid;
  v_gerente uuid;
  v_lead record;
BEGIN
  SELECT e.id, e.gerente_id INTO v_equipe, v_gerente
    FROM public.equipes e WHERE e.id = coalesce(NEW.equipe_id, OLD.equipe_id);

  FOR v_lead IN
    SELECT l.id
      FROM public.leads l
     WHERE l.corretor_id = NEW.id
       AND l.status IN ('novo'::public.lead_status, 'em_atendimento'::public.lead_status)
       AND NOT EXISTS (
             SELECT 1 FROM public.clientes c JOIN public.vendas v ON v.cliente_id = c.id
              WHERE c.lead_id = l.id AND v.status = 'pendente'::public.venda_status)
     FOR UPDATE
  LOOP
    IF v_equipe IS NOT NULL AND v_gerente IS NOT NULL THEN
      PERFORM public.devolver_lead_equipe(v_lead.id, v_equipe, v_gerente, v_quem);
    ELSE
      PERFORM public.devolver_lead_roleta(v_lead.id, 'Voltou para a roleta: ' || v_quem || ' foi desativado.');
    END IF;
  END LOOP;
  RETURN NEW;
END;
$func$;

REVOKE ALL ON FUNCTION public.devolver_leads_corretor_desativado() FROM PUBLIC, anon, authenticated;

-- Roleta: igual à 20261221_roleta_lista_reserva.sql, com duas mudanças marcadas (lead com o gerente e equipe).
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

  -- A lista principal fecha sozinha às 09h05 se a recepção ainda não iniciou a roleta.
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
    SELECT l.id, l.empreendimento_id, l.roleta_equipe_id
      FROM public.leads l
     WHERE l.corretor_id IS NULL
       AND l.status = 'novo'::public.lead_status
       -- Mudança 1: lead que ficou com o gerente não entra na roleta (ele distribui na mão).
       AND l.aguardando_gerente_id IS NULL
       AND l.roleta_desde >= p_agora - interval '7 days'
       AND l.roleta_desde <= p_agora
     ORDER BY l.roleta_desde
     FOR UPDATE SKIP LOCKED
  LOOP
    -- Só quem tem foco no empreendimento recebe; sem empreendimento, fica com o admin.
    IF v_lead.empreendimento_id IS NULL THEN CONTINUE; END IF;

    -- A reserva só recebe quando todos da lista principal (aptos) já receberam 2 leads no dia.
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
       -- Mudança 2: lead de corretor desativado só vai para corretor da mesma equipe.
       AND (v_lead.roleta_equipe_id IS NULL OR p.equipe_id = v_lead.roleta_equipe_id)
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
