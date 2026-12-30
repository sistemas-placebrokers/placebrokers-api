-- Place Brokers PI4: cliente que volta e corretor desativado não prendem o lead.
-- * Cliente que volta pelo site (mesmo e-mail ou telefone) e o corretor está ativo: o lead continua com ele,
--   com o empreendimento novo (perdido volta a "novo"; em atendimento continua). O aviso ao corretor já é da API.
-- * Cliente que volta e o corretor está desativado: o lead sai dele e entra agora na roleta como lead novo,
--   marcado "já foi atendido antes" (leads.atendido_antes).
-- * Corretor desativado (pela tela Equipe ou direto no Supabase): os leads "novo" e "em atendimento" dele
--   voltam para a roleta. Convertido e perdido continuam com ele, e o lead com venda pendente também
--   (o gerente confirma ou recusa a venda antes, como no repasse).
-- * Cada movimento fica no histórico do lead (lead_atividades, sem autor).
-- * A roleta conta os 7 dias a partir de leads.roleta_desde (quando o lead entrou na roleta), não mais de
--   criado_em, e ao entregar um lead já atendido leva junto o cliente e as visitas futuras ligados a ele.
-- Aditivo: cria duas colunas, duas funções e dois gatilhos e troca registrar_lead_site e roleta_distribuir.
-- Leads abertos de corretores que já estavam desativados antes desta migração não mudam. Para devolvê-los:
--   SELECT public.devolver_lead_roleta(l.id, 'Voltou para a roleta: o corretor estava desativado.')
--     FROM public.leads l JOIN public.profiles p ON p.id = l.corretor_id
--    WHERE NOT p.ativo AND l.status IN ('novo', 'em_atendimento');
BEGIN;

ALTER TABLE public.leads ADD COLUMN IF NOT EXISTS roleta_desde timestamptz;
ALTER TABLE public.leads ADD COLUMN IF NOT EXISTS atendido_antes boolean NOT NULL DEFAULT false;
UPDATE public.leads SET roleta_desde = criado_em WHERE roleta_desde IS NULL;

-- Lead novo entra na roleta quando é criado.
CREATE OR REPLACE FUNCTION public.leads_preenche_roleta_desde()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $func$
BEGIN
  NEW.roleta_desde := coalesce(NEW.roleta_desde, NEW.criado_em, now());
  RETURN NEW;
END;
$func$;

CREATE OR REPLACE TRIGGER leads_roleta_desde
  BEFORE INSERT ON public.leads
  FOR EACH ROW EXECUTE FUNCTION public.leads_preenche_roleta_desde();

ALTER TABLE public.leads ALTER COLUMN roleta_desde SET NOT NULL;

-- Tira o lead do corretor e devolve para a roleta agora, registrando o motivo no histórico.
CREATE OR REPLACE FUNCTION public.devolver_lead_roleta(p_lead_id uuid, p_motivo text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $func$
BEGIN
  UPDATE public.leads
     SET corretor_id = NULL, status = 'novo'::public.lead_status, atribuido_em = NULL, notificado_em = NULL,
         roleta_desde = now(), atendido_antes = true, atualizado_em = now()
   WHERE id = p_lead_id;

  INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao)
  VALUES (p_lead_id, NULL, 'observacao', left(p_motivo, 2000));
END;
$func$;

