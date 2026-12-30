-- Place Brokers PI4: regra final do lead encerrado, igual ao contrato (24/12/2026).
-- * Cliente que se cadastra de novo com o lead encerrado entra na roleta como lead novo, com foco e diretoria, e não volta
--   para quem encerrou. Quem encerrou também não pega este lead no painel. Antes, o lead voltava para o mesmo corretor.
-- * Se só quem encerrou ou perdeu tiver o foco, o lead vai para o diretor: o da diretoria do empreendimento ou, sem ela, o da
--   equipe dessa pessoa.
-- * Quinto motivo: "não quer contato". O telefone fica guardado para reconhecer o cliente, e ele nunca entra em base.
-- * Encerrar cancela as visitas que ainda iam acontecer.
-- * Não muda: lead aberto com corretor ativo, ou já pego no painel, continua com quem está.
-- O corretor deixar de ver o encerrado, e só o gerente reabrir, são regras da API.
-- Aditivo: cria uma coluna, aumenta a lista de motivos e troca cinco funções (mudanças marcadas em cada uma).
-- Rodar DEPOIS da 20261229_lead_precisa_avancar.sql e ANTES de publicar a API desta versão. Não depende da proposta online.
BEGIN;

ALTER TABLE public.leads ADD COLUMN IF NOT EXISTS nao_volta_para uuid[] NOT NULL DEFAULT '{}';
COMMENT ON COLUMN public.leads.nao_volta_para IS 'Corretores que encerraram este lead antes de o cliente se cadastrar de novo: a roleta e o painel não devolvem para eles.';

ALTER TABLE public.leads DROP CONSTRAINT IF EXISTS leads_saida_motivo_check;
ALTER TABLE public.leads ADD CONSTRAINT leads_saida_motivo_check
  CHECK (saida_motivo IN ('desistiu', 'sem_renda', 'ja_comprou', 'numero_errado', 'nao_quer_contato'));

CREATE OR REPLACE FUNCTION public.marcar_saida_do_lead(p_lead_id uuid, p_gerente_id uuid, p_motivo text)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $func$
DECLARE
  v_lead public.leads%ROWTYPE;
  v_corretor boolean := EXISTS (SELECT 1 FROM public.profiles p WHERE p.id = p_gerente_id AND p.cargo = 'corretor'::public.user_role);
BEGIN
  SELECT * INTO v_lead FROM public.leads WHERE id = p_lead_id FOR UPDATE;
  -- O corretor só encerra o que ainda é dele.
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
         -- Só quando é o gerente que marca.
         telefone = CASE WHEN p_motivo = 'numero_errado' AND NOT v_corretor THEN NULL ELSE telefone END
   WHERE id = p_lead_id;
  IF p_motivo = 'numero_errado' AND NOT v_corretor THEN
    UPDATE public.clientes SET telefone = NULL WHERE lead_id = p_lead_id;
  END IF;

  -- Mudança: encerrado não tem visita marcada. As que já passaram ficam no histórico.
  UPDATE public.agendamentos a SET status = 'cancelado'::public.agendamento_status, motivo_cancelamento = 'Lead encerrado.'
   WHERE (a.lead_id = p_lead_id OR a.lead_origem_id = p_lead_id
          OR a.cliente_id IN (SELECT c.id FROM public.clientes c WHERE c.lead_id = p_lead_id))
     AND a.status IN ('agendado'::public.agendamento_status, 'confirmado'::public.agendamento_status)
     AND a.data_hora >= now();

  INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao)
  VALUES (p_lead_id, p_gerente_id, 'observacao', CASE WHEN v_corretor THEN 'Encerrado pelo corretor: ' ELSE 'Saída do lead: ' END || CASE p_motivo
    WHEN 'desistiu' THEN 'desistiu.' WHEN 'sem_renda' THEN 'sem renda.' WHEN 'ja_comprou' THEN 'já comprou.'
    WHEN 'nao_quer_contato' THEN 'não quer contato.'
    ELSE 'número errado' || coalesce(' (' || v_lead.telefone || ')', '') || '.' END);
