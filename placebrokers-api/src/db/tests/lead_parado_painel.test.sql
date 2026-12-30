-- Teste da migração 20261222_lead_parado_painel.sql (rodar depois da 20261228_lead_parado_contato_real.sql, que mudou
-- o que recomeça o prazo).
-- Cria perfis, equipe e leads falsos (usa 1 empreendimento que já existe) e termina com ROLLBACK:
-- nada fica gravado. Funciona no SQL Editor do Supabase e no psql:
--   psql "$DATABASE_URL_TESTE" -v ON_ERROR_STOP=1 -f src/db/tests/lead_parado_painel.test.sql
-- Se todas as conferências passarem, mostra "OK: lead parado, painel em lotes e Peguei".
-- O painel roda numa semana sem dados reais (a de segunda 21/01/2030, horário de Recife).
BEGIN;

-- Dentro desta transação, os leads que já existem não podem entrar no painel do teste.
UPDATE public.leads SET movimentado_em = '2031-01-01', no_painel_desde = NULL;
UPDATE public.roleta_regras SET painel_limite_dia = 20, painel_limite_corretor = 2;

DO $$
DECLARE
  g uuid := gen_random_uuid();   -- gerente
  a uuid := gen_random_uuid();   -- corretor que deixa os leads parados
  b uuid := gen_random_uuid();   -- corretor que pega no painel
  c uuid := gen_random_uuid();   -- corretor da equipe que recebe o lead do desativado
  e1 uuid; x uuid;
  l uuid; n uuid; cli uuid;
  ls uuid[];
  r record;
  i integer;
  antes timestamptz := '2020-01-01 10:00-03';  -- anterior a hoje, para ver o gatilho gravar now()
  velho timestamptz := '2029-12-01 10:00-03';
  seg timestamptz := '2030-01-21 08:00-03';  -- segunda, 8h