REVOKE ALL ON FUNCTION public.devolver_lead_roleta(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.devolver_lead_roleta(uuid, text) TO service_role;

-- Corretor desativado: os leads abertos dele voltam para a roleta.
CREATE OR REPLACE FUNCTION public.devolver_leads_corretor_desativado()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $func$
DECLARE
  v_quem text := coalesce(nullif(btrim(NEW.nome), ''), 'O corretor');
  v_lead record;
BEGIN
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
    PERFORM public.devolver_lead_roleta(v_lead.id, 'Voltou para a roleta: ' || v_quem || ' foi desativado.');
  END LOOP;
  RETURN NEW;
END;
$func$;

REVOKE ALL ON FUNCTION public.devolver_leads_corretor_desativado() FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE TRIGGER profiles_devolver_leads
  AFTER UPDATE OF ativo ON public.profiles
  FOR EACH ROW
  WHEN (OLD.ativo IS TRUE AND NEW.ativo IS NOT TRUE)
  EXECUTE FUNCTION public.devolver_leads_corretor_desativado();

CREATE OR REPLACE FUNCTION public.registrar_lead_site(
  p_nome text,
  p_email text,
  p_telefone text,
  p_empreendimento_id uuid,
  p_mensagem text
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
  INSERT INTO public.leads (nome, email, telefone, empreendimento_id, mensagem, origem, status)
  VALUES (v_nome, v_email, v_tel, p_empreendimento_id,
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

REVOKE ALL ON FUNCTION public.registrar_lead_site(text, text, text, uuid, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.registrar_lead_site(text, text, text, uuid, text) FROM anon;
REVOKE ALL ON FUNCTION public.registrar_lead_site(text, text, text, uuid, text) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.registrar_lead_site(text, text, text, uuid, text) TO service_role;

-- Roleta: igual à 20261215_roleta_fila_unica.sql, com duas mudanças marcadas (roleta_desde e cliente junto).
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
BEGIN
  IF v_dow = 7 THEN RETURN 0; END IF;
  v_abre := CASE WHEN v_dow = 6 THEN time '08:00' ELSE time '07:00' END;
  IF v_local::time < v_abre OR v_local::time >= time '18:00' THEN RETURN 0; END IF;

  PERFORM pg_advisory_xact_lock(hashtext('roleta:' || v_dia::text));

  -- A lista fecha sozinha às 09h se a recepção ainda não iniciou a roleta.
  IF NOT EXISTS (SELECT 1 FROM public.roleta_dias d WHERE d.dia = v_dia) THEN
    IF v_local::time >= time '09:00'
       AND EXISTS (SELECT 1 FROM public.roleta_chegadas c WHERE c.dia = v_dia AND c.apto) THEN
      INSERT INTO public.roleta_dias (dia, iniciada_em, iniciada_por) VALUES (v_dia, p_agora, NULL)
      ON CONFLICT (dia) DO NOTHING;
    ELSE
      RETURN 0;
    END IF;
  END IF;

  FOR v_lead IN
    SELECT l.id, l.empreendimento_id, l.atendido_antes
      FROM public.leads l
     WHERE l.corretor_id IS NULL
       AND l.status = 'novo'::public.lead_status
       -- Mudança 1: os 7 dias contam de quando o lead entrou na roleta (lead devolvido entra de novo).
       AND l.roleta_desde >= p_agora - interval '7 days'
       AND l.roleta_desde <= p_agora
     ORDER BY l.roleta_desde
     FOR UPDATE SKIP LOCKED
  LOOP
    -- Só quem tem foco no empreendimento recebe; sem empreendimento, fica com o admin.
    IF v_lead.empreendimento_id IS NULL THEN CONTINUE; END IF;

    SELECT c.corretor_id, c.ordem INTO v_corretor, v_ordem
      FROM public.roleta_chegadas c
      JOIN public.profiles p ON p.id = c.corretor_id
     WHERE c.dia = v_dia AND c.apto
       AND p.ativo AND p.cargo = 'corretor'::public.user_role AND p.status::text = 'aprovado'
       AND EXISTS (
             SELECT 1 FROM public.corretor_focos f
              WHERE f.corretor_id = c.corretor_id AND f.empreendimento_id = v_lead.empreendimento_id)
     -- Fila única: quem nunca recebeu hoje vem primeiro (na ordem de chegada); depois, quem recebeu
     -- há mais tempo. Quem recebe um lead desce para o fim; quem foi pulado por falta de foco mantém a vez.
     ORDER BY (SELECT max(l3.roleta_seq) FROM public.leads l3
                WHERE l3.roleta_dia = v_dia AND l3.roleta_corretor_id = c.corretor_id) NULLS FIRST,
              c.ordem
     LIMIT 1;

    IF v_corretor IS NULL THEN CONTINUE; END IF;

    UPDATE public.leads
       SET corretor_id = v_corretor, atribuido_em = p_agora, roleta_dia = v_dia,
           roleta_corretor_id = v_corretor, roleta_seq = nextval('public.roleta_entrega_seq')
     WHERE id = v_lead.id;

    -- Mudança 2: lead já atendido leva junto o cliente e as visitas futuras (como o repasse do gerente),
    -- senão o novo corretor não consegue agendar ("Cliente não encontrado na sua carteira").
    IF v_lead.atendido_antes THEN
      UPDATE public.clientes SET corretor_id = v_corretor
       WHERE lead_id = v_lead.id AND corretor_id IS DISTINCT FROM v_corretor;
      UPDATE public.agendamentos a SET corretor_id = v_corretor
       WHERE a.cliente_id IN (SELECT c.id FROM public.clientes c WHERE c.lead_id = v_lead.id)
         AND a.status IN ('agendado'::public.agendamento_status, 'confirmado'::public.agendamento_status)
         AND a.data_hora >= p_agora
         AND a.corretor_id IS DISTINCT FROM v_corretor;
    END IF;

    INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao)
    VALUES (v_lead.id, NULL, 'observacao', 'Recebido pela roleta (nº ' || v_ordem || ' da lista de chegada).');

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