END;
$func$;

CREATE OR REPLACE FUNCTION public.gerar_base(p_usuario_id uuid, p_corretores uuid[], p_campanha text, p_empreendimento_id uuid, p_segmento text, p_de date, p_ate date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $func$
DECLARE
  v_lead record;
  v_linhas jsonb := '[]'::jsonb;
  v_base uuid;
BEGIN
  FOR v_lead IN
    SELECT l.id, l.nome, l.telefone, l.criado_em, l.movimentado_em, e.nome AS empreendimento, p.nome AS corretor
      FROM public.leads l
      -- Lead sem empreendimento entra pelo segmento que ele escolheu.
      LEFT JOIN public.empreendimentos e ON e.id = l.empreendimento_id
      JOIN public.profiles p ON p.id = l.corretor_id
     WHERE l.corretor_id = ANY (p_corretores)
       AND (p_empreendimento_id IS NULL OR e.id = p_empreendimento_id)
       AND (p_segmento IS NULL OR CASE WHEN e.id IS NULL THEN l.segmento ELSE e.segmento END = p_segmento)
       AND (l.criado_em AT TIME ZONE 'America/Recife')::date BETWEEN p_de AND p_ate
       AND l.telefone IS NOT NULL
       AND l.status <> 'convertido'::public.lead_status
       AND coalesce(l.saida_motivo, '') NOT IN ('ja_comprou', 'numero_errado', 'nao_quer_contato')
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

CREATE OR REPLACE FUNCTION public.painel_pegar(p_lead_id uuid, p_corretor_id uuid, p_agora timestamp with time zone DEFAULT now())
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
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

  IF EXISTS (SELECT 1 FROM public.painel_publicacoes p WHERE p.lead_id = p_lead_id AND p.corretor_anterior_id = p_corretor_id)
     -- Mudança: nem quem já encerrou este lead.
     OR EXISTS (SELECT 1 FROM public.leads l WHERE l.id = p_lead_id AND p_corretor_id = ANY (l.nao_volta_para)) THEN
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

CREATE OR REPLACE FUNCTION public.registrar_lead_site(p_nome text, p_email text, p_telefone text, p_empreendimento_id uuid, p_mensagem text, p_segmento text DEFAULT NULL::text)
 RETURNS TABLE(lead_id uuid, repetido boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $func$
DECLARE
  v_email text := nullif(lower(btrim(p_email)), '');
  v_tel text := nullif(regexp_replace(coalesce(p_telefone, ''), '\D', '', 'g'), '');
  v_nome text := btrim(p_nome);
  v_msg text := nullif(btrim(p_mensagem), '');
  v_lead public.leads%ROWTYPE;
  v_achou boolean;
  v_id uuid;
  v_desc text;
  v_sai boolean := false;
  v_encerrado boolean;
BEGIN
  -- Serializa os envios do site: dois cliques ao mesmo tempo não geram dois leads.
  PERFORM pg_advisory_xact_lock(hashtext('registrar_lead_site'));

  -- Mesma pessoa = mesmo e-mail ou mesmo telefone. Prefere o lead ainda em aberto.
  SELECT * INTO v_lead
    FROM public.leads l
   WHERE (v_email IS NOT NULL AND lower(l.email) = v_email)
      OR (v_tel IS NOT NULL AND l.telefone = v_tel)
   ORDER BY CASE l.status::text WHEN 'novo' THEN 0 WHEN 'em_atendimento' THEN 0 WHEN 'perdido' THEN 1 ELSE 2 END,
            l.criado_em DESC
   LIMIT 1
   FOR UPDATE;
  v_achou := FOUND;

  v_desc := 'Novo contato pelo site'
    || CASE WHEN v_achou AND lower(v_nome) <> lower(btrim(v_lead.nome)) THEN ' com o nome "' || v_nome || '"' ELSE '' END
    || CASE WHEN v_achou AND v_email IS NOT NULL AND v_lead.email IS DISTINCT FROM v_email THEN ' · e-mail ' || v_email ELSE '' END
    || CASE WHEN v_achou AND v_tel IS NOT NULL AND v_lead.telefone IS DISTINCT FROM v_tel THEN ' · telefone ' || v_tel ELSE '' END
    || coalesce('. ' || v_msg, '');

  IF v_achou AND v_lead.status <> 'convertido'::public.lead_status THEN
    v_encerrado := v_lead.status = 'perdido'::public.lead_status;
    -- Corretor desativado, ou (mudança) lead encerrado: o lead sai dele (menos com venda pendente, que o gerente resolve antes).
    IF v_encerrado OR v_lead.corretor_id IS NOT NULL THEN
      v_sai := v_encerrado OR (SELECT p.ativo IS NOT TRUE FROM public.profiles p WHERE p.id = v_lead.corretor_id);
      v_sai := coalesce(v_sai, true) AND NOT EXISTS (
        SELECT 1 FROM public.clientes c JOIN public.vendas v ON v.cliente_id = c.id
         WHERE c.lead_id = v_lead.id AND v.status = 'pendente'::public.venda_status);
    END IF;

    UPDATE public.leads
       SET status = CASE WHEN status = 'perdido'::public.lead_status THEN 'novo'::public.lead_status ELSE status END,
           email = coalesce(email, v_email),
           telefone = coalesce(telefone, v_tel),
           -- Nova oportunidade: vale o empreendimento que o cliente escolheu agora.
           empreendimento_id = coalesce(p_empreendimento_id, empreendimento_id),
           segmento = coalesce(p_segmento, segmento),
           -- Lead sem corretor volta a contar os 7 dias da roleta a partir de agora.
           -- Mudança: encerrado ou no painel, volta como lead novo, com a mensagem de agora. Quem encerrou não recebe de novo.
           mensagem = CASE WHEN v_encerrado OR no_painel_desde IS NOT NULL THEN coalesce(v_msg, mensagem) ELSE mensagem END,
           nao_volta_para = CASE WHEN v_encerrado AND v_sai AND corretor_id IS NOT NULL
                                 THEN array_remove(nao_volta_para, corretor_id) || corretor_id ELSE nao_volta_para END,
           roleta_desde = CASE WHEN corretor_id IS NULL THEN now() ELSE roleta_desde END,
           atualizado_em = now()
     WHERE id = v_lead.id;

    INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao)
    VALUES (v_lead.id, NULL, 'observacao',
            left(v_desc || CASE WHEN v_encerrado AND NOT v_sai THEN ' (lead reaberto)' ELSE '' END, 2000));

    IF v_sai THEN
      PERFORM public.devolver_lead_roleta(v_lead.id,
        CASE WHEN v_encerrado THEN 'Voltou para a roleta como lead novo: estava encerrado e o cliente se cadastrou de novo.'
             ELSE 'Voltou para a roleta: o cliente voltou pelo site e o corretor anterior está desativado.' END);
      -- Mudança: o cliente sai da carteira de quem encerrou e segue o lead no aceite.
      IF v_encerrado THEN UPDATE public.clientes c SET corretor_id = NULL WHERE c.lead_id = v_lead.id; END IF;
    END IF;

    RETURN QUERY SELECT v_lead.id, true;
    RETURN;
  END IF;

  -- Pessoa nova, ou já cliente voltando com novo interesse: abre um lead novo.
  INSERT INTO public.leads (nome, email, telefone, empreendimento_id, segmento, mensagem, origem, status)
  VALUES (v_nome, v_email, v_tel, p_empreendimento_id, p_segmento,
          nullif(CASE WHEN v_achou THEN 'Já é cliente (voltou pelo site). ' ELSE '' END || coalesce(v_msg, ''), ''),
          'site', 'novo'::public.lead_status)
  RETURNING id INTO v_id;

  IF v_achou THEN
    INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao)
    VALUES (v_id, NULL, 'observacao', left('Mesma pessoa do lead convertido ' || v_lead.id::text || '. ' || v_desc, 2000));
  END IF;

  RETURN QUERY SELECT v_id, v_achou;
