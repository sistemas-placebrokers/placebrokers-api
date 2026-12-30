-- Place Brokers PI4: conversa repetida na mesma etapa não segura o lead para sempre
-- (pedido do João em 24/12/2026; muda a regra de 23/12/2026, em 20261228_lead_parado_contato_real.sql).
-- Hoje, marcar "Conversei" a cada 72 horas renova o prazo sem fim, mesmo que o cliente nunca avance. Muda assim:
-- * O lead tem etapas que ele alcança: interesse (quer visitar ou pediu simulação), documentos, visita marcada e
--   visita realizada. Cada uma vale UMA vez, em qualquer ordem: tem cliente que visita antes de mandar documento.
-- * Na mesma etapa, só 2 conversas renovam as 72 horas. Da terceira em diante a conversa fica no histórico, mas o
--   prazo continua correndo e o lead vai para o painel.
-- * Alcançar uma etapa nova renova o prazo e dá mais 2 conversas (a que trouxe a etapa já é a primeira).
-- * Conversas nas 24 horas seguintes à que contou são a mesma conversa: renovam o prazo e não gastam outra.
-- * Retorno combinado só segura o lead se veio de uma conversa que renovou o prazo.
-- * Corretor novo, ou o gerente reabrindo com o mesmo, começa do zero. Venda decidida pelo gerente também.
-- * Ninguém perde lead por causa da troca: todos começam com 2 conversas livres. As etapas que o cliente já alcançou com o
--   corretor atual (visitas da agenda e respostas do "Conversei") são preenchidas aqui.
-- O limite (2) está aqui e em LIMITE_CONVERSAS, em src/services/leadService.js: mude os dois juntos.
-- Aditivo: cria quatro colunas, troca três funções e cria um gatilho.
-- Rodar DEPOIS da 20261228_lead_parado_contato_real.sql e ANTES de publicar a API desta versão (ela lê as colunas novas).
BEGIN;

ALTER TABLE public.lead_atividades ADD COLUMN IF NOT EXISTS etapa text CHECK (etapa IN ('interesse', 'documentos'));
ALTER TABLE public.leads ADD COLUMN IF NOT EXISTS etapas text[] NOT NULL DEFAULT '{}';
ALTER TABLE public.leads ADD COLUMN IF NOT EXISTS etapa_conversas smallint NOT NULL DEFAULT 0;
ALTER TABLE public.leads ADD COLUMN IF NOT EXISTS conversa_contada_em timestamptz;
COMMENT ON COLUMN public.leads.etapas IS 'Etapas já alcançadas com o corretor atual: interesse, documentos, visita_marcada, visita_realizada.';
COMMENT ON COLUMN public.leads.etapa_conversas IS 'Conversas que renovaram o prazo desde a última etapa alcançada (no máximo 2).';
COMMENT ON COLUMN public.leads.conversa_contada_em IS 'Quando foi a última conversa que contou no limite.';

-- Igual à 20261228, com a mudança marcada.
CREATE OR REPLACE FUNCTION public.leads_marca_movimentacao()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $func$
BEGIN
  IF NEW.corretor_id IS DISTINCT FROM OLD.corretor_id OR NEW.atribuido_em IS DISTINCT FROM OLD.atribuido_em THEN
    IF NEW.movimentado_em IS NOT DISTINCT FROM OLD.movimentado_em THEN NEW.movimentado_em := now(); END IF;
    NEW.tentativas := 0;
    -- Mudança: quem recebe o lead começa as etapas do zero.
    NEW.etapas := '{}';
    NEW.etapa_conversas := 0;
    NEW.conversa_contada_em := NULL;
  END IF;
  -- Lead encerrado que reabre recebe aviso novo antes de poder ir ao painel.
  IF OLD.status = 'perdido'::public.lead_status AND NEW.status <> 'perdido'::public.lead_status THEN
    NEW.parado_avisado_em := NULL;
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

CREATE OR REPLACE FUNCTION public.marca_movimentacao_do_lead()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $func$
DECLARE
  c_limite constant smallint := 2;
  v_leads uuid[];
  v_lead public.leads%ROWTYPE;
  v_quando timestamptz := now();
  v_etapa text;
  v_nova boolean;
  v_mesma_conversa boolean;