BEGIN
  INSERT INTO auth.users (id, email, aud, role)
  SELECT u, 'painel-' || k || '@exemplo.invalid', 'authenticated', 'authenticated'
    FROM unnest(ARRAY[g, a, b, c], ARRAY['g', 'a', 'b', 'c']) AS t(u, k);
  INSERT INTO public.profiles (id, nome, email, ativo, cargo, status) VALUES
    (g, 'Painel Gerente', 'painel-g@exemplo.invalid', true, 'gerente', 'aprovado'),
    (a, 'Painel A', 'painel-a@exemplo.invalid', true, 'corretor', 'aprovado'),
    (b, 'Painel B', 'painel-b@exemplo.invalid', true, 'corretor', 'aprovado'),
    (c, 'Painel C', 'painel-c@exemplo.invalid', true, 'corretor', 'aprovado')
  ON CONFLICT (id) DO UPDATE
    SET nome = EXCLUDED.nome, email = EXCLUDED.email, ativo = EXCLUDED.ativo,
        cargo = EXCLUDED.cargo, status = EXCLUDED.status;
  INSERT INTO public.equipes (nome, gerente_id) VALUES ('Teste Painel ' || g, g) RETURNING id INTO e1;
  UPDATE public.profiles SET equipe_id = e1 WHERE id IN (a, c);
  SELECT e.id INTO x FROM public.empreendimentos e ORDER BY e.criado_em, e.id LIMIT 1;

  -- 1. O que recomeça o prazo está em lead_parado_contato_real.test.sql. Aqui, o lead e o cliente dele.
  INSERT INTO public.leads (nome, telefone, empreendimento_id, corretor_id, status, atribuido_em)
  VALUES ('Painel Um', '81900000001', x, a, 'em_atendimento', velho) RETURNING id INTO l;
  INSERT INTO public.clientes (nome, corretor_id, lead_id) VALUES ('Painel Um', a, l) RETURNING id INTO cli;
  -- O aviso ao corretor não é movimentação dele.
  UPDATE public.leads SET movimentado_em = antes WHERE id = l;
  UPDATE public.leads SET notificado_em = now() WHERE id = l;
  IF (SELECT movimentado_em FROM public.leads WHERE id = l) <> antes THEN
    RAISE EXCEPTION '1: marcar o aviso não podia contar como movimentação';
  END IF;

  -- 2. Aviso com 48 horas, painel com 72. Parado desde sexta, 10h: domingo conta.
  UPDATE public.leads SET movimentado_em = '2030-01-18 10:00-03' WHERE id = l;
  IF (SELECT count(*) FROM public.painel_avisar_parados('2030-01-20 09:59-03')) <> 0 THEN
    RAISE EXCEPTION '2: antes de 48 horas não tem aviso';
  END IF;
  SELECT * INTO r FROM public.painel_avisar_parados('2030-01-20 10:00-03');
  IF r.lead_id IS DISTINCT FROM l OR r.corretor_id <> a THEN RAISE EXCEPTION '2: faltou o aviso de 48 horas (domingo)'; END IF;
  IF (SELECT count(*) FROM public.painel_avisar_parados('2030-01-20 10:01-03')) <> 0 THEN
    RAISE EXCEPTION '2: o aviso é um só por contagem';
  END IF;
  IF public.painel_publicar(seg) <> 0 THEN RAISE EXCEPTION '2: às 8h de segunda ainda faltavam 2 horas para as 72'; END IF;
  IF public.painel_publicar('2030-01-21 11:00-03') <> 1 THEN RAISE EXCEPTION '2: devia sair no lote das 11h'; END IF;
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.corretor_id IS NOT NULL OR r.no_painel_desde IS NULL OR r.status <> 'novo' OR NOT r.atendido_antes THEN
    RAISE EXCEPTION '2: o lead publicado devia sair do corretor';
  END IF;
  IF (SELECT corretor_id FROM public.clientes WHERE id = cli) IS NOT NULL THEN
    RAISE EXCEPTION '2: o cliente continuou na carteira de quem perdeu o lead';
  END IF;
  -- A roleta não distribui lead do painel.
  INSERT INTO public.corretor_focos (corretor_id, empreendimento_id) VALUES (b, x), (c, x) ON CONFLICT DO NOTHING;
  INSERT INTO public.roleta_chegadas (dia, corretor_id, chegou_em, ordem, apto) VALUES ('2030-01-21', b, seg, 1, true);
  PERFORM public.roleta_distribuir('2030-01-21 11:05-03');
  IF (SELECT corretor_id FROM public.leads WHERE id = l) IS NOT NULL THEN RAISE EXCEPTION '2: a roleta pegou lead do painel'; END IF;

  -- 3. Peguei: quem perdeu não pega; o segundo corretor chega tarde; cliente vai junto.
  IF public.painel_pegar(l, a, '2030-01-21 11:10-03') <> 'era_seu' THEN RAISE EXCEPTION '3: quem perdeu não pega de volta'; END IF;
  IF public.painel_pegar(l, b, '2030-01-21 11:10-03') <> 'pego' THEN RAISE EXCEPTION '3: B devia pegar'; END IF;
  IF public.painel_pegar(l, c, '2030-01-21 11:10-03') <> 'ja_foi' THEN RAISE EXCEPTION '3: o lead já tinha ido'; END IF;
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.corretor_id <> b OR r.no_painel_desde IS NOT NULL OR r.status <> 'em_atendimento' OR r.roleta_desde = '-infinity' THEN
    RAISE EXCEPTION '3: o lead devia estar com B, em atendimento e fora do painel';
  END IF;
  IF (SELECT corretor_id FROM public.clientes WHERE id = cli) IS DISTINCT FROM b THEN RAISE EXCEPTION '3: o cliente devia ir junto'; END IF;
  DELETE FROM public.painel_publicacoes;
  UPDATE public.leads SET movimentado_em = '2031-01-01' WHERE id = l;

  -- 4. Retorno e visita. Todos parados há semanas, avisados há mais de 24 horas.
  --    Só vai ao painel quem não tem nada segurando.
  SELECT array_agg(q.id) INTO ls FROM (SELECT gen_random_uuid() AS id FROM generate_series(1, 7)) q;
  INSERT INTO public.leads (id, nome, corretor_id, status, atribuido_em, criado_em, origem)
  SELECT ls[k], 'Painel R' || k, a, 'em_atendimento', velho, CASE WHEN k = 6 THEN velho ELSE velho - interval '1 day' END,
         CASE WHEN k IN (6, 7) THEN 'corretor' ELSE 'site' END
    FROM generate_series(1, 7) k;
  INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao, proximo_contato_em, criado_em, resultado) VALUES
    (ls[1], a, 'observacao', 'Cliente viaja e volta dia 31', '2030-01-31 09:00-03', '2030-01-10 09:00-03', 'conversou'),  -- 21 dias, combinado
    (ls[2], a, 'observacao', 'Pediu para retornar em outro horário.', '2030-01-31 09:00-03', '2030-01-10 09:00-03', NULL), -- sem nota
    (ls[3], a, 'observacao', 'Só no ano que vem', '2031-01-10 09:00-03', '2029-12-10 09:00-03', 'conversou');                    -- passou dos 30 dias
  INSERT INTO public.clientes (nome, corretor_id, lead_id) VALUES ('Painel R4', a, ls[4]) RETURNING id INTO cli;
  INSERT INTO public.agendamentos (cliente_id, corretor_id, data_hora, criado_em, atualizado_em)
  VALUES (cli, a, '2030-01-26 10:00-03', '2030-01-10 09:00-03', '2030-01-10 09:00-03');                              -- visita no sábado
  INSERT INTO public.clientes (nome, corretor_id, lead_id) VALUES ('Painel R5', a, ls[5]) RETURNING id INTO cli;
  INSERT INTO public.vendas (corretor_id, cliente_id, valor) VALUES (a, cli, 1);                                      -- venda pendente
  -- ls[6]: cadastrado pelo próprio corretor (fica com ele). ls[7]: cadastrado por outro e repassado um dia depois.
  UPDATE public.leads SET movimentado_em = velho WHERE id = ANY (ls);
  UPDATE public.leads SET movimentado_em = '2030-01-10 09:00-03' WHERE id IN (ls[1], ls[4]); -- última conversa
  UPDATE public.leads SET movimentado_em = '2029-12-10 09:00-03' WHERE id = ls[3];
  PERFORM public.painel_avisar_parados('2030-01-20 08:00-03');
  IF public.painel_publicar(seg) <> 3 THEN
    RAISE EXCEPTION '4: deviam sair 3 leads (sem nota, mais de 30 dias e repassado), saíram %',
      (SELECT string_agg(nome, ', ' ORDER BY nome) FROM public.leads WHERE id = ANY (ls) AND no_painel_desde IS NOT NULL);
  END IF;
  IF EXISTS (SELECT 1 FROM public.leads WHERE id = ANY (ARRAY[ls[1], ls[4], ls[5], ls[6]]) AND corretor_id IS DISTINCT FROM a) THEN
    RAISE EXCEPTION '4: retorno com nota, visita futura, venda pendente e lead próprio ficam com o corretor';
  END IF;
  -- Depois da data do retorno voltam a contar as 72 horas, com aviso novo.
  PERFORM public.painel_avisar_parados('2030-02-01 09:00-03');
  IF (SELECT parado_avisado_em FROM public.leads WHERE id = ls[1]) IS NOT NULL THEN RAISE EXCEPTION '4: aviso antes de 48 horas do retorno'; END IF;
  PERFORM public.painel_avisar_parados('2030-02-02 09:00-03');
  PERFORM public.painel_publicar('2030-02-04 08:00-03');
  IF (SELECT no_painel_desde FROM public.leads WHERE id = ls[1]) IS NULL THEN RAISE EXCEPTION '4: 72 horas depois do retorno o lead vai ao painel'; END IF;
  UPDATE public.leads SET movimentado_em = '2031-01-01', no_painel_desde = NULL WHERE id = ANY (ls);
  DELETE FROM public.painel_publicacoes;

  -- 5. 30 parados e limite de 20: 7, 7 e 6 no dia, os mais antigos primeiro; 10 ficam para o dia seguinte.
  SELECT array_agg(q.id) INTO ls FROM (SELECT gen_random_uuid() AS id FROM generate_series(1, 30)) q;
  INSERT INTO public.leads (id, nome, corretor_id, status, atribuido_em)
  SELECT ls[k], 'Painel L' || k, a, 'em_atendimento', velho FROM generate_series(1, 30) k;
  UPDATE public.leads l1 SET movimentado_em = velho + k * interval '1 minute' FROM generate_series(1, 30) k WHERE l1.id = ls[k];
  IF public.painel_publicar(seg) <> 0 THEN RAISE EXCEPTION '5: sem o aviso de 24 horas antes, ninguém vai ao painel'; END IF;
  IF (SELECT count(*) FROM public.painel_avisar_parados('2030-01-20 03:00-03')) <> 0 THEN RAISE EXCEPTION '5: aviso não sai de madrugada'; END IF;
  PERFORM public.painel_avisar_parados('2030-01-20 07:00-03');
  IF public.painel_publicar('2030-01-20 14:00-03') <> 0 THEN RAISE EXCEPTION '5: domingo não publica'; END IF;
  IF public.painel_publicar(seg - interval '1 minute') <> 0 THEN RAISE EXCEPTION '5: antes das 8h não publica'; END IF;
  IF public.painel_publicar(seg) <> 7 THEN RAISE EXCEPTION '5: lote das 8h devia ter 7'; END IF;
  IF public.painel_publicar(seg + interval '5 minutes') <> 0 THEN RAISE EXCEPTION '5: o lote das 8h sai uma vez só'; END IF;
  IF EXISTS (SELECT 1 FROM generate_series(1, 30) k JOIN public.leads q ON q.id = ls[k] WHERE (q.no_painel_desde IS NOT NULL) <> (k <= 7)) THEN
    RAISE EXCEPTION '5: os parados há mais tempo saem primeiro';
  END IF;
  -- Na fila, o lead ainda é do corretor: movimentou, saiu da fila (o 8º fica, o 9º sobe).
  INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao) VALUES (ls[8], a, 'ligacao', 'Falou com o cliente.');
  UPDATE public.leads SET movimentado_em = '2030-01-21 09:00-03' WHERE id = ls[8];
  IF public.painel_publicar('2030-01-21 11:00-03') <> 7 THEN RAISE EXCEPTION '5: lote das 11h devia ter 7'; END IF;
  IF public.painel_publicar('2030-01-21 14:00-03') <> 6 THEN RAISE EXCEPTION '5: lote das 14h devia ter 6'; END IF;
  IF (SELECT corretor_id FROM public.leads WHERE id = ls[8]) IS DISTINCT FROM a THEN RAISE EXCEPTION '5: quem movimentou na fila fica com o lead'; END IF;
  IF public.painel_publicar('2030-01-22 08:00-03') <> 7 THEN RAISE EXCEPTION '5: o que passou do limite sai no dia seguinte'; END IF;

  -- 6. Limite de 2 por corretor por dia; no dia seguinte pode de novo.
  IF public.painel_pegar(ls[1], b, '2030-01-22 09:00-03') <> 'pego' OR public.painel_pegar(ls[2], b, '2030-01-22 09:01-03') <> 'pego'
     OR public.painel_pegar(ls[3], b, '2030-01-22 09:02-03') <> 'limite' THEN
    RAISE EXCEPTION '6: o terceiro lead do dia devia ser barrado';
  END IF;
  IF public.painel_pegar(ls[3], b, '2030-01-23 08:00-03') <> 'pego' THEN RAISE EXCEPTION '6: o limite recomeça no dia seguinte'; END IF;

  -- 7. Lead do painel atribuído na mão, ou cujo cliente voltou pelo site, sai do painel.
  UPDATE public.leads SET corretor_id = c, atribuido_em = now() WHERE id = ls[4];
  UPDATE public.leads SET telefone = '81900000005' WHERE id = ls[5];
  PERFORM public.registrar_lead_site('Painel L5', NULL, '81900000005', x, NULL);
  SELECT count(*) INTO i FROM public.leads WHERE id IN (ls[4], ls[5]) AND (no_painel_desde IS NOT NULL OR roleta_desde = '-infinity');
  IF i > 0 THEN RAISE EXCEPTION '7: o lead devia sair do painel'; END IF;
  IF public.painel_pegar(ls[5], b, '2030-01-24 09:00-03') <> 'ja_foi' THEN RAISE EXCEPTION '7: lead fora do painel não se pega'; END IF;

  -- 8. Corretor desativado: o lead passa para C, da equipe; 72 horas parado com C leva ao painel.
  UPDATE public.leads SET movimentado_em = '2031-01-01' WHERE corretor_id IS NOT NULL;
  INSERT INTO public.leads (nome, empreendimento_id, corretor_id, status, atribuido_em)
  VALUES ('Painel Desativado', x, a, 'em_atendimento', velho) RETURNING id INTO n;
  UPDATE public.profiles SET ativo = false WHERE id = a;
  UPDATE public.leads SET roleta_desde = '2030-02-11 09:59-03' WHERE id = n;
  INSERT INTO public.roleta_chegadas (dia, corretor_id, chegou_em, ordem, apto) VALUES ('2030-02-11', c, '2030-02-11 08:00-03', 1, true);
  PERFORM public.roleta_distribuir('2030-02-11 10:00-03');
  UPDATE public.leads SET movimentado_em = velho WHERE id = n;
  IF EXISTS (SELECT 1 FROM public.painel_avisar_parados('2030-02-11 10:01-03') p WHERE p.lead_id = n) THEN
    RAISE EXCEPTION '8: esperando aceite não conta';
  END IF;
  IF public.aceitar_lead(n, c, '2030-02-11 10:05-03') <> 'aceito' THEN RAISE EXCEPTION '8: C devia aceitar'; END IF;
  UPDATE public.leads SET movimentado_em = '2030-02-11 10:05-03' WHERE id = n;
  PERFORM public.painel_avisar_parados('2030-02-13 10:05-03');
  IF public.painel_publicar('2030-02-14 08:00-03') <> 0 THEN RAISE EXCEPTION '8: ainda não deu 72 horas com C'; END IF;
  IF public.painel_publicar('2030-02-14 11:00-03') <> 1 THEN RAISE EXCEPTION '8: 72 horas parado com C devia levar ao painel'; END IF;
  SELECT * INTO r FROM public.leads WHERE id = n;
  IF r.no_painel_desde IS NULL OR r.roleta_equipe_id IS NOT NULL THEN RAISE EXCEPTION '8: no painel o lead é de todos, não só da equipe'; END IF;
END $$;

SELECT 'OK: lead parado, painel em lotes e Peguei' AS resultado;

ROLLBACK;
