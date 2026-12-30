-- Teste da migração 20261218_lead_volta_corretor_desativado.sql.
-- Rodar em banco de teste ou no piloto: cria perfis e leads falsos (usa 2 empreendimentos que já existem)
-- e termina com ROLLBACK (nada fica gravado).
-- Funciona no SQL Editor do Supabase e no psql:
--   psql "$DATABASE_URL_TESTE" -v ON_ERROR_STOP=1 -f src/db/tests/lead_volta_corretor_desativado.test.sql
-- Se todas as conferências passarem, mostra "OK: cliente que volta e corretor desativado".
-- A roleta roda num dia sem dados reais (terça 15/01/2030, 10h de Recife).
BEGIN;

DO $$
DECLARE
  a uuid := gen_random_uuid();  -- corretor ativo, foco em X e Y, 1º da lista
  b uuid := gen_random_uuid();  -- corretor ativo, foco em X e Y, 2º da lista
  d uuid := gen_random_uuid();  -- corretor que vai ser desativado
  x uuid;  -- dois empreendimentos que já existem (o catálogo tem muitos campos obrigatórios)
  y uuid;
  l1 uuid; l1b uuid; l2 uuid; l3 uuid; l4 uuid; l5 uuid; l6 uuid; l8 uuid;
  c4 uuid; c6 uuid; v_futura uuid; v_passada uuid;
  r record;
  n integer;
