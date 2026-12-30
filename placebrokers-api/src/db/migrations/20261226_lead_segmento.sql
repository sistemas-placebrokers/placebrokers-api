-- Place Brokers PI4: segmento no lead sem empreendimento (pedido de 22/12/2026).
-- * Quem ainda não decidiu o empreendimento escolhe no site o que procura (MCMV, médio padrão, alto padrão ou litoral).
-- * Roleta: esse lead vai para corretores com foco em pelo menos um empreendimento do segmento, com a mesma fila, reserva
--   e aceite. Não tem diretoria responsável, então vale para todas. Sem segmento, continua com o admin.
-- * Base para campanha: o lead entra na lista do segmento.
-- Aditivo: cria uma coluna e troca roleta_distribuir (igual à 20261225), registrar_lead_site (igual à 20261218, com um
-- parâmetro opcional a mais, então a API anterior continua funcionando) e gerar_base (igual à 20261224).
-- Rodar DEPOIS da 20261225 e ANTES de publicar a API desta versão.
BEGIN;

ALTER TABLE public.leads ADD COLUMN IF NOT EXISTS segmento text
  CHECK (segmento IN ('mcmv', 'medio_padrao', 'alto_padrao', 'litoral'));
COMMENT ON COLUMN public.leads.segmento IS 'O que o cliente procura. Só vale quando o lead não tem empreendimento.';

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

-- O parâmetro novo muda a assinatura: a versão antiga sai, senão a chamada sem ele ficaria ambígua.
DROP FUNCTION IF EXISTS public.registrar_lead_site(text, text, text, uuid, text);

CREATE OR REPLACE FUNCTION public.registrar_lead_site(
  p_nome text,
  p_email text,
  p_telefone text,
  p_empreendimento_id uuid,
  p_mensagem text,
  p_segmento text DEFAULT NULL
)
RETURNS TABLE (lead_id uuid, repetido boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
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
    -- Corretor desativado: o lead sai dele (menos com venda pendente, que o gerente resolve antes).
    IF v_lead.corretor_id IS NOT NULL THEN
      SELECT p.ativo IS NOT TRUE INTO v_sai FROM public.profiles p WHERE p.id = v_lead.corretor_id;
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
           roleta_desde = CASE WHEN corretor_id IS NULL THEN now() ELSE roleta_desde END,
           atualizado_em = now()
     WHERE id = v_lead.id;

    INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao)
    VALUES (v_lead.id, NULL, 'observacao',
            left(v_desc || CASE WHEN v_lead.status = 'perdido'::public.lead_status THEN ' (lead reaberto)' ELSE '' END, 2000));

    IF v_sai THEN
      PERFORM public.devolver_lead_roleta(v_lead.id,
        'Voltou para a roleta: o cliente voltou pelo site e o corretor anterior está desativado.');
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

REVOKE ALL ON FUNCTION public.registrar_lead_site(text, text, text, uuid, text, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.registrar_lead_site(text, text, text, uuid, text, text) TO service_role;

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
      -- Mudança: lead sem empreendimento entra pelo segmento que ele escolheu.
      LEFT JOIN public.empreendimentos e ON e.id = l.empreendimento_id
      JOIN public.profiles p ON p.id = l.corretor_id
     WHERE l.corretor_id = ANY (p_corretores)
       AND (p_empreendimento_id IS NULL OR e.id = p_empreendimento_id)
       AND (p_segmento IS NULL OR CASE WHEN e.id IS NULL THEN l.segmento ELSE e.segmento END = p_segmento)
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

NOTIFY pgrst, 'reload schema';

COMMIT;
