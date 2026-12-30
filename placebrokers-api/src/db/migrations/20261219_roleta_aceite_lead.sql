-- Place Brokers PI4: aceite do lead da roleta em 10 minutos, com o contato escondido até o aceite.
-- * A roleta entrega o lead com prazo (leads.aceite_ate). Enquanto o prazo corre, a API não mostra ao corretor
--   nome, telefone, e-mail nem mensagem do cliente; o aviso é "Novo lead: aceite em 10 minutos".
-- * Aceitar (função aceitar_lead): o lead vai para "em atendimento", o contato aparece e o cliente e as visitas
--   futuras ligados ao lead passam para o corretor (antes isso acontecia na entrega).
-- * Sem aceite no prazo: o lead sai do corretor e volta para a roleta; quem não aceitou vai para o fim da fila
--   e o gerente é avisado (pela API). Se o lead der a volta na fila inteira, continua girando.
-- * O vencimento roda a qualquer hora em que a roleta é chamada; a entrega segue o horário da roleta
--   (lead que vence depois das 18h espera a roleta do dia seguinte).
-- * Lead passado na mão (gerente, admin) ou cadastrado pelo corretor não tem prazo: chega com o contato liberado.
-- * O prazo fica em roleta_regras. Para mudar (a Place pede por escrito):
--     UPDATE public.roleta_regras SET prazo_aceite_min = 15, atualizado_em = now();
-- * Cada entrega fica em roleta_entregas (quem recebeu, quando, se aceitou ou deixou vencer). A fila usa essa
--   tabela: quem recebe ou deixa vencer desce para o fim.
-- * O job da roleta passa a rodar a cada minuto, das 09h às 18h59 de Recife (seg a sáb).
-- Aditivo: cria duas tabelas, uma coluna e uma função e troca roleta_distribuir e devolver_lead_roleta.
BEGIN;

CREATE TABLE IF NOT EXISTS public.roleta_regras (
  id boolean PRIMARY KEY DEFAULT true CHECK (id),
  prazo_aceite_min integer NOT NULL DEFAULT 10 CHECK (prazo_aceite_min BETWEEN 1 AND 120),
  atualizado_em timestamptz NOT NULL DEFAULT now()
);
INSERT INTO public.roleta_regras (id) VALUES (true) ON CONFLICT (id) DO NOTHING;

CREATE SEQUENCE IF NOT EXISTS public.roleta_fila_seq;

CREATE TABLE IF NOT EXISTS public.roleta_entregas (
  id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  lead_id uuid NOT NULL REFERENCES public.leads(id) ON DELETE CASCADE,
  corretor_id uuid NOT NULL REFERENCES public.profiles(id) ON DELETE CASCADE,
  dia date NOT NULL,
  entregue_em timestamptz NOT NULL,
  prazo_ate timestamptz,
  aceito_em timestamptz,
  venceu_em timestamptz,
  gerente_avisado_em timestamptz,
  -- Posição na fila: quem recebe (ou deixa vencer) ganha um número novo e vai para o fim.
  fila_seq bigint NOT NULL DEFAULT nextval('public.roleta_fila_seq')
);
CREATE INDEX IF NOT EXISTS roleta_entregas_dia_corretor_idx ON public.roleta_entregas (dia, corretor_id);
CREATE INDEX IF NOT EXISTS roleta_entregas_lead_idx ON public.roleta_entregas (lead_id);
CREATE INDEX IF NOT EXISTS roleta_entregas_vencidas_idx ON public.roleta_entregas (venceu_em)
  WHERE venceu_em IS NOT NULL AND gerente_avisado_em IS NULL;

ALTER TABLE public.roleta_regras ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.roleta_entregas ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.roleta_regras, public.roleta_entregas FROM anon, authenticated;
REVOKE ALL ON SEQUENCE public.roleta_fila_seq FROM anon, authenticated;

-- Entregas feitas antes desta migração entram como aceitas, na mesma ordem da fila de hoje.
INSERT INTO public.roleta_entregas (lead_id, corretor_id, dia, entregue_em, aceito_em, fila_seq)
SELECT l.id, l.roleta_corretor_id, l.roleta_dia, coalesce(l.atribuido_em, l.criado_em), coalesce(l.atribuido_em, l.criado_em),
       nextval('public.roleta_fila_seq')
  FROM (SELECT l2.* FROM public.leads l2
         JOIN public.profiles p ON p.id = l2.roleta_corretor_id
        WHERE l2.roleta_dia IS NOT NULL
          AND NOT EXISTS (SELECT 1 FROM public.roleta_entregas e WHERE e.lead_id = l2.id)
        ORDER BY l2.roleta_seq NULLS FIRST) l;

-- Prazo da entrega atual. Nulo = o contato está liberado (lead aceito, passado na mão ou antigo).
ALTER TABLE public.leads ADD COLUMN IF NOT EXISTS aceite_ate timestamptz;

