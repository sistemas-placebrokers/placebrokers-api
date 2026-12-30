-- Place Brokers PI4: lead parado, painel em lotes e retorno com justificativa (regra aprovada em 21/12/2026;
-- Anexo I, melhoria b; casos de uso UC06 e UC07). Também liga as 72 horas do corretor desativado (UC05).
-- * Movimentação: qualquer alteração no lead, anotação no histórico, visita, cliente ou venda ligados a ele.
--   Atualiza leads.movimentado_em por gatilho, venha da API ou direto do Supabase. Domingos contam.
-- * 48 horas sem movimentação: o corretor é avisado (painel_avisar_parados, chamada pela API; o aviso sai das
--   07h às 21h). 72 horas: o lead entra na fila do painel. Só é publicado quem foi avisado há 24 horas ou mais.
-- * Lotes às 8h, 11h e 14h (seg a sáb), primeiro os parados há mais tempo, até o limite do dia. Com 20 por dia
--   saem 7, 7 e 6; o que passar fica para o dia seguinte. Enquanto não é publicado, o lead continua com o corretor:
--   se ele movimentar, o lead sai da fila.
-- * A contagem fica suspensa até a data (no máximo 30 dias) quando há retorno com nota escrita pelo corretor
--   ou visita futura agendada. Depois da data voltam a contar as 72 horas.
-- * Ficam fora: lead sem corretor (na roleta ou com o gerente), esperando aceite, convertido, perdido, com venda
--   pendente ou confirmada, e o que o próprio corretor cadastrou (enquanto estiver com ele).
-- * Publicado, o lead sai do corretor (leads.no_painel_desde), e o cliente ligado a ele sai da carteira
--   (clientes.corretor_id nulo). Quem pega primeiro fica com o lead, com limite por dia. Quem perdeu não pega de volta.
-- * Lead do painel que o admin atribui na mão, ou cujo cliente volta pelo site, sai do painel sozinho.
-- * A contagem dos leads atuais começa quando esta migração roda: ninguém perde lead sem o aviso de 48 horas.
-- * Limites em roleta_regras (painel_limite_dia, painel_limite_corretor), alterados na tela por admin e diretor.
-- Aditivo: cria colunas, uma tabela, funções e gatilhos. Não troca nenhuma função da roleta.
-- Rodar DEPOIS da 20261221_corretor_desativado_roleta_equipe.sql e ANTES de publicar a API desta versão.
BEGIN;

ALTER TABLE public.leads ADD COLUMN IF NOT EXISTS movimentado_em timestamptz NOT NULL DEFAULT now();
ALTER TABLE public.leads ADD COLUMN IF NOT EXISTS parado_avisado_em timestamptz;
ALTER TABLE public.leads ADD COLUMN IF NOT EXISTS no_painel_desde timestamptz;
CREATE INDEX IF NOT EXISTS leads_no_painel_idx ON public.leads (no_painel_desde) WHERE no_painel_desde IS NOT NULL;

ALTER TABLE public.roleta_regras ADD COLUMN IF NOT EXISTS painel_limite_dia integer NOT NULL DEFAULT 20
  CHECK (painel_limite_dia BETWEEN 1 AND 500);
ALTER TABLE public.roleta_regras ADD COLUMN IF NOT EXISTS painel_limite_corretor integer NOT NULL DEFAULT 2
  CHECK (painel_limite_corretor BETWEEN 1 AND 50);

-- Cliente de lead que está no painel não é de ninguém até alguém pegar.
ALTER TABLE public.clientes ALTER COLUMN corretor_id DROP NOT NULL;

-- Cada ida ao painel: de quem saiu, em que lote e quem pegou.
CREATE TABLE IF NOT EXISTS public.painel_publicacoes (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  lead_id uuid NOT NULL REFERENCES public.leads(id) ON DELETE CASCADE,
  corretor_anterior_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  dia date NOT NULL,
  lote smallint NOT NULL CHECK (lote BETWEEN 1 AND 3),
  parado_desde timestamptz NOT NULL,
  publicado_em timestamptz NOT NULL,
  avisado_em timestamptz,
  pego_por uuid REFERENCES public.profiles(id) ON DELETE SET NULL,
  pego_em timestamptz
);
CREATE INDEX IF NOT EXISTS painel_publicacoes_dia_idx ON public.painel_publicacoes (dia);
CREATE INDEX IF NOT EXISTS painel_publicacoes_lead_idx ON public.painel_publicacoes (lead_id);
CREATE INDEX IF NOT EXISTS painel_publicacoes_pego_idx ON public.painel_publicacoes (pego_por, pego_em);
ALTER TABLE public.painel_publicacoes ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.painel_publicacoes FROM anon, authenticated;

