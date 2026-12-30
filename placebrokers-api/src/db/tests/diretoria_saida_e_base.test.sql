-- Teste da migração 20261224_diretoria_saida_e_base.sql (rodar depois dela).
-- Cria perfis, equipes, diretorias e leads falsos (usa 2 empreendimentos que já existem) e termina com ROLLBACK:
-- nada fica gravado.
--   psql "$DATABASE_URL_TESTE" -v ON_ERROR_STOP=1 -f src/db/tests/diretoria_saida_e_base.test.sql
-- Se todas as conferências passarem, mostra "OK: diretoria, saída do lead e base".
-- A roleta roda num dia sem dados reais (terça 29/01/2030, horário de Recife).
BEGIN;

DO $$
DECLARE
  g uuid := gen_random_uuid(); a uuid := gen_random_uuid(); b uuid := gen_random_uuid();  -- a: diretoria 1; b: diretoria 2
  d1 uuid; d2 uuid; e1 uuid; e2 uuid; x uuid; y uuid; l uuid; l2 uuid; c uuid; r record; j jsonb; antes timestamptz; erro text;
BEGIN
  INSERT INTO auth.users (id, email, aud, role)
  SELECT u, 'saida-' || t || '@exemplo.invalid', 'authenticated', 'authenticated' FROM unnest(ARRAY[g, a, b], ARRAY['g', 'a', 'b']) AS q(u, t);
  INSERT INTO public.profiles (id, nome, email, ativo, cargo, status) VALUES
    (g, 'Saída Gerente', 'saida-g@exemplo.invalid', true, 'gerente', 'aprovado'),
    (a, 'Saída A', 'saida-a@exemplo.invalid', true, 'corretor', 'aprovado'),
    (b, 'Saída B', 'saida-b@exemplo.invalid', true, 'corretor', 'aprovado')
  ON CONFLICT (id) DO UPDATE SET nome = EXCLUDED.nome, email = EXCLUDED.email, ativo = EXCLUDED.ativo, cargo = EXCLUDED.cargo, status = EXCLUDED.status;
  INSERT INTO public.diretorias (nome) VALUES ('Teste Diretoria 1 ' || a) RETURNING id INTO d1;
  INSERT INTO public.diretorias (nome) VALUES ('Teste Diretoria 2 ' || b) RETURNING id INTO d2;
  INSERT INTO public.equipes (nome, diretoria_id) VALUES ('Teste Saída 1 ' || a, d1) RETURNING id INTO e1;
  INSERT INTO public.equipes (nome, diretoria_id) VALUES ('Teste Saída 2 ' || b, d2) RETURNING id INTO e2;
  UPDATE public.profiles SET equipe_id = e1 WHERE id = a;
  UPDATE public.profiles SET equipe_id = e2 WHERE id = b;
  SELECT e.id INTO x FROM public.empreendimentos e ORDER BY e.criado_em, e.id LIMIT 1;
  SELECT e.id INTO y FROM public.empreendimentos e WHERE e.id <> x ORDER BY e.criado_em, e.id LIMIT 1;
  IF y IS NULL THEN RAISE EXCEPTION 'O teste precisa de pelo menos 2 empreendimentos cadastrados.'; END IF;
  UPDATE public.empreendimentos SET diretoria_id = d2 WHERE id = x;
  UPDATE public.empreendimentos SET diretoria_id = NULL WHERE id = y;
  INSERT INTO public.corretor_focos (corretor_id, empreendimento_id) VALUES (a, x), (b, x), (a, y);
  INSERT INTO public.roleta_chegadas (dia, corretor_id, chegou_em, ordem, apto, reserva) VALUES
    ('2030-01-29', a, '2030-01-29 08:30-03', 1, true, false), ('2030-01-29', b, '2030-01-29 09:30-03', 2, true, true);

  -- 1. X é da diretoria 2: o lead vai para B, que está na reserva, e A (diretoria 1, mesmo foco) não recebe nem segura.
  --    Y não tem diretoria: segue como antes. Lead preso à equipe 1 continua na equipe 1.
  INSERT INTO public.leads (nome, empreendimento_id, status, criado_em) VALUES ('Saída 1', x, 'novo', '2030-01-29 09:35-03') RETURNING id INTO l;
  INSERT INTO public.leads (nome, empreendimento_id, status, criado_em) VALUES ('Saída 2', y, 'novo', '2030-01-29 09:36-03') RETURNING id INTO l2;
  INSERT INTO public.leads (nome, empreendimento_id, status, criado_em, roleta_equipe_id) VALUES ('Saída 3', x, 'novo', '2030-01-29 09:37-03', e1) RETURNING id INTO c;
  PERFORM public.roleta_distribuir('2030-01-29 09:40-03');
  IF (SELECT corretor_id FROM public.leads WHERE id = l) IS DISTINCT FROM b THEN RAISE EXCEPTION '1: lead da diretoria 2 devia ir para B'; END IF;
  IF (SELECT corretor_id FROM public.leads WHERE id = l2) IS DISTINCT FROM a THEN RAISE EXCEPTION '1: sem diretoria, vai pelo foco'; END IF;
  IF (SELECT corretor_id FROM public.leads WHERE id = c) IS DISTINCT FROM a THEN RAISE EXCEPTION '1: lead preso à equipe fica na equipe'; END IF;

  -- 2. Saída: vira perdido, guarda motivo, quem e quando; reabrir apaga a saída.
  INSERT INTO public.leads (nome, telefone, email, empreendimento_id, corretor_id, status, criado_em)
  VALUES ('Saída 4', '00800000004', 'saida4@exemplo.invalid', y, a, 'em_atendimento', '2020-03-10 12:00-03') RETURNING id INTO l;
  PERFORM public.marcar_saida_do_lead(l, g, 'sem_renda');
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.status <> 'perdido' OR r.saida_motivo <> 'sem_renda' OR r.saida_por <> g OR r.saida_em IS NULL OR r.telefone IS NULL THEN RAISE EXCEPTION '2: saída não gravada'; END IF;
  UPDATE public.leads SET status = 'novo' WHERE id = l;
  IF (SELECT saida_motivo FROM public.leads WHERE id = l) IS NOT NULL THEN RAISE EXCEPTION '2: reabrir devia apagar a saída'; END IF;
  -- Número errado: o telefone sai, e quem volta pelo mesmo e-mail traz o número novo.
  PERFORM public.marcar_saida_do_lead(l, g, 'numero_errado');
  IF (SELECT telefone FROM public.leads WHERE id = l) IS NOT NULL THEN RAISE EXCEPTION '2: o número errado devia sair'; END IF;
  PERFORM public.registrar_lead_site('Saída 4', 'saida4@exemplo.invalid', '00800000044', y, NULL);
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.telefone IS DISTINCT FROM '00800000044' OR r.status <> 'novo' OR r.saida_motivo IS NOT NULL THEN RAISE EXCEPTION '2: devia reabrir com o número novo'; END IF;
  -- Convertido não sai.
  UPDATE public.leads SET status = 'convertido' WHERE id = l;
  BEGIN
    PERFORM public.marcar_saida_do_lead(l, g, 'desistiu');
    RAISE EXCEPTION '2: convertido não tem saída';
  EXCEPTION WHEN raise_exception THEN
    GET STACKED DIAGNOSTICS erro = MESSAGE_TEXT;
    IF erro <> 'PB_LEAD_CONVERTIDO' THEN RAISE; END IF;
  END;

  -- 3. Base de março de 2020: entram o aberto e o "sem renda"; ficam de fora já comprou, número errado, convertido,
  --    outro período, sem telefone e o corretor de fora.
  INSERT INTO public.leads (nome, telefone, empreendimento_id, corretor_id, status, criado_em, movimentado_em)
  VALUES ('Base Aberto', '00800000010', y, a, 'em_atendimento', '2020-03-31 23:30-03', '2020-04-02 10:00-03') RETURNING id INTO l2;
  INSERT INTO public.leads (nome, telefone, empreendimento_id, corretor_id, status, criado_em, saida_motivo) VALUES
    ('Base Sem renda', '00800000011', y, a, 'perdido', '2020-03-05 10:00-03', 'sem_renda'),
    ('Base Comprou', '00800000012', y, a, 'perdido', '2020-03-05 10:00-03', 'ja_comprou'),
    ('Base Errado', '00800000013', y, a, 'perdido', '2020-03-05 10:00-03', 'numero_errado'),
    ('Base Abril', '00800000014', y, a, 'novo', '2020-04-01 00:10-03', NULL),
    ('Base Sem telefone', NULL, y, a, 'novo', '2020-03-05 10:00-03', NULL),
    ('Base De fora', '00800000015', y, b, 'novo', '2020-03-05 10:00-03', NULL);
  SELECT movimentado_em INTO antes FROM public.leads WHERE id = l2;
  j := public.gerar_base(g, ARRAY[a], 'Campanha teste', y, NULL, '2020-03-01', '2020-03-31');
  IF (SELECT string_agg(i ->> 'nome', ', ' ORDER BY i ->> 'nome') FROM jsonb_array_elements(j -> 'leads') i) IS DISTINCT FROM 'Base Aberto, Base Sem renda' THEN
    RAISE EXCEPTION '3: a base trouxe %', j -> 'leads';
  END IF;
  IF (SELECT total FROM public.bases WHERE id = (j ->> 'id')::uuid AND gerada_por = g) IS DISTINCT FROM 2 THEN RAISE EXCEPTION '3: faltou o registro de quem gerou'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.lead_atividades WHERE lead_id = l2 AND descricao = 'Entrou na base da campanha "Campanha teste".') THEN RAISE EXCEPTION '3: faltou o histórico'; END IF;
  SELECT * INTO r FROM public.leads WHERE id = l2;
  IF r.movimentado_em IS DISTINCT FROM antes OR r.corretor_id <> a THEN RAISE EXCEPTION '3: entrar na base não pode movimentar o lead nem trocar o corretor'; END IF;

  -- 4. Sem lead no filtro: devolve vazio e não registra.
  j := public.gerar_base(g, ARRAY[a], 'Vazia', y, NULL, '2019-01-01', '2019-01-31');
  IF j ->> 'id' IS NOT NULL OR EXISTS (SELECT 1 FROM public.bases WHERE campanha = 'Vazia') THEN RAISE EXCEPTION '4: base vazia não registra'; END IF;
END $$;

SELECT 'OK: diretoria, saída do lead e base' AS resultado;

ROLLBACK;
