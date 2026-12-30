-- Place Brokers PI4: feriado não conta (regra de 21/12/2026, complementa UC01, UC06 e UC07).
-- * No feriado não tem roleta: o lead novo espera a do próximo dia, como no domingo.
-- * No feriado a contagem do lead parado (48 e 72 horas) fica suspensa, o aviso não sai e o painel não publica.
--   O domingo continua contando nas 72 horas; só não tem roleta nem lote.
-- * Feriados nacionais, a Data Magna de Pernambuco (6/3) e os do Recife (São João, N. Sra. do Carmo e
--   N. Sra. da Conceição), até 2031. Carnaval, Quarta de Cinzas e Corpus Christi são ponto facultativo e não entram.
--   Para incluir ou tirar um dia:
--     INSERT INTO public.feriados (dia, nome) VALUES ('2027-02-09', 'Carnaval');
--     DELETE FROM public.feriados WHERE dia = '2027-02-09';
-- Cria uma tabela, uma coluna e uma função, e troca painel_avisar_parados, painel_publicar e roleta_distribuir
-- (iguais às de 20261222_lead_parado_painel.sql e 20261221_corretor_desativado_roleta_equipe.sql, mais o feriado).
-- Rodar DEPOIS da 20261222_lead_parado_painel.sql e ANTES de publicar a API desta versão.
BEGIN;

CREATE TABLE IF NOT EXISTS public.feriados (
  dia date PRIMARY KEY,
  nome text NOT NULL
);
ALTER TABLE public.feriados ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.feriados FROM anon, authenticated;

INSERT INTO public.feriados (dia, nome)
SELECT make_date(a, f.mes, f.d), f.nome
  FROM generate_series(2026, 2031) a
 CROSS JOIN (VALUES
   (1, 1, 'Confraternização Universal'), (3, 6, 'Data Magna de Pernambuco'), (4, 21, 'Tiradentes'),
   (5, 1, 'Dia do Trabalho'), (6, 24, 'São João'), (7, 16, 'Nossa Senhora do Carmo'),
   (9, 7, 'Independência do Brasil'), (10, 12, 'Nossa Senhora Aparecida'), (11, 2, 'Finados'),
   (11, 15, 'Proclamação da República'), (11, 20, 'Consciência Negra'),
   (12, 8, 'Nossa Senhora da Conceição'), (12, 25, 'Natal')) AS f(mes, d, nome)
UNION ALL
SELECT s::date, 'Sexta-feira Santa'
  FROM unnest(ARRAY['2027-03-26', '2028-04-14', '2029-03-30', '2030-04-19', '2031-04-11']) s
ON CONFLICT (dia) DO NOTHING;

-- Quando vencem p_horas contadas a partir de p_de, sem contar as horas de feriado (dia inteiro, em Recife).
CREATE OR REPLACE FUNCTION public.prazo_sem_feriado(p_de timestamptz, p_horas integer)
RETURNS timestamptz
LANGUAGE plpgsql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $func$
DECLARE
  v_fim timestamptz := p_de + make_interval(hours => p_horas);
  v_inicio timestamptz;
  v_dia date;
BEGIN
  FOR v_dia IN SELECT f.dia FROM public.feriados f WHERE f.dia >= (p_de AT TIME ZONE 'America/Recife')::date ORDER BY f.dia LOOP
    v_inicio := v_dia::timestamp AT TIME ZONE 'America/Recife';
    EXIT WHEN v_inicio >= v_fim;
    v_fim := v_fim + (v_inicio + interval '24 hours' - greatest(v_inicio, p_de));
  END LOOP;
  RETURN v_fim;
END;
$func$;

REVOKE ALL ON FUNCTION public.prazo_sem_feriado(timestamptz, integer) FROM PUBLIC, anon, authenticated;

-- A partir de quando o lead avisado pode ir ao painel (24 horas depois do aviso, sem feriado): é o que o corretor vê.
ALTER TABLE public.leads ADD COLUMN IF NOT EXISTS painel_a_partir_de timestamptz;
UPDATE public.leads SET painel_a_partir_de = public.prazo_sem_feriado(parado_avisado_em, 24)
 WHERE parado_avisado_em IS NOT NULL AND painel_a_partir_de IS NULL;