-- Alteração no próprio lead conta como movimentação, e o lead sai do painel quando ganha corretor,
-- muda de status ou volta para a roleta (cliente que voltou pelo site).
CREATE OR REPLACE FUNCTION public.leads_marca_movimentacao()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $func$
BEGIN
  IF NEW.movimentado_em IS NOT DISTINCT FROM OLD.movimentado_em
     AND (NEW.nome, NEW.email, NEW.telefone, NEW.mensagem, NEW.empreendimento_id, NEW.status, NEW.corretor_id)
         IS DISTINCT FROM
         (OLD.nome, OLD.email, OLD.telefone, OLD.mensagem, OLD.empreendimento_id, OLD.status, OLD.corretor_id) THEN
    NEW.movimentado_em := now();
  END IF;

  IF OLD.no_painel_desde IS NOT NULL
     AND (NEW.corretor_id IS NOT NULL OR NEW.status <> 'novo'::public.lead_status
          OR NEW.roleta_desde IS DISTINCT FROM OLD.roleta_desde) THEN
    NEW.no_painel_desde := NULL;
    -- No painel o lead fica fora da roleta ('-infinity'); ao sair, volta a ter uma data normal.
    IF NEW.roleta_desde = '-infinity' THEN NEW.roleta_desde := now(); END IF;
  END IF;
  RETURN NEW;
END;
$func$;

CREATE OR REPLACE TRIGGER leads_movimentacao
  BEFORE UPDATE ON public.leads
  FOR EACH ROW EXECUTE FUNCTION public.leads_marca_movimentacao();

-- Histórico, visita, cliente e venda ligados ao lead também contam.
CREATE OR REPLACE FUNCTION public.marca_movimentacao_do_lead()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $func$
DECLARE
  v_leads uuid[];
BEGIN
  IF TG_TABLE_NAME = 'agendamentos' THEN
    v_leads := ARRAY[NEW.lead_id, NEW.lead_origem_id, (SELECT c.lead_id FROM public.clientes c WHERE c.id = NEW.cliente_id)];
  ELSIF TG_TABLE_NAME = 'vendas' THEN
    v_leads := ARRAY[(SELECT c.lead_id FROM public.clientes c WHERE c.id = NEW.cliente_id)];
  ELSE -- lead_atividades e clientes
    v_leads := ARRAY[NEW.lead_id];
  END IF;
  UPDATE public.leads SET movimentado_em = greatest(movimentado_em, now()) WHERE id = ANY (v_leads);
  RETURN NULL;
END;
$func$;

REVOKE ALL ON FUNCTION public.marca_movimentacao_do_lead() FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE TRIGGER lead_atividades_movimentacao
  AFTER INSERT OR UPDATE OF tipo, descricao, proximo_contato_em ON public.lead_atividades
  FOR EACH ROW EXECUTE FUNCTION public.marca_movimentacao_do_lead();
CREATE OR REPLACE TRIGGER agendamentos_movimentacao
  AFTER INSERT OR UPDATE OF tipo, data_hora, status, local, observacoes, empreendimento_id, interesse_apos_visita ON public.agendamentos
  FOR EACH ROW EXECUTE FUNCTION public.marca_movimentacao_do_lead();
CREATE OR REPLACE TRIGGER clientes_movimentacao
  AFTER INSERT OR UPDATE OF nome, email, telefone, observacoes ON public.clientes
  FOR EACH ROW EXECUTE FUNCTION public.marca_movimentacao_do_lead();
CREATE OR REPLACE TRIGGER vendas_movimentacao
  AFTER INSERT OR UPDATE OF status, valor ON public.vendas
  FOR EACH ROW EXECUTE FUNCTION public.marca_movimentacao_do_lead();