BEGIN
  IF TG_TABLE_NAME = 'lead_atividades' THEN
    IF NEW.resultado = 'nao_atendeu' THEN
      UPDATE public.leads SET tentativas = tentativas + 1 WHERE id = NEW.lead_id;
      RETURN NULL;
    END IF;
    v_leads := ARRAY[NEW.lead_id];
    v_etapa := NEW.etapa;
  ELSIF TG_TABLE_NAME = 'agendamentos' THEN
    v_leads := ARRAY[NEW.lead_id, NEW.lead_origem_id, (SELECT c.lead_id FROM public.clientes c WHERE c.id = NEW.cliente_id)];
    IF TG_OP = 'INSERT' THEN
      -- Visita marcada pela primeira vez: abre a etapa. O prazo não recomeça, porque a visita já segura o lead até a data.
      UPDATE public.leads
         SET etapas = etapas || 'visita_marcada'::text, etapa_conversas = 0, conversa_contada_em = NULL
       WHERE id = ANY (v_leads) AND NOT 'visita_marcada' = ANY (etapas);
      RETURN NULL;
    END IF;
    -- Vale a hora da visita, não a hora em que ela foi marcada como realizada.
    v_quando := least(now(), NEW.data_hora);
    v_etapa := 'visita_realizada';
  ELSE -- vendas: quem decide é o gerente, então recomeça sempre
    UPDATE public.leads
       SET movimentado_em = greatest(movimentado_em, now()), tentativas = 0, etapa_conversas = 0, conversa_contada_em = NULL
     WHERE id = (SELECT c.lead_id FROM public.clientes c WHERE c.id = NEW.cliente_id);
    RETURN NULL;
  END IF;

  FOR v_lead IN SELECT * FROM public.leads WHERE id = ANY (v_leads) FOR UPDATE LOOP
    v_nova := v_etapa IS NOT NULL AND NOT v_etapa = ANY (v_lead.etapas);
    v_mesma_conversa := TG_TABLE_NAME = 'lead_atividades' AND coalesce(now() < v_lead.conversa_contada_em + interval '24 hours', false);
    IF v_nova OR v_mesma_conversa OR v_lead.etapa_conversas < c_limite THEN
      UPDATE public.leads
         SET movimentado_em = greatest(movimentado_em, v_quando), tentativas = 0,
             etapas = CASE WHEN v_nova THEN etapas || v_etapa ELSE etapas END,
             etapa_conversas = CASE WHEN v_nova THEN 1 WHEN v_mesma_conversa THEN etapa_conversas ELSE etapa_conversas + 1 END,
             conversa_contada_em = CASE WHEN v_mesma_conversa AND NOT v_nova THEN conversa_contada_em ELSE now() END
       WHERE id = v_lead.id;
    ELSE
      -- Já usou as 2 conversas desta etapa: fica no histórico, e o prazo continua correndo.
      UPDATE public.leads SET tentativas = 0 WHERE id = v_lead.id;
    END IF;
  END LOOP;
  RETURN NULL;
END;
$func$;

DROP TRIGGER IF EXISTS agendamentos_etapa ON public.agendamentos;
CREATE TRIGGER agendamentos_etapa
  AFTER INSERT ON public.agendamentos
  FOR EACH ROW WHEN (NEW.status IN ('agendado'::public.agendamento_status, 'confirmado'::public.agendamento_status))
  EXECUTE FUNCTION public.marca_movimentacao_do_lead();

-- Igual à 20261228, com a mudança marcada.
CREATE OR REPLACE FUNCTION public.leads_em_contagem()
RETURNS TABLE (lead_id uuid, corretor_id uuid, desde timestamptz, avisado_em timestamptz)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $func$
  SELECT l.id, l.corretor_id,
         -- Teto de 30 dias a partir da última conversa, para retorno e para visita.
         least(greatest(l.movimentado_em, retorno.ate, visita.ate), l.movimentado_em + interval '30 days'),
         l.parado_avisado_em
    FROM public.leads l
    -- Retorno combinado numa conversa, marcado desde que o lead está com este corretor.
    LEFT JOIN LATERAL (
      SELECT max(a.proximo_contato_em) AS ate
        FROM public.lead_atividades a
       WHERE a.lead_id = l.id AND a.proximo_contato_em IS NOT NULL AND a.resultado = 'conversou'
         -- Mudança: conversa que não renovou o prazo é mais nova que a última movimentação, e não segura o lead.
         AND a.criado_em <= l.movimentado_em
         AND a.criado_em >= coalesce(l.atribuido_em, l.criado_em)) retorno ON true
    LEFT JOIN LATERAL (
      SELECT max(g.data_hora) AS ate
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

-- Etapas já alcançadas com o corretor atual. Não mexe no prazo nem na contagem de conversas.
UPDATE public.leads l
   SET etapas = ja.etapas
  FROM (
    SELECT x.lead_id, array_agg(DISTINCT x.etapa) AS etapas
      FROM (
        SELECT a.lead_id, CASE WHEN a.descricao IN ('Quer visitar.', 'Pediu simulação.') THEN 'interesse' ELSE 'documentos' END AS etapa, a.criado_em
          FROM public.lead_atividades a
         WHERE a.resultado = 'conversou' AND a.descricao IN ('Quer visitar.', 'Pediu simulação.', 'Vai mandar documentos.')
        UNION ALL
        SELECT v.lead_id, e.etapa, v.criado_em
          FROM (SELECT coalesce(g.lead_id, g.lead_origem_id, c.lead_id) AS lead_id, g.status, g.criado_em
                  FROM public.agendamentos g LEFT JOIN public.clientes c ON c.id = g.cliente_id) v
         CROSS JOIN LATERAL (VALUES ('visita_marcada', v.status IN ('agendado', 'confirmado', 'realizado')), ('visita_realizada', v.status = 'realizado')) AS e(etapa, vale)
         WHERE v.lead_id IS NOT NULL AND e.vale
      ) x
      JOIN public.leads d ON d.id = x.lead_id AND x.criado_em >= coalesce(d.atribuido_em, d.criado_em)
     GROUP BY x.lead_id
  ) ja
 WHERE l.id = ja.lead_id AND l.etapas = '{}' AND l.status IN ('novo', 'em_atendimento');

REVOKE ALL ON FUNCTION public.marca_movimentacao_do_lead(), public.leads_em_contagem() FROM PUBLIC, anon, authenticated;

COMMIT;