BEGIN
  -- profiles.id aponta para auth.users: cria os usuários antes (tudo some no ROLLBACK).
  INSERT INTO auth.users (id, email, aud, role) VALUES
    (a, 'teste-a@exemplo.invalid', 'authenticated', 'authenticated'),
    (b, 'teste-b@exemplo.invalid', 'authenticated', 'authenticated'),
    (d, 'teste-d@exemplo.invalid', 'authenticated', 'authenticated');
  -- ON CONFLICT: se algum gatilho do Auth já criou o perfil, só acerta os campos.
  INSERT INTO public.profiles (id, nome, email, ativo, cargo, status) VALUES
    (a, 'Teste A', 'teste-a@exemplo.invalid', true, 'corretor', 'aprovado'),
    (b, 'Teste B', 'teste-b@exemplo.invalid', true, 'corretor', 'aprovado'),
    (d, 'Teste D', 'teste-d@exemplo.invalid', true, 'corretor', 'aprovado')
  ON CONFLICT (id) DO UPDATE
    SET nome = EXCLUDED.nome, email = EXCLUDED.email, ativo = EXCLUDED.ativo,
        cargo = EXCLUDED.cargo, status = EXCLUDED.status;
  SELECT e.id INTO x FROM public.empreendimentos e ORDER BY e.criado_em, e.id LIMIT 1;
  SELECT e.id INTO y FROM public.empreendimentos e WHERE e.id <> x ORDER BY e.criado_em, e.id LIMIT 1;
  IF y IS NULL THEN RAISE EXCEPTION 'O teste precisa de pelo menos 2 empreendimentos cadastrados.'; END IF;
  INSERT INTO public.corretor_focos (corretor_id, empreendimento_id) VALUES (a, x), (a, y), (b, x), (b, y);
  INSERT INTO public.roleta_chegadas (dia, corretor_id, chegou_em, ordem, apto) VALUES
    ('2030-01-15', a, '2030-01-15 07:00-03', 1, true),
    ('2030-01-15', b, '2030-01-15 07:01-03', 2, true);

  -- 1. Cliente volta e o corretor está ativo: continua com ele, com o empreendimento novo.
  INSERT INTO public.leads (nome, email, telefone, empreendimento_id, corretor_id, status)
  VALUES ('Cliente Um', 'volta1@exemplo.invalid', '81900000001', x, a, 'em_atendimento') RETURNING id INTO l1;
  INSERT INTO public.leads (nome, email, telefone, empreendimento_id, corretor_id, status)
  VALUES ('Cliente Um B', 'volta1b@exemplo.invalid', '81900000011', x, a, 'perdido') RETURNING id INTO l1b;

  SELECT * INTO r FROM public.registrar_lead_site('Cliente Um', 'volta1@exemplo.invalid', '81900000001', y, 'Quero o Y');
  IF r.lead_id <> l1 OR NOT r.repetido THEN RAISE EXCEPTION '1: devia reaproveitar o lead'; END IF;
  SELECT * INTO r FROM public.leads WHERE id = l1;
  IF r.corretor_id <> a OR r.status <> 'em_atendimento' OR r.empreendimento_id <> y OR r.atendido_antes THEN
    RAISE EXCEPTION '1: lead com corretor ativo mudou errado: corretor %, status %, empreendimento novo? %', r.corretor_id = a, r.status, r.empreendimento_id = y;
  END IF;
  PERFORM public.registrar_lead_site('Cliente Um B', NULL, '(81) 90000-0011', y, NULL);
  SELECT * INTO r FROM public.leads WHERE id = l1b;
  IF r.corretor_id <> a OR r.status <> 'novo' OR r.empreendimento_id <> y THEN
    RAISE EXCEPTION '1: lead perdido devia reabrir como novo com o mesmo corretor e o empreendimento novo';
  END IF;

  -- Leads do corretor D: 2 perdido, 3 novo, 4 em atendimento (com cliente e visitas), 5 convertido,
  -- 6 em atendimento com venda pendente. 8: lead antigo sem corretor (fora dos 7 dias da roleta).
  INSERT INTO public.leads (nome, email, empreendimento_id, corretor_id, status)
  VALUES ('Cliente Dois', 'volta2@exemplo.invalid', x, d, 'perdido') RETURNING id INTO l2;
  INSERT INTO public.leads (nome, empreendimento_id, corretor_id, status, atribuido_em, notificado_em)
  VALUES ('Cliente Tres', x, d, 'novo', now(), now()) RETURNING id INTO l3;
  INSERT INTO public.leads (nome, empreendimento_id, corretor_id, status, criado_em)
  VALUES ('Cliente Quatro', x, d, 'em_atendimento', now() - interval '30 days') RETURNING id INTO l4;
  INSERT INTO public.leads (nome, empreendimento_id, corretor_id, status)
  VALUES ('Cliente Cinco', x, d, 'convertido') RETURNING id INTO l5;
  INSERT INTO public.leads (nome, empreendimento_id, corretor_id, status)
  VALUES ('Cliente Seis', x, d, 'em_atendimento') RETURNING id INTO l6;
  INSERT INTO public.leads (nome, empreendimento_id, status, criado_em)
  VALUES ('Cliente Oito', x, 'novo', '2030-01-01 10:00-03') RETURNING id INTO l8;

  INSERT INTO public.clientes (nome, corretor_id, lead_id) VALUES ('Cliente Quatro', d, l4) RETURNING id INTO c4;
  INSERT INTO public.agendamentos (cliente_id, corretor_id, data_hora, status)
  VALUES (c4, d, '2030-01-20 10:00-03', 'agendado') RETURNING id INTO v_futura;
  INSERT INTO public.agendamentos (cliente_id, corretor_id, data_hora, status)
  VALUES (c4, d, '2030-01-10 10:00-03', 'realizado') RETURNING id INTO v_passada;
  INSERT INTO public.clientes (nome, corretor_id, lead_id) VALUES ('Cliente Seis', d, l6) RETURNING id INTO c6;
  INSERT INTO public.vendas (corretor_id, cliente_id, valor, status) VALUES (d, c6, 1, 'pendente');

  -- 2. Corretor desativado: novo e em atendimento voltam para a roleta; os outros ficam com ele.
  UPDATE public.profiles SET ativo = false WHERE id = d;

  FOR r IN SELECT * FROM public.leads WHERE id IN (l3, l4) LOOP
    IF r.corretor_id IS NOT NULL OR r.status <> 'novo' OR NOT r.atendido_antes
       OR r.atribuido_em IS NOT NULL OR r.notificado_em IS NOT NULL OR r.roleta_desde < now() - interval '1 minute' THEN
      RAISE EXCEPTION '2: lead % devia voltar para a roleta agora, sem corretor e marcado', r.nome;
    END IF;
  END LOOP;
  SELECT count(*) INTO n FROM public.leads WHERE id IN (l2, l5, l6) AND corretor_id = d;
  IF n <> 3 THEN RAISE EXCEPTION '2: perdido, convertido e venda pendente deviam continuar com o corretor (ficaram %)', n; END IF;
  SELECT count(*) INTO n FROM public.lead_atividades
   WHERE lead_id IN (l3, l4) AND descricao = 'Voltou para a roleta: Teste D foi desativado.';
  IF n <> 2 THEN RAISE EXCEPTION '2: faltou o registro no histórico (%)', n; END IF;
  IF (SELECT corretor_id FROM public.clientes WHERE id = c4) <> d THEN
    RAISE EXCEPTION '2: o cliente só muda quando a roleta entrega';
  END IF;

  -- 3. Cliente volta e o corretor está desativado: sai dele e entra na roleta como lead novo.
  SELECT * INTO r FROM public.registrar_lead_site('Cliente Dois', 'VOLTA2@exemplo.invalid', NULL, y, NULL);
  IF r.lead_id <> l2 OR NOT r.repetido THEN RAISE EXCEPTION '3: devia reaproveitar o lead'; END IF;
  SELECT * INTO r FROM public.leads WHERE id = l2;
  IF r.corretor_id IS NOT NULL OR r.status <> 'novo' OR NOT r.atendido_antes OR r.empreendimento_id <> y THEN
    RAISE EXCEPTION '3: lead de corretor desativado devia ir para a roleta com o empreendimento novo';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.lead_atividades WHERE lead_id = l2 AND descricao LIKE '%estava encerrado e o cliente se cadastrou de novo%') THEN
    RAISE EXCEPTION '3: faltou o registro no histórico';
  END IF;

  -- 4. A roleta entrega os leads devolvidos (mesmo o criado há 30 dias) e leva o cliente junto.
  UPDATE public.leads SET roleta_desde = '2030-01-15 09:50-03' WHERE id IN (l2, l3, l4);
  PERFORM public.roleta_distribuir('2030-01-15 10:00-03'::timestamptz);

  SELECT count(*) INTO n FROM public.leads WHERE id IN (l2, l3, l4) AND corretor_id IN (a, b) AND roleta_dia = '2030-01-15';
  IF n <> 3 THEN RAISE EXCEPTION '4: a roleta devia entregar os 3 leads devolvidos (entregou %)', n; END IF;
  IF (SELECT corretor_id FROM public.leads WHERE id = l8) IS NOT NULL THEN
    RAISE EXCEPTION '4: lead fora dos 7 dias da roleta não devia ser entregue';
  END IF;
  SELECT corretor_id INTO r FROM public.leads WHERE id = l4;
  -- Com o aceite em 10 minutos (20261219_roleta_aceite_lead.sql), o cliente só muda de corretor no aceite.
  IF to_regprocedure('public.aceitar_lead(uuid, uuid, timestamptz)') IS NOT NULL THEN
    EXECUTE 'SELECT public.aceitar_lead($1, $2, $3)' USING l4, r.corretor_id, '2030-01-15 10:01-03'::timestamptz;
  END IF;
  IF (SELECT corretor_id FROM public.clientes WHERE id = c4) <> r.corretor_id
     OR (SELECT corretor_id FROM public.agendamentos WHERE id = v_futura) <> r.corretor_id THEN
    RAISE EXCEPTION '4: cliente e visita futura deviam ir para o novo corretor';
  END IF;
  IF (SELECT corretor_id FROM public.agendamentos WHERE id = v_passada) <> d THEN
    RAISE EXCEPTION '4: visita que já passou fica com quem atendeu';
  END IF;
  IF NOT (SELECT atendido_antes FROM public.leads WHERE id = l4) THEN
    RAISE EXCEPTION '4: a marca "já foi atendido antes" deve continuar depois da entrega';
  END IF;
END $$;

SELECT 'OK: cliente que volta e corretor desativado' AS resultado;

ROLLBACK;
