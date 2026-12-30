-- Place Brokers PI4: horários em que a recepção passa a lista do caderno para o sistema (combinado em 26/12/2026).
-- A chegada continua até 09h05 (principal) e 10h (reserva). O que muda é o tempo para lançar os nomes:
--   lançado até 09h15: lista principal; até 10h05: reserva; depois: só recebe se o gerente ou o diretor liberar.
-- A roleta começa sozinha às 09h15, ou antes, quando a recepção tocar no botão. Começar não fecha mais a lista principal:
-- o caderno roda a partir do primeiro nome e os outros entram até as 09h15.
-- Até o check-in pela internet entrar em uso, chegou_em guarda a hora em que o nome foi lançado, e não a da chegada.
-- Troca só duas funções: roleta_registrar_chegada (da 20261221) e roleta_distribuir (da 20261230), com as mudanças marcadas.
-- Pode rodar antes ou depois de publicar a API.
BEGIN;

CREATE OR REPLACE FUNCTION public.roleta_registrar_chegada(
  p_corretor uuid,
  p_por uuid,
  p_agora timestamptz DEFAULT now()
)
RETURNS TABLE (ordem integer, apto boolean, reserva boolean, chegou_em timestamptz, novo boolean)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $func$
DECLARE
  v_local timestamp := p_agora AT TIME ZONE 'America/Recife';
  v_dia date := (p_agora AT TIME ZONE 'America/Recife')::date;
  v_ordem integer;
  v_apto boolean;
  v_reserva boolean;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.profiles p
     WHERE p.id = p_corretor AND p.cargo = 'corretor'::public.user_role
       AND p.ativo AND p.status::text = 'aprovado'
  ) THEN
    RAISE EXCEPTION 'CORRETOR_INVALIDO' USING ERRCODE = 'P0001';
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('roleta:' || v_dia::text));

  RETURN QUERY
    SELECT c.ordem, c.apto, c.reserva, c.chegou_em, false
      FROM public.roleta_chegadas c
     WHERE c.dia = v_dia AND c.corretor_id = p_corretor;
  IF FOUND THEN RETURN; END IF;

  SELECT coalesce(max(c.ordem), 0) + 1 INTO v_ordem FROM public.roleta_chegadas c WHERE c.dia = v_dia;
  -- Mudança: principal, lançado até 09h15, mesmo com a roleta já rodando. Reserva: até 10h05. Depois, entra sem receber (apto falso).
  v_reserva := v_local::time >= time '09:15';
  v_apto := extract(isodow FROM v_local) <> 7 AND v_local::time < time '10:05';

  INSERT INTO public.roleta_chegadas (dia, corretor_id, chegou_em, ordem, apto, reserva, marcado_por)
  VALUES (v_dia, p_corretor, p_agora, v_ordem, v_apto, v_reserva, p_por);

  RETURN QUERY SELECT v_ordem, v_apto, v_reserva, p_agora, true;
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

  -- Mudança: a roleta começa sozinha às 09h15 (era 09h05) se a recepção ainda não pôs para rodar.
  IF NOT EXISTS (SELECT 1 FROM public.roleta_dias d WHERE d.dia = v_dia) THEN
    IF v_local::time >= time '09:15'
       AND EXISTS (SELECT 1 FROM public.roleta_chegadas c WHERE c.dia = v_dia AND c.apto) THEN
      INSERT INTO public.roleta_dias (dia, iniciada_em, iniciada_por) VALUES (v_dia, p_agora, NULL)
      ON CONFLICT (dia) DO NOTHING;
    -- Mudança: depois das 10h05 (era 10h) segue mesmo sem ninguém apto, para os leads de diretoria irem ao responsável.
    ELSIF v_local::time < time '10:05' THEN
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

    -- Mudança: depois das 10h05 (lista e reserva fechadas), sem corretor da diretoria com foco, o lead fica com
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
      IF v_diretoria IS NOT NULL AND (v_so_ele OR v_local::time >= time '10:05') THEN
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

COMMIT;
