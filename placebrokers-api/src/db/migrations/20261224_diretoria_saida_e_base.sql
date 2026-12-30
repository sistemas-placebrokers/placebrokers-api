-- Place Brokers PI4: diretoria do empreendimento, saída do lead e base para campanha (regras de 21 e 22/12/2026;
-- Anexo I, melhoria d; casos de uso UC12 e UC13).
-- * Diretoria do empreendimento: quando preenchida, a roleta só entrega os leads dele a corretores das equipes
--   dessa diretoria (com foco, como sempre). Vazia, nada muda. O painel de lead parado continua aberto a todos.
-- * Saída do lead: só o gerente marca (desistiu, sem renda, já comprou ou número errado). O lead vira "perdido", o que
--   já o tira da roleta e do painel. Se o cliente voltar e o lead reabrir, a saída é apagada (o histórico fica).
-- * Base: lista dos leads de um empreendimento ou segmento, por período de cadastro, para imprimir. Ficam de fora os
--   vendidos e as saídas "já comprou" e "número errado". O lead continua com o corretor, e entrar numa base não conta
--   como movimentação (não reinicia as 72 horas).
-- Aditivo: cria quatro colunas, uma tabela, três funções e um gatilho e troca roleta_distribuir (igual à
-- 20261222_roleta_reserva_por_foco.sql, com a mudança marcada). Rodar ANTES de publicar a API desta versão.
BEGIN;

ALTER TABLE public.empreendimentos ADD COLUMN IF NOT EXISTS diretoria_id uuid REFERENCES public.diretorias(id) ON DELETE SET NULL;
COMMENT ON COLUMN public.empreendimentos.diretoria_id IS 'Diretoria que recebe os leads deste empreendimento na roleta. Vazio = todas.';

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

  -- Feriado é como domingo, sem roleta.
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
    SELECT l.id, l.empreendimento_id, l.roleta_equipe_id,
           -- Mudança: empreendimento com diretoria só vai para os corretores dela. O lead preso a uma equipe já tem dono.
           (SELECT e.diretoria_id FROM public.empreendimentos e
             WHERE e.id = l.empreendimento_id AND l.roleta_equipe_id IS NULL) AS diretoria_id
      FROM public.leads l
     WHERE l.corretor_id IS NULL
       AND l.status = 'novo'::public.lead_status
       -- Lead que ficou com o gerente não entra na roleta (ele distribui na mão).
       AND l.aguardando_gerente_id IS NULL
       AND l.roleta_desde >= p_agora - interval '7 days'
       AND l.roleta_desde <= p_agora
     ORDER BY l.roleta_desde
     FOR UPDATE SKIP LOCKED
  LOOP
    -- Só quem tem foco no empreendimento recebe; sem empreendimento, fica com o admin.
    IF v_lead.empreendimento_id IS NULL THEN CONTINUE; END IF;

    -- A reserva recebe os leads de um empreendimento quando todos da lista principal (aptos) com foco
    -- nele já receberam 2 leads no dia, ou quando nenhum tem esse foco. Os 2 leads são de qualquer empreendimento,
    -- aceitos ou vencidos. Lead preso a uma equipe só espera a principal da mesma equipe.
    -- Calculado a cada lead, porque muda durante o laço.
    v_reserva_liberada := NOT EXISTS (
      SELECT 1 FROM public.roleta_chegadas c2
        JOIN public.profiles p2 ON p2.id = c2.corretor_id
       WHERE c2.dia = v_dia AND c2.apto AND NOT c2.reserva
         AND (v_lead.roleta_equipe_id IS NULL OR p2.equipe_id = v_lead.roleta_equipe_id)
         AND (v_lead.diretoria_id IS NULL
              OR p2.equipe_id IN (SELECT q.id FROM public.equipes q WHERE q.diretoria_id = v_lead.diretoria_id))
         AND EXISTS (
               SELECT 1 FROM public.corretor_focos f2
                WHERE f2.corretor_id = c2.corretor_id AND f2.empreendimento_id = v_lead.empreendimento_id)
         AND p2.ativo AND p2.cargo = 'corretor'::public.user_role AND p2.status::text = 'aprovado'
         AND (SELECT count(*) FROM public.roleta_entregas e
               WHERE e.dia = v_dia AND e.corretor_id = c2.corretor_id) < 2);

    SELECT c.corretor_id, c.ordem INTO v_corretor, v_ordem
      FROM public.roleta_chegadas c
      JOIN public.profiles p ON p.id = c.corretor_id
     WHERE c.dia = v_dia AND c.apto
       AND (NOT c.reserva OR v_reserva_liberada)
       -- Lead de corretor desativado só vai para corretor da mesma equipe.
       AND (v_lead.roleta_equipe_id IS NULL OR p.equipe_id = v_lead.roleta_equipe_id)
       AND (v_lead.diretoria_id IS NULL
            OR p.equipe_id IN (SELECT q.id FROM public.equipes q WHERE q.diretoria_id = v_lead.diretoria_id))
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

