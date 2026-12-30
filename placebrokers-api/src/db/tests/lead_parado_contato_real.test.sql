-- Teste da migração 20261228_lead_parado_contato_real.sql (rodar depois dela).
-- Cria perfis e leads falsos (usa 1 empreendimento que já existe) e termina com ROLLBACK: nada fica gravado.
--   psql "$DATABASE_URL_TESTE" -v ON_ERROR_STOP=1 -f src/db/tests/lead_parado_contato_real.test.sql
-- Se todas as conferências passarem, mostra "OK: só conversa recomeça o prazo".
-- Substitui o item 1 de lead_parado_painel.test.sql, que confere a regra antiga (qualquer toque recomeçava).
BEGIN;

UPDATE public.leads SET movimentado_em = '2031-01-01', no_painel_desde = NULL;

DO $$
DECLARE
  g uuid := gen_random_uuid();
  a uuid := gen_random_uuid();
  b uuid := gen_random_uuid();
  x uuid; l uuid; cli uuid; vis uuid; ven uuid; ati uuid;
  parado timestamptz := now() - interval '71 hours';
  r public.leads%ROWTYPE;
  d timestamptz;
  i integer;
  seg timestamptz := '2030-01-21 10:00-03';
BEGIN
  INSERT INTO auth.users (id, email, aud, role)
  SELECT u, 'contato-' || k || '@exemplo.invalid', 'authenticated', 'authenticated' FROM unnest(ARRAY[g, a, b], ARRAY['g', 'a', 'b']) AS t(u, k);
  INSERT INTO public.profiles (id, nome, email, ativo, cargo, status) VALUES
    (g, 'Contato Gerente', 'contato-g@exemplo.invalid', true, 'gerente', 'aprovado'),
    (a, 'Contato A', 'contato-a@exemplo.invalid', true, 'corretor', 'aprovado'),
    (b, 'Contato B', 'contato-b@exemplo.invalid', true, 'corretor', 'aprovado')
  ON CONFLICT (id) DO UPDATE
    SET nome = EXCLUDED.nome, email = EXCLUDED.email, ativo = EXCLUDED.ativo, cargo = EXCLUDED.cargo, status = EXCLUDED.status;
  SELECT e.id INTO x FROM public.empreendimentos e ORDER BY e.criado_em, e.id LIMIT 1;

  INSERT INTO public.leads (nome, email, telefone, empreendimento_id, corretor_id, status, atribuido_em, criado_em)
  VALUES ('Contato Um', 'contato-um@exemplo.invalid', '81900000091', x, a, 'em_atendimento', parado, parado) RETURNING id INTO l;

  -- 1. O que dava para fazer sem falar com o cliente não mexe mais no prazo.
  FOR i IN 1..11 LOOP
    UPDATE public.leads SET movimentado_em = parado WHERE id = l;
    CASE i
      WHEN 1 THEN INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao) VALUES (l, a, 'whatsapp', 'Abriu a conversa no WhatsApp pelo app.') RETURNING id INTO ati;
      WHEN 2 THEN INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao) VALUES (l, a, 'observacao', 'a');
      WHEN 3 THEN UPDATE public.lead_atividades SET descricao = 'b' WHERE id = ati;
      WHEN 4 THEN UPDATE public.leads SET status = 'novo' WHERE id = l; UPDATE public.leads SET status = 'em_atendimento' WHERE id = l;
      WHEN 5 THEN UPDATE public.leads SET mensagem = 'x', nome = 'Contato Um Só' WHERE id = l;
      WHEN 6 THEN INSERT INTO public.clientes (nome, corretor_id, lead_id) VALUES ('Contato Um', a, l) RETURNING id INTO cli;
      WHEN 7 THEN UPDATE public.clientes SET observacoes = 'x' WHERE id = cli;
      WHEN 8 THEN INSERT INTO public.agendamentos (cliente_id, corretor_id, data_hora) VALUES (cli, a, now() + interval '40 days') RETURNING id INTO vis;
      WHEN 9 THEN UPDATE public.agendamentos SET data_hora = now() + interval '45 days', observacoes = 'x' WHERE id = vis;
      WHEN 10 THEN INSERT INTO public.vendas (corretor_id, cliente_id, valor) VALUES (a, cli, 1) RETURNING id INTO ven; UPDATE public.vendas SET valor = 2 WHERE id = ven;
      WHEN 11 THEN PERFORM public.registrar_lead_site('Contato Um', 'contato-um@exemplo.invalid', '81900000091', x, 'Voltei', NULL);
    END CASE;
    SELECT * INTO r FROM public.leads WHERE id = l;
    IF r.movimentado_em <> parado THEN RAISE EXCEPTION '1: o atalho % recomeçou o prazo', i; END IF;
  END LOOP;

  -- 2. Venda recusada pelo gerente recomeça (o lead ficou fora da contagem enquanto ela esperava).
  UPDATE public.vendas SET status = 'recusada' WHERE id = ven;
  IF (SELECT movimentado_em FROM public.leads WHERE id = l) <> now() THEN RAISE EXCEPTION '2: a decisão da venda não recomeçou'; END IF;

  -- 3. Visita a 45 dias e remarcada não passa de 30 dias da última conversa.
  UPDATE public.leads SET movimentado_em = parado WHERE id = l;
  SELECT c.desde INTO d FROM public.leads_em_contagem() c WHERE c.lead_id = l;
  IF d <> parado + interval '30 days' THEN RAISE EXCEPTION '3: teto da visita: %', d; END IF;
  UPDATE public.agendamentos SET status = 'cancelado' WHERE id = vis;
  SELECT c.desde INTO d FROM public.leads_em_contagem() c WHERE c.lead_id = l;
  IF d <> parado THEN RAISE EXCEPTION '3: visita cancelada ainda segura o lead: %', d; END IF;

  -- 4. Tentativa sem resposta é contada, mas não dá nem um minuto a mais.
  FOR i IN 1..2 LOOP
    INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao, resultado) VALUES (l, a, 'ligacao', 'Não atendeu.', 'nao_atendeu');
  END LOOP;
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.tentativas <> 2 OR r.movimentado_em <> parado THEN RAISE EXCEPTION '4: a tentativa mexeu no prazo'; END IF;

  -- 5. Conversa recomeça as 72 horas, e zera as tentativas.
  INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao, resultado, proximo_contato_em)
  VALUES (l, a, 'ligacao', 'Pediu simulação.', 'conversou', now() + interval '60 days');
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.movimentado_em <> now() OR r.tentativas <> 0 THEN RAISE EXCEPTION '5: a conversa não recomeçou o prazo'; END IF;
  SELECT c.desde INTO d FROM public.leads_em_contagem() c WHERE c.lead_id = l;
  IF d <> now() + interval '30 days' THEN RAISE EXCEPTION '5: teto do retorno: %', d; END IF;
  DELETE FROM public.lead_atividades WHERE lead_id = l AND proximo_contato_em IS NOT NULL;

  -- 6. Visita realizada vale pela hora dela, mesmo marcada dias depois.
  UPDATE public.leads SET movimentado_em = now() - interval '10 days' WHERE id = l;
  INSERT INTO public.agendamentos (cliente_id, corretor_id, data_hora) VALUES (cli, a, now() - interval '5 days') RETURNING id INTO vis;
  UPDATE public.agendamentos SET status = 'realizado' WHERE id = vis;
  IF (SELECT movimentado_em FROM public.leads WHERE id = l) <> now() - interval '5 days' THEN RAISE EXCEPTION '6: visita realizada'; END IF;

  -- 7. O corretor encerra o próprio lead (o de outro, não). Número errado: o telefone fica para o gerente conferir.
  BEGIN
    PERFORM public.marcar_saida_do_lead(l, b, 'desistiu');
    RAISE EXCEPTION '7: B encerrou o lead de A';
  EXCEPTION WHEN raise_exception THEN
    IF SQLERRM <> 'PB_LEAD_NAO_E_SEU' THEN RAISE; END IF;
  END;
  UPDATE public.leads SET parado_avisado_em = now() - interval '3 days' WHERE id = l;
  PERFORM public.marcar_saida_do_lead(l, a, 'numero_errado');
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.status <> 'perdido' OR r.saida_motivo <> 'numero_errado' OR r.saida_por <> a OR r.telefone IS NULL THEN RAISE EXCEPTION '7: encerrado pelo corretor'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.lead_atividades WHERE lead_id = l AND descricao LIKE 'Encerrado pelo corretor: número errado (%') THEN RAISE EXCEPTION '7: faltou no histórico'; END IF;
  -- O gerente reabre com o mesmo corretor: motivo some, prazo recomeça e o aviso antigo não vale.
  UPDATE public.leads SET corretor_id = a, atribuido_em = now() + interval '1 second' WHERE id = l;
  UPDATE public.leads SET status = 'novo' WHERE id = l;
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.saida_motivo IS NOT NULL OR r.movimentado_em <> now() OR r.parado_avisado_em IS NOT NULL THEN RAISE EXCEPTION '7: reaberto pelo gerente'; END IF;
  -- Marcado pelo gerente, o número errado sai do cadastro, como antes.
  PERFORM public.marcar_saida_do_lead(l, g, 'numero_errado');
  IF (SELECT telefone FROM public.leads WHERE id = l) IS NOT NULL THEN RAISE EXCEPTION '7: o telefone devia sair'; END IF;

  -- 8. Lead do painel cujo cliente volta pelo site vai para a roleta, mas não para quem o perdeu.
  UPDATE public.leads SET corretor_id = NULL, status = 'novo', aguardando_gerente_id = g WHERE corretor_id IS NULL;
  INSERT INTO public.corretor_focos (corretor_id, empreendimento_id) VALUES (a, x), (b, x);
  INSERT INTO public.roleta_chegadas (dia, corretor_id, ordem, chegou_em, apto) VALUES ('2030-01-21', a, 1, seg - interval '2 hours', true), ('2030-01-21', b, 2, seg - interval '1 hour', true);
  INSERT INTO public.roleta_dias (dia, iniciada_em) VALUES ('2030-01-21', seg - interval '1 hour');
  UPDATE public.leads SET status = 'novo', corretor_id = NULL, aguardando_gerente_id = NULL, roleta_desde = seg - interval '1 minute' WHERE id = l;
  INSERT INTO public.painel_publicacoes (lead_id, corretor_anterior_id, dia, lote, parado_desde, publicado_em) VALUES (l, a, '2030-01-18', 1, seg - interval '6 days', seg - interval '3 days');
  PERFORM public.roleta_distribuir(seg);
  IF (SELECT corretor_id FROM public.leads WHERE id = l) IS DISTINCT FROM b THEN RAISE EXCEPTION '8: a roleta devolveu o lead para quem perdeu'; END IF;
END;
$$;

SELECT 'OK: só conversa recomeça o prazo' AS resultado;
ROLLBACK;