CREATE OR REPLACE FUNCTION public.painel_avisar_parados(p_agora timestamptz DEFAULT now())
RETURNS TABLE (lead_id uuid, corretor_id uuid, nome text, empreendimento text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $func$
DECLARE
  v_local timestamp := p_agora AT TIME ZONE 'America/Recife';
BEGIN
  IF v_local::time < time '07:00' OR v_local::time >= time '21:00'
     OR EXISTS (SELECT 1 FROM public.feriados f WHERE f.dia = v_local::date) THEN RETURN; END IF;
  RETURN QUERY
  UPDATE public.leads l
     SET parado_avisado_em = p_agora, painel_a_partir_de = public.prazo_sem_feriado(p_agora, 24)
    FROM public.leads_em_contagem() c
   WHERE l.id = c.lead_id
     AND public.prazo_sem_feriado(c.desde, 48) <= p_agora
     AND (l.parado_avisado_em IS NULL OR l.parado_avisado_em < c.desde)
  RETURNING l.id, l.corretor_id, l.nome, (SELECT e.nome FROM public.empreendimentos e WHERE e.id = l.empreendimento_id);
END;
$func$;

CREATE OR REPLACE FUNCTION public.painel_publicar(p_agora timestamptz DEFAULT now())
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $func$
DECLARE
  v_local timestamp := p_agora AT TIME ZONE 'America/Recife';
  v_dia date := (p_agora AT TIME ZONE 'America/Recife')::date;
  v_lote integer;
  v_vagas integer;
  v_lead record;
  v_total integer := 0;
BEGIN
  v_lote := CASE WHEN v_local::time >= time '14:00' THEN 3
                 WHEN v_local::time >= time '11:00' THEN 2
                 WHEN v_local::time >= time '08:00' THEN 1 END;
  IF v_lote IS NULL OR extract(isodow FROM v_local) = 7
     OR EXISTS (SELECT 1 FROM public.feriados f WHERE f.dia = v_dia) THEN RETURN 0; END IF;

  PERFORM pg_advisory_xact_lock(hashtext('painel:publicar'));
  IF EXISTS (SELECT 1 FROM public.painel_publicacoes p WHERE p.dia = v_dia AND p.lote = v_lote) THEN RETURN 0; END IF;

  SELECT r.painel_limite_dia - (SELECT count(*) FROM public.painel_publicacoes p WHERE p.dia = v_dia)
    INTO v_vagas FROM public.roleta_regras r WHERE r.id;

  FOR v_lead IN
    SELECT c.lead_id, c.corretor_id, c.desde
      FROM public.leads_em_contagem() c
     WHERE public.prazo_sem_feriado(c.desde, 72) <= p_agora
       AND c.avisado_em >= c.desde AND public.prazo_sem_feriado(c.avisado_em, 24) <= p_agora
     ORDER BY c.desde, c.lead_id
     -- Divide o que falta do dia pelos lotes que faltam: 20 viram 7, 7 e 6.
     LIMIT greatest(0, ceil(v_vagas::numeric / (4 - v_lote)))
  LOOP
    UPDATE public.leads l
       SET corretor_id = NULL, status = 'novo'::public.lead_status, atribuido_em = NULL, notificado_em = NULL,
           aceite_ate = NULL, atendido_antes = true, atualizado_em = p_agora, roleta_equipe_id = NULL,
           no_painel_desde = p_agora,
           -- Fora da roleta: ela só pega lead com roleta_desde nos últimos 7 dias.
           roleta_desde = '-infinity'
     -- O corretor pode ter movimentado o lead neste instante: aí ele continua com o corretor.
     WHERE l.id = v_lead.lead_id AND l.corretor_id = v_lead.corretor_id AND l.movimentado_em <= v_lead.desde;
    IF NOT FOUND THEN CONTINUE; END IF;

    UPDATE public.clientes c SET corretor_id = NULL WHERE c.lead_id = v_lead.lead_id;

    INSERT INTO public.painel_publicacoes (lead_id, corretor_anterior_id, dia, lote, parado_desde, publicado_em)
    VALUES (v_lead.lead_id, v_lead.corretor_id, v_dia, v_lote, v_lead.desde, p_agora);

    INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao)
    SELECT v_lead.lead_id, NULL, 'observacao',
           'Foi para o painel de leads: 72 horas sem movimentação com ' || coalesce(nullif(btrim(p.nome), ''), 'o corretor') || '.'
      FROM public.profiles p WHERE p.id = v_lead.corretor_id;

    v_total := v_total + 1;
  END LOOP;
  RETURN v_total;
END;
$func$;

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

  -- Mudança: feriado é como domingo, sem roleta.
  IF v_dow = 7 OR EXISTS (SELECT 1 FROM public.feriados f WHERE f.dia = v_dia) THEN RETURN 0; END IF;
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

NOTIFY pgrst, 'reload schema';

COMMIT;