-- ---- Saída do lead ----

ALTER TABLE public.leads
  ADD COLUMN IF NOT EXISTS saida_motivo text CHECK (saida_motivo IN ('desistiu', 'sem_renda', 'ja_comprou', 'numero_errado')),
  ADD COLUMN IF NOT EXISTS saida_em timestamptz,
  ADD COLUMN IF NOT EXISTS saida_por uuid;

CREATE OR REPLACE FUNCTION public.leads_limpa_saida()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $func$
BEGIN
  NEW.saida_motivo := NULL;
  NEW.saida_em := NULL;
  NEW.saida_por := NULL;
  RETURN NEW;
END;
$func$;

CREATE OR REPLACE TRIGGER leads_saida
  BEFORE UPDATE ON public.leads
  FOR EACH ROW
  WHEN (OLD.saida_motivo IS NOT NULL AND NEW.status <> 'perdido'::public.lead_status)
  EXECUTE FUNCTION public.leads_limpa_saida();

-- Quem pode marcar (gerente do corretor) é conferido na API.
CREATE OR REPLACE FUNCTION public.marcar_saida_do_lead(p_lead_id uuid, p_gerente_id uuid, p_motivo text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $func$
DECLARE
  v_lead public.leads%ROWTYPE;
BEGIN
  SELECT * INTO v_lead FROM public.leads WHERE id = p_lead_id FOR UPDATE;
  IF v_lead.status = 'convertido'::public.lead_status THEN
    RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'PB_LEAD_CONVERTIDO';
  END IF;
  IF EXISTS (SELECT 1 FROM public.clientes c JOIN public.vendas v ON v.cliente_id = c.id
              WHERE c.lead_id = p_lead_id AND v.status = 'pendente'::public.venda_status) THEN
    RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'PB_VENDA_PENDENTE';
  END IF;

  UPDATE public.leads
     SET status = 'perdido'::public.lead_status, aceite_ate = NULL, atualizado_em = now(),
         saida_motivo = p_motivo, saida_em = now(), saida_por = p_gerente_id,
         -- Número errado é de outra pessoa: sai do lead para não juntar os dois cadastros depois.
         telefone = CASE WHEN p_motivo = 'numero_errado' THEN NULL ELSE telefone END
   WHERE id = p_lead_id;
  IF p_motivo = 'numero_errado' THEN
    UPDATE public.clientes SET telefone = NULL WHERE lead_id = p_lead_id;
  END IF;

  INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao)
  VALUES (p_lead_id, p_gerente_id, 'observacao', 'Saída do lead: ' || CASE p_motivo
    WHEN 'desistiu' THEN 'desistiu.' WHEN 'sem_renda' THEN 'sem renda.' WHEN 'ja_comprou' THEN 'já comprou.'
    ELSE 'número errado' || coalesce(' (' || v_lead.telefone || ')', '') || '.' END);
END;
$func$;