-- Leads que podem ir ao painel e desde quando a contagem de cada um corre.
CREATE OR REPLACE FUNCTION public.leads_em_contagem()
RETURNS TABLE (lead_id uuid, corretor_id uuid, desde timestamptz, avisado_em timestamptz)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $func$
  SELECT l.id, l.corretor_id, greatest(l.movimentado_em, retorno.ate, visita.ate), l.parado_avisado_em
    FROM public.leads l
    -- Retorno com nota, marcado desde que o lead está com este corretor. A frase é a que a API grava
    -- quando o lembrete vem sem nota (NOTA_PADRAO_RETORNO, em leadAtividadeService.js).
    LEFT JOIN LATERAL (
      SELECT max(least(a.proximo_contato_em, a.criado_em + interval '30 days')) AS ate
        FROM public.lead_atividades a
       WHERE a.lead_id = l.id AND a.proximo_contato_em IS NOT NULL
         AND a.criado_em >= coalesce(l.atribuido_em, l.criado_em)
         AND btrim(a.descricao) <> 'Pediu para retornar em outro horário.') retorno ON true
    LEFT JOIN LATERAL (
      SELECT max(least(g.data_hora, g.atualizado_em + interval '30 days')) AS ate
        FROM public.agendamentos g
       WHERE g.status IN ('agendado'::public.agendamento_status, 'confirmado'::public.agendamento_status)
         AND (g.lead_id = l.id OR g.lead_origem_id = l.id
              OR g.cliente_id IN (SELECT c.id FROM public.clientes c WHERE c.lead_id = l.id))) visita ON true
   WHERE l.corretor_id IS NOT NULL
     AND l.status IN ('novo'::public.lead_status, 'em_atendimento'::public.lead_status)
     AND NOT (l.aceite_ate IS NOT NULL AND l.status = 'novo'::public.lead_status)
     -- Cadastrado pelo próprio corretor: nasce já atribuído a ele. Repassado depois, conta como os outros.
     AND NOT (l.origem = 'corretor' AND l.atribuido_em <= l.criado_em + interval '1 minute')
     AND NOT EXISTS (
           SELECT 1 FROM public.clientes c JOIN public.vendas v ON v.cliente_id = c.id
            WHERE c.lead_id = l.id AND v.status <> 'recusada'::public.venda_status);
$func$;

REVOKE ALL ON FUNCTION public.leads_em_contagem() FROM PUBLIC, anon, authenticated;

