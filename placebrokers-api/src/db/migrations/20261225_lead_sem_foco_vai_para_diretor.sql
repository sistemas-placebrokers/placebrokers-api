-- Place Brokers PI4: lead de empreendimento com diretoria, sem corretor dela com foco no dia, fica com o diretor
-- (regra aprovada em 22/12/2026).
-- * Só decide depois das 10h, quando a lista e a reserva já fecharam; antes disso o lead espera.
-- * O lead usa a mesma espera de "ficou com o gerente" (leads.aguardando_gerente_id): sai da roleta e a pessoa
--   distribui na tela de leads dela. O aviso é da API.
-- * Diretoria sem diretor ativo: o lead continua esperando na roleta, e o admin pode distribuir.
-- PARA TROCAR O DIRETOR PELO GERENTE: mude só a função responsavel_da_diretoria. A API e as telas já atendem os dois.
-- Aditivo: cria uma função e troca roleta_distribuir (igual à 20261224_diretoria_saida_e_base.sql, com as duas
-- mudanças marcadas). Rodar DEPOIS dela.
BEGIN;

COMMENT ON COLUMN public.leads.aguardando_gerente_id IS 'Quem distribui este lead na mão: gerente (corretor desativado) ou diretor (sem corretor da diretoria com foco).';

-- Quem recebe o lead quando nenhum corretor da diretoria tem o foco no dia.
CREATE OR REPLACE FUNCTION public.responsavel_da_diretoria(p_diretoria_id uuid)
RETURNS uuid
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $func$
  SELECT p.id FROM public.profiles p
   WHERE p.diretoria_id = p_diretoria_id
     AND p.cargo = 'diretor'::public.user_role AND p.ativo AND p.status::text = 'aprovado'
   ORDER BY p.criado_em, p.id
   LIMIT 1;
$func$;

REVOKE ALL ON FUNCTION public.responsavel_da_diretoria(uuid) FROM PUBLIC, anon, authenticated;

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
    -- Mudança: depois das 10h segue mesmo sem ninguém apto, para os leads de diretoria irem ao responsável.
    ELSIF v_local::time < time '10:00' THEN
      RETURN 0;
    END IF;
  END IF;

  FOR v_lead IN
    SELECT l.id, l.empreendimento_id, l.roleta_equipe_id,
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

    -- Mudança: depois das 10h (lista e reserva fechadas), sem corretor da diretoria com foco, o lead fica com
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
