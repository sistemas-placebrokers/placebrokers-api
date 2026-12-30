-- Teste da migração 20261229_lead_precisa_avancar.sql (rodar depois dela).
-- Cria perfis e leads falsos (usa 1 empreendimento que já existe) e termina com ROLLBACK: nada fica gravado.
--   psql "$DATABASE_URL_TESTE" -v ON_ERROR_STOP=1 -f src/db/tests/lead_precisa_avancar.test.sql
-- Se todas as conferências passarem, mostra "OK: conversa repetida não segura o lead".
BEGIN;

DO $$
DECLARE
  g uuid := gen_random_uuid();
  a uuid := gen_random_uuid();
  b uuid := gen_random_uuid();
  x uuid; l uuid; cli uuid; vis uuid; ven uuid;
  parado timestamptz := now() - interval '71 hours';
  r public.leads%ROWTYPE;
  d timestamptz;
BEGIN
  INSERT INTO auth.users (id, email, aud, role)
  SELECT u, 'avanca-' || k || '@exemplo.invalid', 'authenticated', 'authenticated' FROM unnest(ARRAY[g, a, b], ARRAY['g', 'a', 'b']) AS t(u, k);
  INSERT INTO public.profiles (id, nome, email, ativo, cargo, status) VALUES
    (g, 'Avança Gerente', 'avanca-g@exemplo.invalid', true, 'gerente', 'aprovado'),
    (a, 'Avança A', 'avanca-a@exemplo.invalid', true, 'corretor', 'aprovado'),
    (b, 'Avança B', 'avanca-b@exemplo.invalid', true, 'corretor', 'aprovado')
  ON CONFLICT (id) DO UPDATE
    SET nome = EXCLUDED.nome, email = EXCLUDED.email, ativo = EXCLUDED.ativo, cargo = EXCLUDED.cargo, status = EXCLUDED.status;
  SELECT e.id INTO x FROM public.empreendimentos e ORDER BY e.criado_em, e.id LIMIT 1;
  INSERT INTO public.leads (nome, email, telefone, empreendimento_id, corretor_id, status, atribuido_em, criado_em)
  VALUES ('Avança Um', 'avanca-um@exemplo.invalid', '81900000092', x, a, 'em_atendimento', now() - interval '20 days', now() - interval '20 days') RETURNING id INTO l;

  -- 1. Duas conversas renovam; a terceira fica só no histórico. (Cada volta finge que passaram 71 horas.)
  FOR i IN 1..3 LOOP
    UPDATE public.leads SET movimentado_em = parado, conversa_contada_em = CASE WHEN i > 1 THEN parado END WHERE id = l;
    INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao, resultado) VALUES (l, a, 'whatsapp', 'Vai pensar.', 'conversou');
    SELECT * INTO r FROM public.leads WHERE id = l;
    IF i <= 2 AND (r.movimentado_em <> now() OR r.etapa_conversas <> i) THEN RAISE EXCEPTION '1: a conversa % devia renovar', i; END IF;
    IF i = 3 AND (r.movimentado_em <> parado OR r.etapa_conversas <> 2) THEN RAISE EXCEPTION '1: a terceira conversa renovou'; END IF;
  END LOOP;

  -- 2. Combinar retorno na conversa que não vale também não segura o lead.
  INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao, resultado, proximo_contato_em)
  VALUES (l, a, 'ligacao', 'Combinou retorno com o cliente.', 'conversou', now() + interval '10 days');
  SELECT c.desde INTO d FROM public.leads_em_contagem() c WHERE c.lead_id = l;
  IF d <> parado THEN RAISE EXCEPTION '2: o retorno segurou o lead: %', d; END IF;
  DELETE FROM public.lead_atividades WHERE lead_id = l AND proximo_contato_em IS NOT NULL;

  -- 3. Etapa nova renova e dá mais uma conversa; a mesma etapa de novo, não.
  INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao, resultado, etapa) VALUES (l, a, 'ligacao', 'Pediu simulação.', 'conversou', 'interesse');
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.movimentado_em <> now() OR r.etapa_conversas <> 1 OR r.etapas <> ARRAY['interesse'] THEN RAISE EXCEPTION '3: a etapa nova devia renovar'; END IF;
  FOR i IN 2..3 LOOP
    UPDATE public.leads SET movimentado_em = parado, conversa_contada_em = parado WHERE id = l;
    INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao, resultado, etapa) VALUES (l, a, 'ligacao', 'Quer visitar.', 'conversou', 'interesse');
    SELECT * INTO r FROM public.leads WHERE id = l;
    IF (r.movimentado_em = now()) <> (i = 2) THEN RAISE EXCEPTION '3: conversa % na mesma etapa', i; END IF;
  END LOOP;

  -- 4. Conversas no mesmo dia são uma só: renovam e não gastam a segunda.
  INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao, resultado, etapa) VALUES (l, a, 'ligacao', 'Vai mandar documentos.', 'conversou', 'documentos');
  UPDATE public.leads SET movimentado_em = now() - interval '5 hours', conversa_contada_em = now() - interval '5 hours' WHERE id = l;
  INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao, resultado) VALUES (l, a, 'whatsapp', 'Mandou uma dúvida.', 'conversou');
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.movimentado_em <> now() OR r.etapa_conversas <> 1 THEN RAISE EXCEPTION '4: conversa no mesmo dia'; END IF;

  -- 5. Visita marcada abre etapa (uma vez só) e segura até a data; remarcar ou marcar outra não abre de novo.
  UPDATE public.leads SET movimentado_em = parado, conversa_contada_em = parado, etapa_conversas = 2 WHERE id = l;
  INSERT INTO public.clientes (nome, corretor_id, lead_id) VALUES ('Avança Um', a, l) RETURNING id INTO cli;
  INSERT INTO public.agendamentos (cliente_id, corretor_id, data_hora) VALUES (cli, a, now() + interval '2 days') RETURNING id INTO vis;
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.movimentado_em <> parado OR r.etapa_conversas <> 0 OR NOT 'visita_marcada' = ANY (r.etapas) THEN RAISE EXCEPTION '5: visita marcada'; END IF;
  SELECT c.desde INTO d FROM public.leads_em_contagem() c WHERE c.lead_id = l;
  IF d <> now() + interval '2 days' THEN RAISE EXCEPTION '5: a visita devia segurar até a data: %', d; END IF;
  UPDATE public.leads SET etapa_conversas = 2 WHERE id = l;
  UPDATE public.agendamentos SET status = 'cancelado' WHERE id = vis;
  INSERT INTO public.agendamentos (cliente_id, corretor_id, data_hora) VALUES (cli, a, now() - interval '1 hour') RETURNING id INTO vis;
  IF (SELECT etapa_conversas FROM public.leads WHERE id = l) <> 2 THEN RAISE EXCEPTION '5: a segunda visita marcada abriu a etapa de novo'; END IF;

  -- 6. Visita realizada renova mesmo com o limite gasto. Venda recusada pelo gerente também.
  UPDATE public.agendamentos SET status = 'realizado' WHERE id = vis;
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.movimentado_em <> now() - interval '1 hour' OR r.etapa_conversas <> 1 THEN RAISE EXCEPTION '6: visita realizada'; END IF;
  UPDATE public.leads SET movimentado_em = parado, etapa_conversas = 2, conversa_contada_em = parado WHERE id = l;
  INSERT INTO public.vendas (corretor_id, cliente_id, valor) VALUES (a, cli, 1) RETURNING id INTO ven;
  UPDATE public.vendas SET status = 'recusada' WHERE id = ven;
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.movimentado_em <> now() OR r.etapa_conversas <> 0 THEN RAISE EXCEPTION '6: venda decidida'; END IF;

  -- 7. Tentativa sem resposta não gasta conversa.
  INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao, resultado) VALUES (l, a, 'ligacao', 'Não atendeu.', 'nao_atendeu');
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.etapa_conversas <> 0 OR r.tentativas <> 1 THEN RAISE EXCEPTION '7: tentativa'; END IF;

  -- 8. Quem recebe o lead começa do zero.
  UPDATE public.leads SET etapa_conversas = 2 WHERE id = l;
  UPDATE public.leads SET corretor_id = b, atribuido_em = now() WHERE id = l;
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.etapas <> '{}' OR r.etapa_conversas <> 0 OR r.conversa_contada_em IS NOT NULL THEN RAISE EXCEPTION '8: corretor novo'; END IF;
END;
$$;

SELECT 'OK: conversa repetida não segura o lead' AS resultado;
ROLLBACK;
