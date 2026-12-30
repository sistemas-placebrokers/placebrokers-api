-- Teste da migração 20261221_corretor_desativado_roleta_equipe.sql (rodar depois dela).
-- Cria perfis, equipes e leads falsos (usa 2 empreendimentos que já existem) e termina com ROLLBACK:
-- nada fica gravado. Funciona no SQL Editor do Supabase e no psql:
--   psql "$DATABASE_URL_TESTE" -v ON_ERROR_STOP=1 -f src/db/tests/corretor_desativado_roleta_equipe.test.sql
-- Se todas as conferências passarem, mostra "OK: corretor desativado, leads na roleta da equipe".
-- A roleta roda num dia sem dados reais (segunda 21/01/2030, horário de Recife).
BEGIN;

DO $$
DECLARE
  g uuid := gen_random_uuid();   -- gerente da equipe 1
  g2 uuid := gen_random_uuid();  -- gerente da equipe 2
  d uuid := gen_random_uuid();   -- corretor da equipe 1 que vai ser desativado
  a uuid := gen_random_uuid();   -- corretor da equipe 1, foco em X
  o uuid := gen_random_uuid();   -- corretor da equipe 2, foco em X e Y (chega primeiro)
  e1 uuid; e2 uuid;
  x uuid; y uuid;
  l1 uuid; l2 uuid; l3 uuid; l4 uuid; l5 uuid; l6 uuid;
  cli uuid;
  r record;
  t0 timestamptz := '2030-01-21 10:00-03';