REVOKE ALL ON FUNCTION public.marcar_saida_do_lead(uuid, uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.marcar_saida_do_lead(uuid, uuid, text) TO service_role;

-- ---- Base para campanha ----

-- Quem gerou cada base, quando e com quais filtros. Os dados dos clientes não são copiados para cá.
CREATE TABLE IF NOT EXISTS public.bases (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  campanha text NOT NULL CHECK (char_length(campanha) BETWEEN 1 AND 80),
  empreendimento_id uuid REFERENCES public.empreendimentos(id) ON DELETE SET NULL,
  segmento text,
  de date NOT NULL,
  ate date NOT NULL,
  total integer NOT NULL DEFAULT 0,
  gerada_por uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  gerada_em timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.bases ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.bases FROM anon, authenticated;
GRANT ALL ON public.bases TO service_role;

-- p_corretores: os corretores de quem gera (equipe do gerente ou diretoria do diretor), definidos na API.
-- Devolve jsonb, e não linhas, porque o PostgREST corta as listas em 1.000. Sem lead no filtro, não registra nada.
CREATE OR REPLACE FUNCTION public.gerar_base(
  p_usuario_id uuid,
  p_corretores uuid[],
  p_campanha text,
  p_empreendimento_id uuid,
  p_segmento text,
  p_de date,
  p_ate date
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $func$
DECLARE
  v_lead record;
  v_linhas jsonb := '[]'::jsonb;
  v_base uuid;
BEGIN
  FOR v_lead IN
    SELECT l.id, l.nome, l.telefone, l.criado_em, l.movimentado_em, e.nome AS empreendimento, p.nome AS corretor
      FROM public.leads l
      JOIN public.empreendimentos e ON e.id = l.empreendimento_id
      JOIN public.profiles p ON p.id = l.corretor_id
     WHERE l.corretor_id = ANY (p_corretores)
       AND (p_empreendimento_id IS NULL OR e.id = p_empreendimento_id)
       AND (p_segmento IS NULL OR e.segmento = p_segmento)
       AND (l.criado_em AT TIME ZONE 'America/Recife')::date BETWEEN p_de AND p_ate
       AND l.telefone IS NOT NULL
       AND l.status <> 'convertido'::public.lead_status
       AND coalesce(l.saida_motivo, '') NOT IN ('ja_comprou', 'numero_errado')
       AND NOT EXISTS (SELECT 1 FROM public.clientes c JOIN public.vendas v ON v.cliente_id = c.id
                        WHERE c.lead_id = l.id AND v.status <> 'recusada'::public.venda_status)
     ORDER BY l.nome, l.id
     FOR UPDATE OF l
  LOOP
    v_linhas := v_linhas || jsonb_build_object('nome', v_lead.nome, 'telefone', v_lead.telefone,
      'empreendimento', v_lead.empreendimento, 'criadoEm', v_lead.criado_em, 'corretor', v_lead.corretor);
    INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao)
    VALUES (v_lead.id, p_usuario_id, 'observacao', 'Entrou na base da campanha "' || p_campanha || '".');
    -- O gatilho do histórico conta como movimentação; aqui não foi atendimento, então volta ao que era.
    UPDATE public.leads SET movimentado_em = v_lead.movimentado_em WHERE id = v_lead.id;
  END LOOP;

  IF jsonb_array_length(v_linhas) > 0 THEN
    INSERT INTO public.bases (campanha, empreendimento_id, segmento, de, ate, total, gerada_por)
    VALUES (p_campanha, p_empreendimento_id, p_segmento, p_de, p_ate, jsonb_array_length(v_linhas), p_usuario_id)
    RETURNING id INTO v_base;
  END IF;
  RETURN jsonb_build_object('id', v_base, 'leads', v_linhas);
END;
$func$;

REVOKE ALL ON FUNCTION public.gerar_base(uuid, uuid[], text, uuid, text, date, date) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.gerar_base(uuid, uuid[], text, uuid, text, date, date) TO service_role;

NOTIFY pgrst, 'reload schema';

COMMIT;
