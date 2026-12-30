-- Teste da migração 20270102_cliente_volta_dentro_das_72_horas.sql (rodar depois dela).
-- Cria perfis, focos e leads falsos e termina com ROLLBACK: nada fica gravado.
--   psql "$DATABASE_URL_TESTE" -v ON_ERROR_STOP=1 -f src/db/tests/cliente_volta_dentro_das_72_horas.test.sql
-- Se todas as conferências passarem, mostra "OK: cliente volta dentro das 72 horas".
BEGIN;

DO $$
DECLARE
  a uuid := gen_random_uuid(); b uuid := gen_random_uuid();
  x uuid; l uuid; cli uuid; r record;
  nove constant timestamptz := '2030-01-29 09:30-03';
BEGIN
  DELETE FROM public.feriados f WHERE f.dia BETWEEN current_date - 30 AND current_date;
  INSERT INTO auth.users (id, email, aud, role) VALUES
    (a, 'v72-a@exemplo.invalid', 'authenticated', 'authenticated'), (b, 'v72-b@exemplo.invalid', 'authenticated', 'authenticated');
  INSERT INTO public.profiles (id, nome, email, ativo, cargo, status) VALUES
    (a, 'V72 A', 'v72-a@exemplo.invalid', true, 'corretor', 'aprovado'), (b, 'V72 B', 'v72-b@exemplo.invalid', true, 'corretor', 'aprovado')
  ON CONFLICT (id) DO UPDATE SET nome = EXCLUDED.nome, ativo = true, cargo = EXCLUDED.cargo, status = EXCLUDED.status;
  SELECT e.id INTO x FROM public.empreendimentos e ORDER BY e.criado_em, e.id LIMIT 1;
  UPDATE public.empreendimentos SET diretoria_id = NULL WHERE id = x;
  DELETE FROM public.corretor_focos f WHERE f.empreendimento_id = x;
  INSERT INTO public.corretor_focos (corretor_id, empreendimento_id) VALUES (a, x), (b, x);
  -- A chegou primeiro: sem a regra, o lead voltaria para ele.
  INSERT INTO public.roleta_chegadas (dia, corretor_id, chegou_em, ordem, apto, reserva) VALUES
    ('2030-01-29', a, '2030-01-29 08:10-03', 1, true, false), ('2030-01-29', b, '2030-01-29 08:20-03', 2, true, false);
  UPDATE public.leads SET roleta_desde = '-infinity' WHERE corretor_id IS NULL;

  -- 1. Dentro das 72 horas: continua com A.
  INSERT INTO public.leads (nome, telefone, empreendimento_id, corretor_id, status, criado_em, atribuido_em, movimentado_em)
  VALUES ('V72 1', '00830000001', x, a, 'em_atendimento', now() - interval '71 hours', now() - interval '71 hours', now() - interval '71 hours') RETURNING id INTO l;
  PERFORM public.registrar_lead_site('V72 1', NULL, '00830000001', x, 'Voltei');
  IF (SELECT corretor_id FROM public.leads WHERE id = l) IS DISTINCT FROM a THEN RAISE EXCEPTION '1: dentro das 72 horas continua com o corretor'; END IF;

  -- 2. Passou das 72 horas: sai de A na hora, como lead novo, e a roleta entrega para B, mesmo com A na frente.
  INSERT INTO public.leads (nome, telefone, empreendimento_id, corretor_id, status, criado_em, atribuido_em, movimentado_em, mensagem)
  VALUES ('V72 2', '00830000002', x, a, 'em_atendimento', now() - interval '73 hours', now() - interval '73 hours', now() - interval '73 hours', 'Antiga') RETURNING id INTO l;
  INSERT INTO public.clientes (nome, telefone, corretor_id, lead_id) VALUES ('V72 2', '00830000002', a, l) RETURNING id INTO cli;
  PERFORM public.registrar_lead_site('V72 2', NULL, '00830000002', x, 'Voltei');
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.corretor_id IS NOT NULL OR r.status <> 'novo' OR r.mensagem <> 'Voltei' OR r.nao_volta_para <> ARRAY[a] THEN RAISE EXCEPTION '2: devia entrar na roleta como novo'; END IF;
  IF (SELECT corretor_id FROM public.clientes WHERE id = cli) IS NOT NULL THEN RAISE EXCEPTION '2: o cliente devia sair da carteira de quem perdeu'; END IF;
  UPDATE public.leads SET roleta_desde = nove WHERE id = l;
  PERFORM public.roleta_distribuir(nove);
  IF (SELECT corretor_id FROM public.leads WHERE id = l) IS DISTINCT FROM b THEN RAISE EXCEPTION '2: devia ir para B, e não para quem perdeu'; END IF;

  -- 3. Mais de 72 horas, mas em contato: retorno combinado ou visita marcada seguram o lead com A.
  INSERT INTO public.leads (nome, telefone, empreendimento_id, corretor_id, status, criado_em, atribuido_em, movimentado_em)
  VALUES ('V72 3', '00830000003', x, a, 'em_atendimento', now() - interval '5 days', now() - interval '5 days', now() - interval '4 days') RETURNING id INTO l;
  INSERT INTO public.agendamentos (lead_id, corretor_id, empreendimento_id, data_hora, status) VALUES (l, a, x, now() + interval '1 day', 'agendado');
  PERFORM public.registrar_lead_site('V72 3', NULL, '00830000003', x, NULL);
  IF (SELECT corretor_id FROM public.leads WHERE id = l) IS DISTINCT FROM a THEN RAISE EXCEPTION '3: com visita marcada continua com o corretor'; END IF;

  -- 4. Cadastrado pelo próprio corretor não tem prazo: continua com ele.
  INSERT INTO public.leads (nome, telefone, empreendimento_id, corretor_id, status, origem, criado_em, atribuido_em, movimentado_em)
  VALUES ('V72 4', '00830000004', x, a, 'em_atendimento', 'corretor', now() - interval '20 days', now() - interval '20 days', now() - interval '20 days') RETURNING id INTO l;
  PERFORM public.registrar_lead_site('V72 4', NULL, '00830000004', x, NULL);
  IF (SELECT corretor_id FROM public.leads WHERE id = l) IS DISTINCT FROM a THEN RAISE EXCEPTION '4: cliente do próprio corretor continua com ele'; END IF;

  -- 5. Feriado não conta: 73 horas com um feriado no meio ainda está no prazo.
  INSERT INTO public.feriados (dia, nome) VALUES ((now() AT TIME ZONE 'America/Recife')::date - 1, 'Teste') ON CONFLICT DO NOTHING;
  INSERT INTO public.leads (nome, telefone, empreendimento_id, corretor_id, status, criado_em, atribuido_em, movimentado_em)
  VALUES ('V72 5', '00830000005', x, a, 'em_atendimento', now() - interval '73 hours', now() - interval '73 hours', now() - interval '73 hours') RETURNING id INTO l;
  PERFORM public.registrar_lead_site('V72 5', NULL, '00830000005', x, NULL);
  IF (SELECT corretor_id FROM public.leads WHERE id = l) IS DISTINCT FROM a THEN RAISE EXCEPTION '5: feriado não conta nas 72 horas'; END IF;
END;
$$;

SELECT 'OK: cliente volta dentro das 72 horas' AS resultado;
ROLLBACK;