-- Aviso de 48 horas: marca e devolve os leads a avisar, uma vez por contagem. De noite espera as 07h, o que
-- não atrasa o painel: quem completa 48 horas de madrugada só poderia sair no lote das 8h do dia seguinte.
CREATE OR REPLACE FUNCTION public.painel_avisar_parados(p_agora timestamptz DEFAULT now())
RETURNS TABLE (lead_id uuid, corretor_id uuid, nome text, empreendimento text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $func$
DECLARE
  v_hora time := (p_agora AT TIME ZONE 'America/Recife')::time;
BEGIN
  IF v_hora < time '07:00' OR v_hora >= time '21:00' THEN RETURN; END IF;
  RETURN QUERY
  UPDATE public.leads l
     SET parado_avisado_em = p_agora
    FROM public.leads_em_contagem() c
   WHERE l.id = c.lead_id
     AND c.desde <= p_agora - interval '48 hours'
     AND (l.parado_avisado_em IS NULL OR l.parado_avisado_em < c.desde)
  RETURNING l.id, l.corretor_id, l.nome, (SELECT e.nome FROM public.empreendimentos e WHERE e.id = l.empreendimento_id);
END;
$func$;

REVOKE ALL ON FUNCTION public.painel_avisar_parados(timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.painel_avisar_parados(timestamptz) TO service_role;

-- Publica o lote do horário (1 = 8h, 2 = 11h, 3 = 14h), uma vez por lote. Devolve quantos leads saíram.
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
  IF v_lote IS NULL OR extract(isodow FROM v_local) = 7 THEN RETURN 0; END IF;

  PERFORM pg_advisory_xact_lock(hashtext('painel:publicar'));
  IF EXISTS (SELECT 1 FROM public.painel_publicacoes p WHERE p.dia = v_dia AND p.lote = v_lote) THEN RETURN 0; END IF;

  SELECT r.painel_limite_dia - (SELECT count(*) FROM public.painel_publicacoes p WHERE p.dia = v_dia)
    INTO v_vagas FROM public.roleta_regras r WHERE r.id;

  FOR v_lead IN
    SELECT c.lead_id, c.corretor_id, c.desde
      FROM public.leads_em_contagem() c
     WHERE c.desde <= p_agora - interval '72 hours'
       AND c.avisado_em >= c.desde AND c.avisado_em <= p_agora - interval '24 hours'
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

REVOKE ALL ON FUNCTION public.painel_publicar(timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.painel_publicar(timestamptz) TO service_role;

-- "Peguei". Devolve: 'pego'; 'ja_foi' (outro pegou antes ou o lead saiu do painel); 'era_seu' (quem perdeu
-- não pega de volta); 'limite' (já pegou o máximo do dia).
CREATE OR REPLACE FUNCTION public.painel_pegar(p_lead_id uuid, p_corretor_id uuid, p_agora timestamptz DEFAULT now())
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $func$
DECLARE
  v_no_painel boolean;
  v_dia date := (p_agora AT TIME ZONE 'America/Recife')::date;
BEGIN
  -- Dois leads tocados ao mesmo tempo pelo mesmo corretor não passam do limite.
  PERFORM pg_advisory_xact_lock(hashtext('painel:' || p_corretor_id::text));
  -- Dois corretores no mesmo lead: o segundo espera aqui e encontra o lead fora do painel.
  SELECT l.no_painel_desde IS NOT NULL INTO v_no_painel FROM public.leads l WHERE l.id = p_lead_id FOR UPDATE;
  IF v_no_painel IS NOT TRUE THEN RETURN 'ja_foi'; END IF;

  IF EXISTS (SELECT 1 FROM public.painel_publicacoes p WHERE p.lead_id = p_lead_id AND p.corretor_anterior_id = p_corretor_id) THEN
    RETURN 'era_seu';
  END IF;
  IF (SELECT count(*) FROM public.painel_publicacoes p
       WHERE p.pego_por = p_corretor_id AND (p.pego_em AT TIME ZONE 'America/Recife')::date = v_dia)
     >= (SELECT r.painel_limite_corretor FROM public.roleta_regras r WHERE r.id) THEN
    RETURN 'limite';
  END IF;

  -- Como no aceite da roleta: em atendimento, com o contato liberado, e o gatilho tira o lead do painel.
  UPDATE public.leads
     SET corretor_id = p_corretor_id, status = 'em_atendimento'::public.lead_status,
         atribuido_em = p_agora, notificado_em = p_agora, atualizado_em = p_agora
   WHERE id = p_lead_id;

  UPDATE public.painel_publicacoes SET pego_por = p_corretor_id, pego_em = p_agora
   WHERE id = (SELECT max(p.id) FROM public.painel_publicacoes p WHERE p.lead_id = p_lead_id);

  -- O cliente e as visitas futuras ligados ao lead vêm junto.
  UPDATE public.clientes SET corretor_id = p_corretor_id WHERE lead_id = p_lead_id;
  UPDATE public.agendamentos a SET corretor_id = p_corretor_id
   WHERE a.cliente_id IN (SELECT c.id FROM public.clientes c WHERE c.lead_id = p_lead_id)
     AND a.status IN ('agendado'::public.agendamento_status, 'confirmado'::public.agendamento_status)
     AND a.data_hora >= p_agora;

  INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao)
  VALUES (p_lead_id, p_corretor_id, 'observacao', 'Pego no painel de leads.');
  RETURN 'pego';
END;
$func$;

REVOKE ALL ON FUNCTION public.painel_pegar(uuid, uuid, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.painel_pegar(uuid, uuid, timestamptz) TO service_role;

-- Lotes às 8h, 11h e 14h de Recife (11h, 14h e 17h UTC), seg a sáb.
DO $cron$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
    PERFORM cron.schedule('painel-publicar', '0 11,14,17 * * 1-6', 'SELECT public.painel_publicar();');
  END IF;
END
$cron$;

NOTIFY pgrst, 'reload schema';

COMMIT;
