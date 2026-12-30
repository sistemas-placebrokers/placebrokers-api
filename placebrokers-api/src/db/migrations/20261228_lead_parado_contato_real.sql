-- Place Brokers PI4: o prazo do lead parado só recomeça quando alguém fala com o cliente
-- (regra aprovada em 23/12/2026; muda a de 21/12/2026, Anexo I, melhoria b, UC06 e UC07).
-- Hoje qualquer toque no lead zera as 72 horas: abrir o WhatsApp, escrever "a" no histórico, trocar o status, editar o
-- cliente. Com isso dá para segurar um lead para sempre sem falar com ninguém. Muda assim:
-- * Recomeçam as 72 horas: conversa registrada (lead_atividades.resultado = 'conversou'), visita realizada, venda
--   decidida pelo gerente e troca de corretor.
-- * Cliente que não responde, não atende ou bloqueou ('nao_atendeu') não segura o lead: sem conversa em 72 horas, o corretor
--   perde. A tentativa fica no histórico e é contada para o gerente (leads.tentativas).
-- * Abrir o WhatsApp ou o telefone, observação, status, dados do lead ou do cliente, visita marcada, venda lançada e
--   contato novo pelo site ficam no histórico, mas não mexem no prazo.
-- * Retorno combinado e visita futura continuam suspendendo a contagem até a data, com o teto de 30 dias contado da
--   última conversa. Remarcar a visita sem falar com o cliente não renova mais o teto.
-- * Encerrar: o corretor encerra o próprio lead, com motivo (antes era só o gerente). O gerente é avisado e pode reabrir ou
--   passar para outro; o corretor não reabre sozinho, senão encerrar viraria um jeito de esconder o lead do painel.
--   Encerrado pelo corretor como "número errado", o telefone fica no cadastro, para o gerente poder conferir.
-- * Quem perdeu o lead para o painel também não o recebe de volta pela roleta quando o cliente volta pelo site.
-- * Ninguém perde lead por causa da troca: a contagem de cada lead continua de onde estava, e o painel segue exigindo
--   o aviso com 24 horas de antecedência. Retorno já marcado com nota continua valendo.
-- Aditivo: cria duas colunas, troca quatro funções e os gatilhos de movimentação (roleta_distribuir igual à
-- 20261226_lead_segmento.sql, com a mudança marcada).
-- Rodar DEPOIS da 20261226_lead_segmento.sql e publicar a API desta versão LOGO EM SEGUIDA: a API antiga não grava o
-- resultado, então as conversas registradas nesse intervalo não contam.
BEGIN;

ALTER TABLE public.lead_atividades ADD COLUMN IF NOT EXISTS resultado text CHECK (resultado IN ('conversou', 'nao_atendeu'));
UPDATE public.lead_atividades SET resultado = 'conversou'
 WHERE resultado IS NULL AND autor_id IS NOT NULL AND proximo_contato_em > now()
   AND btrim(descricao) <> 'Pediu para retornar em outro horário.';

ALTER TABLE public.leads ADD COLUMN IF NOT EXISTS tentativas smallint NOT NULL DEFAULT 0;
COMMENT ON COLUMN public.leads.tentativas IS 'Tentativas seguidas sem resposta, desde a última conversa.';

-- Do próprio lead, só a atribuição (corretor novo, ou o gerente reabrindo com o mesmo) recomeça a contagem. A saída do painel continua igual.
CREATE OR REPLACE FUNCTION public.leads_marca_movimentacao()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $func$
BEGIN
  IF NEW.corretor_id IS DISTINCT FROM OLD.corretor_id OR NEW.atribuido_em IS DISTINCT FROM OLD.atribuido_em THEN
    IF NEW.movimentado_em IS NOT DISTINCT FROM OLD.movimentado_em THEN NEW.movimentado_em := now(); END IF;
    NEW.tentativas := 0;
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

