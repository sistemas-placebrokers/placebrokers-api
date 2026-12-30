-- Teste da migração 20261219_roleta_aceite_lead.sql (rodar depois dela).
-- Cria perfis e leads falsos (usa 2 empreendimentos que já existem) e termina com ROLLBACK: nada fica gravado.
-- Funciona no SQL Editor do Supabase e no psql:
--   psql "$DATABASE_URL_TESTE" -v ON_ERROR_STOP=1 -f src/db/tests/roleta_aceite_lead.test.sql
-- Se todas as conferências passarem, mostra "OK: aceite do lead em 10 minutos".
-- A roleta roda num dia sem dados reais (terça 15/01/2030, horário de Recife).
BEGIN;

DO $$
DECLARE
  a uuid := gen_random_uuid();  -- chegou 1º, foco em X e Y
  b uuid := gen_random_uuid();  -- chegou 2º, foco em X
  c uuid := gen_random_uuid();  -- chegou 3º, foco em X
  x uuid; y uuid;
  l1 uuid; l2 uuid; l3 uuid; l4 uuid; l5 uuid;
  cli uuid; vis uuid;
  r record;
  n integer;
  t0 timestamptz := '2030-01-15 10:00-03';
BEGIN
  INSERT INTO auth.users (id, email, aud, role) VALUES
    (a, 'aceite-a@exemplo.invalid', 'authenticated', 'authenticated'),
    (b, 'aceite-b@exemplo.invalid', 'authenticated', 'authenticated'),
    (c, 'aceite-c@exemplo.invalid', 'authenticated', 'authenticated');
  INSERT INTO public.profiles (id, nome, email, ativo, cargo, status) VALUES
    (a, 'Aceite A', 'aceite-a@exemplo.invalid', true, 'corretor', 'aprovado'),
    (b, 'Aceite B', 'aceite-b@exemplo.invalid', true, 'corretor', 'aprovado'),
    (c, 'Aceite C', 'aceite-c@exemplo.invalid', true, 'corretor', 'aprovado')
  ON CONFLICT (id) DO UPDATE
    SET nome = EXCLUDED.nome, email = EXCLUDED.email, ativo = EXCLUDED.ativo,
        cargo = EXCLUDED.cargo, status = EXCLUDED.status;
  SELECT e.id INTO x FROM public.empreendimentos e ORDER BY e.criado_em, e.id LIMIT 1;
  SELECT e.id INTO y FROM public.empreendimentos e WHERE e.id <> x ORDER BY e.criado_em, e.id LIMIT 1;
  IF y IS NULL THEN RAISE EXCEPTION 'O teste precisa de pelo menos 2 empreendimentos cadastrados.'; END IF;
  INSERT INTO public.corretor_focos (corretor_id, empreendimento_id) VALUES (a, x), (a, y), (b, x), (c, x);
  INSERT INTO public.roleta_chegadas (dia, corretor_id, chegou_em, ordem, apto) VALUES
    ('2030-01-15', a, '2030-01-15 07:00-03', 1, true),
    ('2030-01-15', b, '2030-01-15 07:01-03', 2, true),
    ('2030-01-15', c, '2030-01-15 07:02-03', 3, true);
  UPDATE public.roleta_regras SET prazo_aceite_min = 10;

  -- 1. Entrega com prazo: o lead vai para A, ainda "novo", com 10 minutos para aceitar.
  INSERT INTO public.leads (nome, telefone, empreendimento_id, status, criado_em)
  VALUES ('Cliente Aceite 1', '81900001001', x, 'novo', '2030-01-15 09:30-03') RETURNING id INTO l1;
  PERFORM public.roleta_distribuir(t0);
  SELECT * INTO r FROM public.leads WHERE id = l1;
  IF r.corretor_id IS DISTINCT FROM a OR r.status <> 'novo' OR r.aceite_ate <> t0 + interval '10 minutes' THEN
    RAISE EXCEPTION '1: devia ir para A com prazo de 10 min (corretor A? %, prazo %)', r.corretor_id = a, r.aceite_ate;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.roleta_entregas WHERE lead_id = l1 AND corretor_id = a AND aceito_em IS NULL) THEN
    RAISE EXCEPTION '1: faltou registrar a entrega';
  END IF;

  -- 2. Antes do prazo nada muda.
  PERFORM public.roleta_distribuir(t0 + interval '9 minutes');
  IF (SELECT corretor_id FROM public.leads WHERE id = l1) IS DISTINCT FROM a THEN
    RAISE EXCEPTION '2: o lead não podia sair de A antes do prazo';
  END IF;

  -- 3. Prazo vencido: sai de A, vai para B (A desceu para o fim da fila) e o gerente fica para ser avisado.
  PERFORM public.roleta_distribuir(t0 + interval '10 minutes');
  SELECT * INTO r FROM public.leads WHERE id = l1;
  IF r.corretor_id IS DISTINCT FROM b OR r.aceite_ate <> t0 + interval '20 minutes' THEN
    RAISE EXCEPTION '3: devia ir para B com prazo novo (corretor B? %)', r.corretor_id = b;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.roleta_entregas
                  WHERE lead_id = l1 AND corretor_id = a AND venceu_em IS NOT NULL AND gerente_avisado_em IS NULL) THEN
    RAISE EXCEPTION '3: a entrega de A devia ficar como vencida e com o aviso ao gerente pendente';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.lead_atividades WHERE lead_id = l1 AND descricao LIKE 'Não foi aceito em 10 min por Aceite A%') THEN
    RAISE EXCEPTION '3: faltou o registro no histórico';
  END IF;

  -- 4. Aceite: A não pode mais; B aceita, o lead vai para "em atendimento" e o cliente vem junto.
  INSERT INTO public.clientes (nome, corretor_id, lead_id) VALUES ('Cliente Aceite 1', c, l1) RETURNING id INTO cli;
  INSERT INTO public.agendamentos (cliente_id, corretor_id, data_hora, status)
  VALUES (cli, c, '2030-01-20 10:00-03', 'agendado') RETURNING id INTO vis;
  IF public.aceitar_lead(l1, a, t0 + interval '12 minutes') <> 'nao_e_seu' THEN RAISE EXCEPTION '4: A não podia aceitar'; END IF;
  IF public.aceitar_lead(l1, b, t0 + interval '12 minutes') <> 'aceito' THEN RAISE EXCEPTION '4: B devia conseguir aceitar'; END IF;
  SELECT * INTO r FROM public.leads WHERE id = l1;
  IF r.aceite_ate IS NOT NULL OR r.status <> 'em_atendimento' THEN RAISE EXCEPTION '4: aceite devia liberar o lead'; END IF;
  IF (SELECT corretor_id FROM public.clientes WHERE id = cli) <> b OR (SELECT corretor_id FROM public.agendamentos WHERE id = vis) <> b THEN
    RAISE EXCEPTION '4: cliente e visita futura deviam ir para B no aceite';
  END IF;
  IF public.aceitar_lead(l1, b, t0 + interval '13 minutes') <> 'ja_liberado' THEN RAISE EXCEPTION '4: segundo aceite devia ser neutro'; END IF;
  -- Depois do prazo original, o lead aceito não sai mais.
  PERFORM public.roleta_distribuir(t0 + interval '30 minutes');
  IF (SELECT corretor_id FROM public.leads WHERE id = l1) IS DISTINCT FROM b THEN RAISE EXCEPTION '4: lead aceito não pode sair'; END IF;

  -- 5. Fila: A deixou vencer (fim), B acabou de receber. Ordem agora: C (não recebeu), A, B.
  INSERT INTO public.leads (nome, empreendimento_id, status, criado_em)
  VALUES ('Cliente Aceite 2', x, 'novo', t0 + interval '31 minutes') RETURNING id INTO l2;
  INSERT INTO public.leads (nome, empreendimento_id, status, criado_em)
  VALUES ('Cliente Aceite 3', x, 'novo', t0 + interval '32 minutes') RETURNING id INTO l3;
  PERFORM public.roleta_distribuir(t0 + interval '33 minutes');
  IF (SELECT corretor_id FROM public.leads WHERE id = l2) IS DISTINCT FROM c
     OR (SELECT corretor_id FROM public.leads WHERE id = l3) IS DISTINCT FROM a THEN
    RAISE EXCEPTION '5: a fila devia ser C e depois A';
  END IF;

  -- 6. Só A tem foco em Y: sem aceite, o lead volta para ele mesmo (continua girando).
  INSERT INTO public.leads (nome, empreendimento_id, status, criado_em)
  VALUES ('Cliente Aceite 4', y, 'novo', t0 + interval '34 minutes') RETURNING id INTO l4;
  PERFORM public.roleta_distribuir(t0 + interval '35 minutes');
  PERFORM public.roleta_distribuir(t0 + interval '45 minutes');
  SELECT count(*) INTO n FROM public.roleta_entregas WHERE lead_id = l4 AND corretor_id = a;
  IF n <> 2 OR (SELECT corretor_id FROM public.leads WHERE id = l4) IS DISTINCT FROM a THEN
    RAISE EXCEPTION '6: o lead devia voltar para A (entregas %)', n;
  END IF;

  -- 7. Prazo configurável.
  UPDATE public.roleta_regras SET prazo_aceite_min = 5;
  INSERT INTO public.leads (nome, empreendimento_id, status, criado_em)
  VALUES ('Cliente Aceite 5', x, 'novo', t0 + interval '50 minutes') RETURNING id INTO l5;
  PERFORM public.roleta_distribuir(t0 + interval '51 minutes');
  SELECT * INTO r FROM public.leads WHERE id = l5;
  IF r.aceite_ate <> t0 + interval '56 minutes' THEN RAISE EXCEPTION '7: prazo devia ser 5 min (veio %)', r.aceite_ate; END IF;

  -- 8. Depois das 18h: o prazo vence e o lead sai, mas só volta a ser entregue no dia seguinte.
  UPDATE public.leads SET aceite_ate = '2030-01-15 18:03-03' WHERE id = l5;
  PERFORM public.roleta_distribuir('2030-01-15 18:05-03');
  SELECT * INTO r FROM public.leads WHERE id = l5;
  IF r.corretor_id IS NOT NULL OR r.aceite_ate IS NOT NULL OR r.status <> 'novo' THEN
    RAISE EXCEPTION '8: depois das 18h o lead vencido devia ficar sem corretor, esperando';
  END IF;
END $$;

SELECT 'OK: aceite do lead em 10 minutos' AS resultado;

ROLLBACK;