END;
$func$;

CREATE OR REPLACE FUNCTION public.roleta_distribuir(p_agora timestamp with time zone DEFAULT now())
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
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
  v_so_ele boolean;
  v_diretoria uuid;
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
    SELECT l.id, l.empreendimento_id, l.segmento, l.roleta_equipe_id, l.nao_volta_para,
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
    -- Só recebe quem tem foco no empreendimento. Sem empreendimento, vale o foco em qualquer um do segmento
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
         -- Quem já perdeu este lead para o painel não conta.
         AND NOT EXISTS (SELECT 1 FROM public.painel_publicacoes pp2 WHERE pp2.lead_id = v_lead.id AND pp2.corretor_anterior_id = c2.corretor_id)
         -- Mudança: nem quem já encerrou.
         AND NOT c2.corretor_id = ANY (v_lead.nao_volta_para)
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
       -- Nem recebe o lead de volta pela roleta.
       AND NOT EXISTS (SELECT 1 FROM public.painel_publicacoes pp WHERE pp.lead_id = v_lead.id AND pp.corretor_anterior_id = c.corretor_id)
       AND NOT c.corretor_id = ANY (v_lead.nao_volta_para)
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
      v_diretoria := v_lead.diretoria_id;
      -- Mudança: se só quem encerrou ou perdeu este lead tem o foco, não adianta esperar a roleta: vai para o diretor.
      -- Empreendimento sem diretoria usa a diretoria da equipe dessa pessoa.
      v_so_ele := v_lead.roleta_equipe_id IS NULL
        AND (cardinality(v_lead.nao_volta_para) > 0 OR EXISTS (SELECT 1 FROM public.painel_publicacoes x WHERE x.lead_id = v_lead.id))
        AND NOT EXISTS (
              SELECT 1 FROM public.corretor_focos f3
                JOIN public.profiles p3 ON p3.id = f3.corretor_id
               WHERE f3.empreendimento_id = ANY (v_focos)
                 AND p3.ativo AND p3.cargo = 'corretor'::public.user_role AND p3.status::text = 'aprovado'
                 AND (v_lead.diretoria_id IS NULL
                      OR p3.equipe_id IN (SELECT q.id FROM public.equipes q WHERE q.diretoria_id = v_lead.diretoria_id))
                 AND NOT p3.id = ANY (v_lead.nao_volta_para)
                 AND NOT EXISTS (SELECT 1 FROM public.painel_publicacoes x WHERE x.lead_id = v_lead.id AND x.corretor_anterior_id = p3.id));
      IF v_so_ele AND v_diretoria IS NULL THEN
        SELECT q.diretoria_id INTO v_diretoria
          FROM public.profiles p4 JOIN public.equipes q ON q.id = p4.equipe_id
         WHERE q.diretoria_id IS NOT NULL
           AND (p4.id = ANY (v_lead.nao_volta_para)
                OR EXISTS (SELECT 1 FROM public.painel_publicacoes x WHERE x.lead_id = v_lead.id AND x.corretor_anterior_id = p4.id))
         -- O último a encerrar vem primeiro.
         ORDER BY array_position(v_lead.nao_volta_para, p4.id) DESC NULLS LAST, p4.id
         LIMIT 1;
      END IF;
      IF v_diretoria IS NOT NULL AND (v_so_ele OR v_local::time >= time '10:00') THEN
        v_responsavel := public.responsavel_da_diretoria(v_diretoria);
        IF v_responsavel IS NOT NULL THEN
          UPDATE public.leads SET aguardando_gerente_id = v_responsavel, notificado_em = NULL WHERE id = v_lead.id;
          INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao)
          SELECT v_lead.id, NULL, 'observacao', 'Ficou com ' || coalesce(nullif(btrim(p.nome), ''), 'o responsável')
                 || CASE WHEN v_so_ele THEN ' para distribuir: só quem já encerrou ou perdeu este lead tem o foco.'
                         ELSE ' para distribuir: nenhum corretor da diretoria com foco no empreendimento na roleta de hoje.' END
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