DROP TRIGGER IF EXISTS lead_atividades_movimentacao ON public.lead_atividades;
DROP TRIGGER IF EXISTS agendamentos_movimentacao ON public.agendamentos;
DROP TRIGGER IF EXISTS clientes_movimentacao ON public.clientes;
DROP TRIGGER IF EXISTS vendas_movimentacao ON public.vendas;

CREATE OR REPLACE FUNCTION public.marca_movimentacao_do_lead()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $func$
DECLARE
  v_leads uuid[];
  v_quando timestamptz := now();
BEGIN
  IF TG_TABLE_NAME = 'lead_atividades' THEN
    IF NEW.resultado = 'nao_atendeu' THEN
      UPDATE public.leads SET tentativas = tentativas + 1 WHERE id = NEW.lead_id;
      RETURN NULL;
    END IF;
    v_leads := ARRAY[NEW.lead_id];
  ELSIF TG_TABLE_NAME = 'agendamentos' THEN
    v_leads := ARRAY[NEW.lead_id, NEW.lead_origem_id, (SELECT c.lead_id FROM public.clientes c WHERE c.id = NEW.cliente_id)];
    -- Vale a hora da visita, não a hora em que ela foi marcada como realizada.
    v_quando := least(now(), NEW.data_hora);
  ELSE -- vendas
    v_leads := ARRAY[(SELECT c.lead_id FROM public.clientes c WHERE c.id = NEW.cliente_id)];
  END IF;
  UPDATE public.leads
     SET movimentado_em = greatest(movimentado_em, v_quando), tentativas = 0
   WHERE id = ANY (v_leads);
  RETURN NULL;
END;
$func$;

CREATE TRIGGER lead_atividades_movimentacao
  AFTER INSERT ON public.lead_atividades
  FOR EACH ROW WHEN (NEW.resultado IS NOT NULL) EXECUTE FUNCTION public.marca_movimentacao_do_lead();
CREATE TRIGGER agendamentos_movimentacao
  AFTER UPDATE OF status ON public.agendamentos
  FOR EACH ROW WHEN (NEW.status = 'realizado'::public.agendamento_status AND OLD.status IS DISTINCT FROM NEW.status)
  EXECUTE FUNCTION public.marca_movimentacao_do_lead();
CREATE TRIGGER vendas_movimentacao
  AFTER UPDATE OF status ON public.vendas
  FOR EACH ROW WHEN (OLD.status IS DISTINCT FROM NEW.status) EXECUTE FUNCTION public.marca_movimentacao_do_lead();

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