BEGIN
  INSERT INTO auth.users (id, email, aud, role)
  SELECT u, 'equipe-' || n || '@exemplo.invalid', 'authenticated', 'authenticated'
    FROM unnest(ARRAY[g, g2, d, a, o], ARRAY['g', 'g2', 'd', 'a', 'o']) AS t(u, n);
  INSERT INTO public.profiles (id, nome, email, ativo, cargo, status) VALUES
    (g, 'Equipe Gerente 1', 'equipe-g@exemplo.invalid', true, 'gerente', 'aprovado'),
    (g2, 'Equipe Gerente 2', 'equipe-g2@exemplo.invalid', true, 'gerente', 'aprovado'),
    (d, 'Equipe D', 'equipe-d@exemplo.invalid', true, 'corretor', 'aprovado'),
    (a, 'Equipe A', 'equipe-a@exemplo.invalid', true, 'corretor', 'aprovado'),
    (o, 'Equipe O', 'equipe-o@exemplo.invalid', true, 'corretor', 'aprovado')
  ON CONFLICT (id) DO UPDATE
    SET nome = EXCLUDED.nome, email = EXCLUDED.email, ativo = EXCLUDED.ativo,
        cargo = EXCLUDED.cargo, status = EXCLUDED.status;
  INSERT INTO public.equipes (nome, gerente_id) VALUES ('Teste Equipe 1 ' || g, g) RETURNING id INTO e1;
  INSERT INTO public.equipes (nome, gerente_id) VALUES ('Teste Equipe 2 ' || g2, g2) RETURNING id INTO e2;
  UPDATE public.profiles SET equipe_id = e1 WHERE id IN (d, a);
  UPDATE public.profiles SET equipe_id = e2 WHERE id = o;

  SELECT e.id INTO x FROM public.empreendimentos e ORDER BY e.criado_em, e.id LIMIT 1;
  SELECT e.id INTO y FROM public.empreendimentos e WHERE e.id <> x ORDER BY e.criado_em, e.id LIMIT 1;
  IF y IS NULL THEN RAISE EXCEPTION 'O teste precisa de pelo menos 2 empreendimentos cadastrados.'; END IF;
  INSERT INTO public.corretor_focos (corretor_id, empreendimento_id) VALUES (d, x), (d, y), (a, x), (o, x), (o, y);

  -- Leads de D: X em atendimento, Y novo, sem empreendimento, convertido, com venda pendente.
  INSERT INTO public.leads (nome, empreendimento_id, corretor_id, status) VALUES ('Equipe Um', x, d, 'em_atendimento') RETURNING id INTO l1;
  INSERT INTO public.leads (nome, empreendimento_id, corretor_id, status) VALUES ('Equipe Dois', y, d, 'novo') RETURNING id INTO l2;
  INSERT INTO public.leads (nome, empreendimento_id, corretor_id, status) VALUES ('Equipe Três', NULL, d, 'novo') RETURNING id INTO l3;
  INSERT INTO public.leads (nome, empreendimento_id, corretor_id, status) VALUES ('Equipe Quatro', x, d, 'convertido') RETURNING id INTO l4;
  INSERT INTO public.leads (nome, empreendimento_id, corretor_id, status) VALUES ('Equipe Cinco', x, d, 'em_atendimento') RETURNING id INTO l5;
  INSERT INTO public.clientes (nome, corretor_id, lead_id) VALUES ('Equipe Cinco', d, l5) RETURNING id INTO cli;
  INSERT INTO public.vendas (corretor_id, cliente_id, valor, status) VALUES (d, cli, 1, 'pendente');

  -- 1. O gerente desativa D.
  UPDATE public.profiles SET ativo = false WHERE id = d;

  -- X: A (da equipe) tem foco -> roleta da equipe.
  SELECT * INTO r FROM public.leads WHERE id = l1;
  IF r.corretor_id IS NOT NULL OR r.status <> 'novo' OR NOT r.atendido_antes
     OR r.roleta_equipe_id IS DISTINCT FROM e1 OR r.aguardando_gerente_id IS NOT NULL THEN
    RAISE EXCEPTION '1: o lead de X devia ir para a roleta da equipe 1';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.lead_atividades WHERE lead_id = l1 AND descricao = 'Voltou para a roleta da equipe: Equipe D foi desativado.') THEN
    RAISE EXCEPTION '1: faltou o histórico do lead de X';
  END IF;
  -- Y: só O tem foco, mas é de outra equipe -> fica com o gerente.
  SELECT * INTO r FROM public.leads WHERE id = l2;
  IF r.corretor_id IS NOT NULL OR r.aguardando_gerente_id IS DISTINCT FROM g OR r.roleta_equipe_id IS DISTINCT FROM e1 THEN
    RAISE EXCEPTION '1: o lead de Y devia ficar com o gerente 1';
  END IF;
  -- Sem empreendimento -> fica com o gerente.
  IF (SELECT aguardando_gerente_id FROM public.leads WHERE id = l3) IS DISTINCT FROM g THEN
    RAISE EXCEPTION '1: lead sem empreendimento devia ficar com o gerente';
  END IF;
  -- Convertido e com venda pendente continuam com D.
  IF (SELECT corretor_id FROM public.leads WHERE id = l4) IS DISTINCT FROM d
     OR (SELECT corretor_id FROM public.leads WHERE id = l5) IS DISTINCT FROM d THEN
    RAISE EXCEPTION '1: convertido e venda pendente não podiam sair de D';
  END IF;

  -- 2. Roleta: O chegou primeiro, mas o lead de X só vai para A (mesma equipe). O lead de Y não sai do gerente.
  INSERT INTO public.roleta_chegadas (dia, corretor_id, chegou_em, ordem, apto) VALUES
    ('2030-01-21', o, '2030-01-21 08:00-03', 1, true),
    ('2030-01-21', a, '2030-01-21 08:01-03', 2, true);
  UPDATE public.leads SET roleta_desde = t0 - interval '5 minutes' WHERE id IN (l1, l2, l3);
  INSERT INTO public.leads (nome, empreendimento_id, status, criado_em)
  VALUES ('Equipe Seis', x, 'novo', t0 - interval '4 minutes') RETURNING id INTO l6;
  PERFORM public.roleta_distribuir(t0);
  IF (SELECT corretor_id FROM public.leads WHERE id = l1) IS DISTINCT FROM a THEN
    RAISE EXCEPTION '2: o lead de X devia ir para A, da equipe 1';
  END IF;
  IF (SELECT corretor_id FROM public.leads WHERE id = l6) IS DISTINCT FROM o THEN
    RAISE EXCEPTION '2: lead novo da fila geral segue a fila (O, que chegou primeiro)';
  END IF;
  IF (SELECT corretor_id FROM public.leads WHERE id = l2) IS NOT NULL
     OR (SELECT corretor_id FROM public.leads WHERE id = l3) IS NOT NULL THEN
    RAISE EXCEPTION '2: lead com o gerente não entra na roleta';
  END IF;

  -- 3. A não aceita: o lead volta para a roleta, mas continua na equipe (volta para A, não para O).
  PERFORM public.roleta_distribuir(t0 + interval '10 minutes');
  IF (SELECT corretor_id FROM public.leads WHERE id = l1) IS DISTINCT FROM a
     OR (SELECT count(*) FROM public.roleta_entregas WHERE lead_id = l1 AND corretor_id = o) > 0 THEN
    RAISE EXCEPTION '3: o lead da equipe não podia ir para outra equipe';
  END IF;

  -- 4. Devolver para a fila geral (cliente que volta) limpa a equipe e o gerente.
  PERFORM public.devolver_lead_roleta(l2, 'teste');
  SELECT * INTO r FROM public.leads WHERE id = l2;
  IF r.roleta_equipe_id IS NOT NULL OR r.aguardando_gerente_id IS NOT NULL THEN
    RAISE EXCEPTION '4: devolver_lead_roleta devia limpar a equipe e o gerente';
  END IF;
END $$;

SELECT 'OK: corretor desativado, leads na roleta da equipe' AS resultado;

ROLLBACK;