-- Devolver para a roleta (corretor desativado, cliente que volta com corretor desativado): sem prazo pendente.
CREATE OR REPLACE FUNCTION public.devolver_lead_roleta(p_lead_id uuid, p_motivo text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $func$
BEGIN
  UPDATE public.leads
     SET corretor_id = NULL, status = 'novo'::public.lead_status, atribuido_em = NULL, notificado_em = NULL,
         aceite_ate = NULL, roleta_desde = now(), atendido_antes = true, atualizado_em = now()
   WHERE id = p_lead_id;

  INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao)
  VALUES (p_lead_id, NULL, 'observacao', left(p_motivo, 2000));
END;
$func$;

REVOKE ALL ON FUNCTION public.devolver_lead_roleta(uuid, text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.devolver_lead_roleta(uuid, text) TO service_role;

-- O corretor aceita o lead. Devolve: 'aceito'; 'ja_liberado' (não precisava de aceite: segue normal);
-- 'nao_e_seu' (o lead não está com ele, por exemplo porque o prazo venceu e foi para outro).
-- Enquanto o job ainda não tirou o lead dele, o aceite vale (tolerância de até 1 minuto).
CREATE OR REPLACE FUNCTION public.aceitar_lead(p_lead_id uuid, p_corretor_id uuid, p_agora timestamptz DEFAULT now())
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $func$
DECLARE
  v_lead public.leads%ROWTYPE;
  v_min integer;
BEGIN
  SELECT * INTO v_lead FROM public.leads WHERE id = p_lead_id FOR UPDATE;
  IF NOT FOUND OR v_lead.corretor_id IS DISTINCT FROM p_corretor_id THEN RETURN 'nao_e_seu'; END IF;
  IF v_lead.aceite_ate IS NULL THEN RETURN 'ja_liberado'; END IF;

  UPDATE public.leads
     SET aceite_ate = NULL,
         status = CASE WHEN status = 'novo'::public.lead_status THEN 'em_atendimento'::public.lead_status ELSE status END,
         atualizado_em = p_agora
   WHERE id = p_lead_id;

  UPDATE public.roleta_entregas
     SET aceito_em = p_agora
   WHERE lead_id = p_lead_id AND corretor_id = p_corretor_id AND aceito_em IS NULL AND venceu_em IS NULL;

  -- Lead já atendido: o cliente e as visitas futuras ligados a ele vêm junto (como no repasse do gerente).
  UPDATE public.clientes SET corretor_id = p_corretor_id
   WHERE lead_id = p_lead_id AND corretor_id IS DISTINCT FROM p_corretor_id;
  UPDATE public.agendamentos a SET corretor_id = p_corretor_id
   WHERE a.cliente_id IN (SELECT c.id FROM public.clientes c WHERE c.lead_id = p_lead_id)
     AND a.status IN ('agendado'::public.agendamento_status, 'confirmado'::public.agendamento_status)
     AND a.data_hora >= p_agora
     AND a.corretor_id IS DISTINCT FROM p_corretor_id;

  v_min := greatest(0, round(extract(epoch FROM (p_agora - coalesce(v_lead.atribuido_em, p_agora))) / 60))::integer;
  INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao)
  VALUES (p_lead_id, p_corretor_id, 'observacao', 'Lead aceito pela roleta (' || v_min || ' min depois da entrega).');

  RETURN 'aceito';
END;
$func$;

REVOKE ALL ON FUNCTION public.aceitar_lead(uuid, uuid, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.aceitar_lead(uuid, uuid, timestamptz) TO service_role;

-- Roleta: igual à 20261218_lead_volta_corretor_desativado.sql, mais o vencimento do prazo, a entrega com prazo
-- e a fila pela roleta_entregas. O cliente do lead agora só muda de corretor no aceite.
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

    SELECT c.corretor_id, c.ordem INTO v_corretor, v_ordem
      FROM public.roleta_chegadas c
      JOIN public.profiles p ON p.id = c.corretor_id
     WHERE c.dia = v_dia AND c.apto
       AND p.ativo AND p.cargo = 'corretor'::public.user_role AND p.status::text = 'aprovado'
       AND EXISTS (
             SELECT 1 FROM public.corretor_focos f
              WHERE f.corretor_id = c.corretor_id AND f.empreendimento_id = v_lead.empreendimento_id)
     -- Fila única: quem não recebeu hoje vem primeiro (na ordem de chegada); depois, quem recebeu (ou deixou
     -- vencer) há mais tempo. Quem foi pulado por falta de foco mantém a vez.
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

-- Job a cada minuto, das 09h às 18h59 de Recife (12h–21h59 UTC), seg a sáb. Mesmo nome: só atualiza o agendamento.
DO $cron$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
    PERFORM cron.schedule('roleta-distribuir', '* 12-21 * * 1-6', 'SELECT public.roleta_distribuir();');
  END IF;
END
$cron$;

NOTIFY pgrst, 'reload schema';

COMMIT;