-- Igual à 20261224_diretoria_saida_e_base.sql, com a mudança marcada. p_gerente_id é quem encerra: o gerente ou o corretor
-- do lead (conferido na API; aqui, só para o lead não sair da mão de outro se ele mudou de dono neste instante).
CREATE OR REPLACE FUNCTION public.marcar_saida_do_lead(p_lead_id uuid, p_gerente_id uuid, p_motivo text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $func$
DECLARE
  v_lead public.leads%ROWTYPE;
  v_corretor boolean := EXISTS (SELECT 1 FROM public.profiles p WHERE p.id = p_gerente_id AND p.cargo = 'corretor'::public.user_role);
BEGIN
  SELECT * INTO v_lead FROM public.leads WHERE id = p_lead_id FOR UPDATE;
  -- Mudança: o corretor só encerra o que ainda é dele.
  IF v_corretor AND v_lead.corretor_id IS DISTINCT FROM p_gerente_id THEN
    RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'PB_LEAD_NAO_E_SEU';
  END IF;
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
         -- Mudança: só quando é o gerente que marca.
         telefone = CASE WHEN p_motivo = 'numero_errado' AND NOT v_corretor THEN NULL ELSE telefone END
   WHERE id = p_lead_id;
  IF p_motivo = 'numero_errado' AND NOT v_corretor THEN
    UPDATE public.clientes SET telefone = NULL WHERE lead_id = p_lead_id;
  END IF;

  INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao)
  VALUES (p_lead_id, p_gerente_id, 'observacao', CASE WHEN v_corretor THEN 'Encerrado pelo corretor: ' ELSE 'Saída do lead: ' END || CASE p_motivo
    WHEN 'desistiu' THEN 'desistiu.' WHEN 'sem_renda' THEN 'sem renda.' WHEN 'ja_comprou' THEN 'já comprou.'
    ELSE 'número errado' || coalesce(' (' || v_lead.telefone || ')', '') || '.' END);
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
  v_responsavel uuid;
  v_focos uuid[];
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
    -- Depois das 10h segue mesmo sem ninguém apto, para os leads de diretoria irem ao responsável.
    ELSIF v_local::time < time '10:00' THEN
      RETURN 0;
    END IF;
  END IF;

  FOR v_lead IN
    SELECT l.id, l.empreendimento_id, l.segmento, l.roleta_equipe_id,
           -- Empreendimento com diretoria só vai para os corretores dela. O lead preso a uma equipe já tem dono.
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
    -- Só recebe quem tem foco no empreendimento. Mudança: sem empreendimento, vale o foco em qualquer um do segmento
    -- escolhido; sem os dois, fica com o admin.
    IF v_lead.empreendimento_id IS NOT NULL THEN
      v_focos := ARRAY[v_lead.empreendimento_id];
    ELSE
      SELECT array_agg(e.id) INTO v_focos FROM public.empreendimentos e WHERE e.segmento = v_lead.segmento;
    END IF;
    IF v_focos IS NULL THEN CONTINUE; END IF;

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
                WHERE f2.corretor_id = c2.corretor_id AND f2.empreendimento_id = ANY (v_focos))
         -- Mudança: quem já perdeu este lead para o painel não conta.
         AND NOT EXISTS (SELECT 1 FROM public.painel_publicacoes pp2 WHERE pp2.lead_id = v_lead.id AND pp2.corretor_anterior_id = c2.corretor_id)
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
       -- Mudança: nem recebe o lead de volta pela roleta.
       AND NOT EXISTS (SELECT 1 FROM public.painel_publicacoes pp WHERE pp.lead_id = v_lead.id AND pp.corretor_anterior_id = c.corretor_id)
       AND p.ativo AND p.cargo = 'corretor'::public.user_role AND p.status::text = 'aprovado'
       AND EXISTS (
             SELECT 1 FROM public.corretor_focos f
              WHERE f.corretor_id = c.corretor_id AND f.empreendimento_id = ANY (v_focos))
     -- Fila única: quem não recebeu hoje vem primeiro (na ordem de chegada); depois, quem recebeu (ou deixou
     -- vencer) há mais tempo. Quem foi pulado por falta de foco mantém a vez. A reserva chegou depois, então
     -- entra no fim da ordem de chegada e, liberada, recebe antes de quem já recebeu hoje.
     ORDER BY (SELECT max(e.fila_seq) FROM public.roleta_entregas e
                WHERE e.dia = v_dia AND e.corretor_id = c.corretor_id) NULLS FIRST,
              c.ordem
     LIMIT 1;

    -- Depois das 10h (lista e reserva fechadas), sem corretor da diretoria com foco, o lead fica com
    -- o responsável, que distribui na mão. Sem responsável cadastrado, continua esperando, como os demais.
    IF v_corretor IS NULL THEN
      IF v_lead.diretoria_id IS NOT NULL AND v_local::time >= time '10:00' THEN
        v_responsavel := public.responsavel_da_diretoria(v_lead.diretoria_id);
        IF v_responsavel IS NOT NULL THEN
          UPDATE public.leads SET aguardando_gerente_id = v_responsavel, notificado_em = NULL WHERE id = v_lead.id;
          INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao)
          SELECT v_lead.id, NULL, 'observacao', 'Ficou com ' || coalesce(nullif(btrim(p.nome), ''), 'o responsável')
                 || ' para distribuir: nenhum corretor da diretoria com foco no empreendimento na roleta de hoje.'
            FROM public.profiles p WHERE p.id = v_responsavel;
        END IF;
      END IF;
      CONTINUE;
    END IF;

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
