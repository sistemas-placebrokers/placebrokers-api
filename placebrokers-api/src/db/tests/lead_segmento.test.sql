-- Teste da migração 20261226_lead_segmento.sql (rodar depois dela).
-- Cria perfis, equipes e leads falsos (usa 2 empreendimentos que já existem) e termina com ROLLBACK: nada fica gravado.
--   psql "$DATABASE_URL_TESTE" -v ON_ERROR_STOP=1 -f src/db/tests/lead_segmento.test.sql
-- Se todas as conferências passarem, mostra "OK: lead sem empreendimento vai pelo segmento".
-- A roleta roda num dia sem dados reais (terça 29/01/2030, horário de Recife).
BEGIN;

DO $$
DECLARE
  g uuid := gen_random_uuid(); a uuid := gen_random_uuid(); b uuid := gen_random_uuid(); r1 uuid := gen_random_uuid();
  e1 uuid; x uuid; y uuid; l1 uuid; l2 uuid; l3 uuid; l4 uuid; j jsonb; r record;
BEGIN
  INSERT INTO auth.users (id, email, aud, role)
  SELECT u, 'segmento-' || t || '@exemplo.invalid', 'authenticated', 'authenticated' FROM unnest(ARRAY[g, a, b, r1], ARRAY['g', 'a', 'b', 'r']) AS q(u, t);
  INSERT INTO public.profiles (id, nome, email, ativo, cargo, status) VALUES
    (g, 'Segmento Gerente', 'segmento-g@exemplo.invalid', true, 'gerente', 'aprovado'),
    (a, 'Segmento A', 'segmento-a@exemplo.invalid', true, 'corretor', 'aprovado'),
    (b, 'Segmento B', 'segmento-b@exemplo.invalid', true, 'corretor', 'aprovado'),
    (r1, 'Segmento R', 'segmento-r@exemplo.invalid', true, 'corretor', 'aprovado')
  ON CONFLICT (id) DO UPDATE SET nome = EXCLUDED.nome, email = EXCLUDED.email, ativo = EXCLUDED.ativo, cargo = EXCLUDED.cargo, status = EXCLUDED.status;
  INSERT INTO public.equipes (nome) VALUES ('Teste Segmento ' || a) RETURNING id INTO e1;
  UPDATE public.profiles SET equipe_id = e1 WHERE id IN (a, b, r1);
  SELECT e.id INTO x FROM public.empreendimentos e ORDER BY e.criado_em, e.id LIMIT 1;
  SELECT e.id INTO y FROM public.empreendimentos e WHERE e.id <> x ORDER BY e.criado_em, e.id LIMIT 1;
  IF y IS NULL THEN RAISE EXCEPTION 'O teste precisa de pelo menos 2 empreendimentos cadastrados.'; END IF;
  UPDATE public.empreendimentos SET segmento = 'mcmv', diretoria_id = NULL WHERE id = x;
  UPDATE public.empreendimentos SET segmento = 'litoral', diretoria_id = NULL WHERE id = y;
  -- A chegou primeiro, mas é do litoral; B é do MCMV; R é da reserva, com foco no litoral.
  INSERT INTO public.corretor_focos (corretor_id, empreendimento_id) VALUES (a, y), (b, x), (r1, y);
  INSERT INTO public.roleta_chegadas (dia, corretor_id, chegou_em, ordem, apto, reserva) VALUES
    ('2030-01-29', a, '2030-01-29 08:30-03', 1, true, false), ('2030-01-29', b, '2030-01-29 08:31-03', 2, true, false),
    ('2030-01-29', r1, '2030-01-29 09:30-03', 3, true, true);

  -- 1. Só o segmento: vai para quem tem foco nele. Sem segmento, continua esperando o admin. A reserva espera a principal.
  INSERT INTO public.leads (nome, segmento, status, criado_em) VALUES ('Segmento 1', 'mcmv', 'novo', '2030-01-29 09:40-03') RETURNING id INTO l1;
  INSERT INTO public.leads (nome, status, criado_em) VALUES ('Segmento 2', 'novo', '2030-01-29 09:41-03') RETURNING id INTO l2;
  INSERT INTO public.leads (nome, segmento, status, criado_em) VALUES ('Segmento 3', 'litoral', 'novo', '2030-01-29 09:42-03') RETURNING id INTO l3;
  -- Com empreendimento, o segmento não conta: X é de B, mesmo que o lead diga litoral.
  INSERT INTO public.leads (nome, segmento, empreendimento_id, status, criado_em) VALUES ('Segmento 4', 'litoral', x, 'novo', '2030-01-29 09:43-03') RETURNING id INTO l4;
  PERFORM public.roleta_distribuir('2030-01-29 09:45-03');
  IF (SELECT corretor_id FROM public.leads WHERE id = l1) IS DISTINCT FROM b THEN RAISE EXCEPTION '1: MCMV devia ir para B'; END IF;
  IF (SELECT corretor_id FROM public.leads WHERE id = l2) IS NOT NULL THEN RAISE EXCEPTION '1: sem segmento devia esperar o admin'; END IF;
  IF (SELECT corretor_id FROM public.leads WHERE id = l3) IS DISTINCT FROM a THEN RAISE EXCEPTION '1: litoral devia ir para A, não para a reserva'; END IF;
  IF (SELECT corretor_id FROM public.leads WHERE id = l4) IS DISTINCT FROM b THEN RAISE EXCEPTION '1: com empreendimento, vale o empreendimento'; END IF;

  -- 2. Site: grava o segmento; a chamada antiga, sem ele, continua funcionando e não apaga o que já existia.
  SELECT * INTO r FROM public.registrar_lead_site('Segmento Site', 'segmento-site@exemplo.invalid', '81900000077', NULL, 'oi', 'alto_padrao');
  IF (SELECT segmento FROM public.leads WHERE id = r.lead_id) IS DISTINCT FROM 'alto_padrao' THEN RAISE EXCEPTION '2: segmento não gravado'; END IF;
  PERFORM public.registrar_lead_site('Segmento Site', 'segmento-site@exemplo.invalid', '81900000077', NULL, 'oi');
  IF (SELECT segmento FROM public.leads WHERE id = r.lead_id) IS DISTINCT FROM 'alto_padrao' THEN RAISE EXCEPTION '2: segmento apagado'; END IF;

  -- 3. Base do segmento: entra o lead sem empreendimento, e o que tem empreendimento conta pelo segmento do empreendimento.
  UPDATE public.leads SET telefone = '8190000' || right(nome, 1) || '000', status = 'em_atendimento' WHERE id IN (l1, l3, l4);
  j := public.gerar_base(g, ARRAY[a, b], 'Segmento', NULL, 'mcmv', '2030-01-01', '2030-01-31');
  IF (SELECT string_agg(i ->> 'nome', ', ' ORDER BY i ->> 'nome') FROM jsonb_array_elements(j -> 'leads') i) IS DISTINCT FROM 'Segmento 1, Segmento 4' THEN
    RAISE EXCEPTION '3: a base trouxe %', j -> 'leads';
  END IF;
  j := public.gerar_base(g, ARRAY[a, b], 'Segmento', x, NULL, '2030-01-01', '2030-01-31');
  IF jsonb_array_length(j -> 'leads') <> 1 THEN RAISE EXCEPTION '3: por empreendimento, lead sem empreendimento não entra'; END IF;
END $$;

SELECT 'OK: lead sem empreendimento vai pelo segmento' AS resultado;

ROLLBACK;
