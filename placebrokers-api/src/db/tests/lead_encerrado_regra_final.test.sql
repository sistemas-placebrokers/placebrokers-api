-- Teste da migração 20261230_lead_encerrado_regra_final.sql (rodar depois dela).
-- Cria perfis, equipes, empreendimentos e leads falsos e termina com ROLLBACK: nada fica gravado.
--   psql "$DATABASE_URL_TESTE" -v ON_ERROR_STOP=1 -f src/db/tests/lead_encerrado_regra_final.test.sql
-- Se todas as conferências passarem, mostra "OK: regra final do lead encerrado".
-- A roleta roda num dia sem dados reais (terça 29/01/2030, horário de Recife).
BEGIN;

DO $$
DECLARE
  g uuid := gen_random_uuid(); d uuid := gen_random_uuid(); d2 uuid := gen_random_uuid();
  a uuid := gen_random_uuid(); b uuid := gen_random_uuid(); c uuid := gen_random_uuid();  -- a e b: diretoria 1; c: diretoria 2
  dir1 uuid; dir2 uuid; e1 uuid; e2 uuid; x uuid; y uuid; z uuid; l uuid; cli uuid; r record; j jsonb; n integer; m text;
  nove constant timestamptz := '2030-01-29 09:30-03';
BEGIN
  INSERT INTO auth.users (id, email, aud, role)
  SELECT u, 'enc-' || t || '@exemplo.invalid', 'authenticated', 'authenticated'
    FROM unnest(ARRAY[g, d, d2, a, b, c], ARRAY['g', 'd', 'd2', 'a', 'b', 'c']) AS q(u, t);
  INSERT INTO public.diretorias (nome) VALUES ('Teste Enc 1 ' || a) RETURNING id INTO dir1;
  INSERT INTO public.diretorias (nome) VALUES ('Teste Enc 2 ' || a) RETURNING id INTO dir2;
  INSERT INTO public.equipes (nome, diretoria_id) VALUES ('Teste Enc 1 ' || a, dir1) RETURNING id INTO e1;
  INSERT INTO public.equipes (nome, diretoria_id) VALUES ('Teste Enc 2 ' || a, dir2) RETURNING id INTO e2;
  INSERT INTO public.profiles (id, nome, email, ativo, cargo, status, equipe_id, diretoria_id) VALUES
    (g, 'Enc Gerente', 'enc-g@exemplo.invalid', true, 'gerente', 'aprovado', NULL, NULL),
    (d, 'Enc Diretor 1', 'enc-d@exemplo.invalid', true, 'diretor', 'aprovado', NULL, dir1),
    (d2, 'Enc Diretor 2', 'enc-d2@exemplo.invalid', true, 'diretor', 'aprovado', NULL, dir2),
    (a, 'Enc A', 'enc-a@exemplo.invalid', true, 'corretor', 'aprovado', e1, NULL),
    (b, 'Enc B', 'enc-b@exemplo.invalid', true, 'corretor', 'aprovado', e1, NULL),
    (c, 'Enc C', 'enc-c@exemplo.invalid', true, 'corretor', 'aprovado', e2, NULL)
  ON CONFLICT (id) DO UPDATE SET nome = EXCLUDED.nome, email = EXCLUDED.email, ativo = EXCLUDED.ativo, cargo = EXCLUDED.cargo,
    status = EXCLUDED.status, equipe_id = EXCLUDED.equipe_id, diretoria_id = EXCLUDED.diretoria_id;

  -- x: a, b e c têm foco. y: só a. z (diretoria 1): a e c.
  SELECT e.id INTO x FROM public.empreendimentos e ORDER BY e.criado_em, e.id LIMIT 1;
  SELECT e.id INTO y FROM public.empreendimentos e WHERE e.id <> x ORDER BY e.criado_em, e.id LIMIT 1;
  SELECT e.id INTO z FROM public.empreendimentos e WHERE e.id NOT IN (x, y) ORDER BY e.criado_em, e.id LIMIT 1;
  IF z IS NULL THEN RAISE EXCEPTION 'O teste precisa de pelo menos 3 empreendimentos cadastrados.'; END IF;
  DELETE FROM public.corretor_focos f WHERE f.empreendimento_id IN (x, y, z);
  UPDATE public.empreendimentos SET diretoria_id = NULL WHERE id IN (x, y);
  UPDATE public.empreendimentos SET diretoria_id = dir1 WHERE id = z;
  INSERT INTO public.corretor_focos (corretor_id, empreendimento_id) VALUES (a, x), (b, x), (c, x), (a, y), (a, z), (c, z);
  -- a chegou primeiro: sem a regra, tudo voltaria para ele.
  INSERT INTO public.roleta_chegadas (dia, corretor_id, chegou_em, ordem, apto, reserva) VALUES
    ('2030-01-29', a, '2030-01-29 08:10-03', 1, true, false), ('2030-01-29', b, '2030-01-29 08:20-03', 2, true, false);
  -- Os leads que já existem no banco de teste não entram na conta.
  UPDATE public.leads SET roleta_desde = '-infinity' WHERE corretor_id IS NULL;

  -- 1. Encerrar: sai da roleta e do painel, cancela só a visita futura e continua no banco, com quem encerrou.
  INSERT INTO public.leads (nome, telefone, email, empreendimento_id, corretor_id, status, atribuido_em, mensagem)
  VALUES ('Enc 1', '00810000001', 'enc1@exemplo.invalid', x, a, 'em_atendimento', now(), 'Mensagem antiga') RETURNING id INTO l;
  INSERT INTO public.clientes (nome, telefone, corretor_id, lead_id) VALUES ('Enc 1', '00810000001', a, l) RETURNING id INTO cli;
  INSERT INTO public.agendamentos (cliente_id, corretor_id, empreendimento_id, data_hora, status) VALUES
    (cli, a, x, now() + interval '2 days', 'confirmado'), (cli, a, x, now() - interval '2 days', 'realizado');
  PERFORM public.marcar_saida_do_lead(l, a, 'desistiu');
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.status <> 'perdido' OR r.saida_motivo <> 'desistiu' OR r.corretor_id <> a OR r.no_painel_desde IS NOT NULL THEN RAISE EXCEPTION '1: encerrar'; END IF;
  IF (SELECT string_agg(g2.status::text, ',' ORDER BY g2.data_hora) FROM public.agendamentos g2 WHERE g2.cliente_id = cli) <> 'realizado,cancelado' THEN
    RAISE EXCEPTION '1: a visita futura devia ser cancelada e a passada devia ficar';
  END IF;
  PERFORM public.roleta_distribuir(nove);
  IF (SELECT status FROM public.leads WHERE id = l) <> 'perdido' THEN RAISE EXCEPTION '1: encerrado não entra na roleta'; END IF;
  IF EXISTS (SELECT 1 FROM public.leads_em_contagem() q WHERE q.lead_id = l) THEN RAISE EXCEPTION '1: encerrado não conta para o painel'; END IF;

  -- 2. Voltou com o lead encerrado: sai do corretor antigo na hora, entra como novo e vai para B, mesmo com A na frente da fila.
  PERFORM public.registrar_lead_site('Enc 1', 'enc1@exemplo.invalid', '00810000001', x, 'Mensagem nova');
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.corretor_id IS NOT NULL OR r.status <> 'novo' OR r.saida_motivo IS NOT NULL OR r.nao_volta_para <> ARRAY[a]
     OR r.mensagem <> 'Mensagem nova' OR r.tentativas <> 0 OR r.etapas <> '{}' THEN RAISE EXCEPTION '2: devia voltar como novo, sem corretor'; END IF;
  IF (SELECT corretor_id FROM public.clientes WHERE id = cli) IS NOT NULL THEN RAISE EXCEPTION '2: o cliente devia sair da carteira de quem encerrou'; END IF;
  UPDATE public.leads SET roleta_desde = nove WHERE id = l;
  PERFORM public.roleta_distribuir(nove);
  IF (SELECT corretor_id FROM public.leads WHERE id = l) IS DISTINCT FROM b THEN RAISE EXCEPTION '2: devia ir para B, e não para quem encerrou'; END IF;
  PERFORM public.aceitar_lead(l, b);
  IF (SELECT corretor_id FROM public.clientes WHERE id = cli) IS DISTINCT FROM b THEN RAISE EXCEPTION '2: o cliente acompanha quem aceitou'; END IF;

  -- 3. Lead aberto com corretor ativo: o cliente volta e continua com ele.
  PERFORM public.registrar_lead_site('Enc 1', 'enc1@exemplo.invalid', '00810000001', x, 'De novo');
  IF (SELECT corretor_id FROM public.leads WHERE id = l) IS DISTINCT FROM b THEN RAISE EXCEPTION '3: devia continuar com B'; END IF;

  -- 4. B perde para o painel. Nem B (perdeu) nem A (encerrou antes) pegam de volta; C pega e, se o cliente voltar, continua com C.
  UPDATE public.leads SET corretor_id = NULL, status = 'novo', atribuido_em = NULL, no_painel_desde = now(), roleta_desde = '-infinity' WHERE id = l;
  INSERT INTO public.painel_publicacoes (lead_id, corretor_anterior_id, dia, lote, parado_desde, publicado_em) VALUES (l, b, '2030-01-29', 1, now(), now());
  IF public.painel_pegar(l, b) <> 'era_seu' THEN RAISE EXCEPTION '4: quem perdeu não pega de volta'; END IF;
  IF public.painel_pegar(l, a) <> 'era_seu' THEN RAISE EXCEPTION '4: quem encerrou não pega de volta'; END IF;
  IF public.painel_pegar(l, c) <> 'pego' THEN RAISE EXCEPTION '4: C devia pegar'; END IF;
  PERFORM public.registrar_lead_site('Enc 1', 'enc1@exemplo.invalid', '00810000001', x, 'Mais uma vez');
  IF (SELECT corretor_id FROM public.leads WHERE id = l) IS DISTINCT FROM c THEN RAISE EXCEPTION '4: já pego no painel, continua com C'; END IF;

  -- 5. Voltou enquanto estava no painel: sai do painel e vai para a roleta. Os três com foco já encerraram ou perderam:
  --    vai para o diretor, sem esperar as 10h.
  UPDATE public.leads SET corretor_id = NULL, status = 'novo', atribuido_em = NULL, no_painel_desde = now(), roleta_desde = '-infinity' WHERE id = l;
  INSERT INTO public.painel_publicacoes (lead_id, corretor_anterior_id, dia, lote, parado_desde, publicado_em) VALUES (l, c, '2030-01-29', 1, now(), now());
  PERFORM public.registrar_lead_site('Enc 1', 'enc1@exemplo.invalid', '00810000001', x, 'Voltei');
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.no_painel_desde IS NOT NULL OR r.roleta_desde < now() - interval '1 minute' THEN RAISE EXCEPTION '5: devia sair do painel e entrar na roleta'; END IF;
  UPDATE public.leads SET roleta_desde = nove WHERE id = l;
  PERFORM public.roleta_distribuir(nove);
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.corretor_id IS NOT NULL OR r.aguardando_gerente_id IS DISTINCT FROM d THEN RAISE EXCEPTION '5: devia ir para o diretor de quem encerrou'; END IF;

  -- 6. Só quem encerrou tem o foco, e o empreendimento não tem diretoria: vai para o diretor da equipe dele.
  INSERT INTO public.leads (nome, telefone, email, empreendimento_id, corretor_id, status, atribuido_em)
  VALUES ('Enc 2', '00810000002', 'enc2@exemplo.invalid', y, a, 'em_atendimento', now()) RETURNING id INTO l;
  PERFORM public.marcar_saida_do_lead(l, g, 'ja_comprou');
  PERFORM public.registrar_lead_site('Enc 2', 'enc2@exemplo.invalid', '00810000002', y, NULL);
  UPDATE public.leads SET roleta_desde = nove WHERE id = l;
  PERFORM public.roleta_distribuir(nove);
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.corretor_id IS NOT NULL OR r.aguardando_gerente_id IS DISTINCT FROM d THEN RAISE EXCEPTION '6: devia ir para o diretor da equipe de A'; END IF;
  -- Empreendimento da diretoria 1: C tem o foco, mas é da diretoria 2. Também vai para o diretor 1.
  INSERT INTO public.leads (nome, telefone, email, empreendimento_id, corretor_id, status, atribuido_em)
  VALUES ('Enc 3', '00810000003', 'enc3@exemplo.invalid', z, a, 'em_atendimento', now()) RETURNING id INTO l;
  PERFORM public.marcar_saida_do_lead(l, a, 'sem_renda');
  PERFORM public.registrar_lead_site('Enc 3', 'enc3@exemplo.invalid', '00810000003', z, NULL);
  UPDATE public.leads SET roleta_desde = nove WHERE id = l;
  PERFORM public.roleta_distribuir(nove);
  IF (SELECT aguardando_gerente_id FROM public.leads WHERE id = l) IS DISTINCT FROM d THEN RAISE EXCEPTION '6: devia ir para o diretor do empreendimento'; END IF;
  -- Outro da diretoria com foco, mas fora da lista de hoje: espera, e não vai para o diretor antes das 10h.
  DELETE FROM public.roleta_chegadas WHERE dia = '2030-01-29' AND corretor_id = b;
  INSERT INTO public.corretor_focos (corretor_id, empreendimento_id) VALUES (b, z);
  UPDATE public.leads SET aguardando_gerente_id = NULL WHERE id = l;
  PERFORM public.roleta_distribuir(nove);
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.corretor_id IS NOT NULL OR r.aguardando_gerente_id IS NOT NULL THEN RAISE EXCEPTION '6: com outro foco na diretoria, espera a roleta'; END IF;

  -- 7. Encerrado sem corretor (o gerente encerrou enquanto distribuía): também volta para a roleta.
  INSERT INTO public.leads (nome, telefone, email, empreendimento_id, status, aguardando_gerente_id)
  VALUES ('Enc 4', '00810000004', 'enc4@exemplo.invalid', x, 'novo', g) RETURNING id INTO l;
  PERFORM public.marcar_saida_do_lead(l, g, 'desistiu');
  PERFORM public.registrar_lead_site('Enc 4', 'enc4@exemplo.invalid', '00810000004', x, NULL);
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.status <> 'novo' OR r.aguardando_gerente_id IS NOT NULL OR r.nao_volta_para <> '{}' THEN RAISE EXCEPTION '7: devia voltar para a roleta'; END IF;

  -- 8. Base de campanha: desistiu e sem renda entram; já comprou, número errado e não quer contato, não.
  FOREACH m IN ARRAY ARRAY['desistiu', 'sem_renda', 'ja_comprou', 'numero_errado', 'nao_quer_contato'] LOOP
    INSERT INTO public.leads (nome, telefone, email, empreendimento_id, corretor_id, status, criado_em, atribuido_em)
    VALUES ('Base ' || m, '0082' || lpad((random() * 9999999)::int::text, 7, '0'), m || '@exemplo.invalid', x, a, 'em_atendimento', '2020-03-10 12:00-03', '2020-03-10 12:00-03')
    RETURNING id INTO l;
    PERFORM public.marcar_saida_do_lead(l, a, m);
  END LOOP;
  j := public.gerar_base(g, ARRAY[a], 'Teste', x, NULL, '2020-03-10', '2020-03-10');
  IF (SELECT string_agg(i ->> 'nome', ',' ORDER BY i ->> 'nome') FROM jsonb_array_elements(j -> 'leads') i) <> 'Base desistiu,Base sem_renda' THEN
    RAISE EXCEPTION '8: base com os leads errados: %', j;
  END IF;

  -- 9. Não quer contato: guarda o telefone, reconhece o cliente que se cadastra de novo e não volta para quem encerrou.
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.telefone IS NULL OR r.saida_motivo <> 'nao_quer_contato' THEN RAISE EXCEPTION '9: o telefone fica guardado'; END IF;
  SELECT count(*) INTO n FROM public.leads;
  PERFORM public.registrar_lead_site('Outro nome', 'outro@exemplo.invalid', r.telefone, x, NULL);
  IF (SELECT count(*) FROM public.leads) <> n THEN RAISE EXCEPTION '9: devia reconhecer pelo telefone'; END IF;
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.status <> 'novo' OR r.corretor_id IS NOT NULL OR r.saida_motivo IS NOT NULL OR NOT a = ANY (r.nao_volta_para) THEN RAISE EXCEPTION '9: devia entrar como novo'; END IF;

  -- 10. Cadastrado pelo próprio corretor não vai para o painel, e feriado não conta nas 72 horas.
  INSERT INTO public.leads (nome, telefone, empreendimento_id, corretor_id, status, origem, criado_em, atribuido_em, movimentado_em)
  VALUES ('Enc 5', '00810000005', x, a, 'em_atendimento', 'corretor', now() - interval '20 days', now() - interval '20 days', now() - interval '20 days') RETURNING id INTO l;
  IF EXISTS (SELECT 1 FROM public.leads_em_contagem() q WHERE q.lead_id = l) THEN RAISE EXCEPTION '10: lead do próprio corretor não conta'; END IF;
  INSERT INTO public.feriados (dia, nome) VALUES ('2030-01-30', 'Teste') ON CONFLICT DO NOTHING;
  IF public.prazo_sem_feriado('2030-01-29 10:00-03', 72) <> '2030-02-02 10:00-03' THEN RAISE EXCEPTION '10: o feriado devia ficar fora das 72 horas'; END IF;
END;
$$;

SELECT 'OK: regra final do lead encerrado' AS resultado;
ROLLBACK;
