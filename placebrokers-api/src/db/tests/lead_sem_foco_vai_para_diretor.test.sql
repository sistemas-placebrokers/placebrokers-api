-- Teste da migração 20261225_lead_sem_foco_vai_para_diretor.sql (rodar depois dela).
-- Cria perfis, diretorias, equipe e leads falsos (usa 2 empreendimentos que já existem) e termina com ROLLBACK:
-- nada fica gravado.
--   psql "$DATABASE_URL_TESTE" -v ON_ERROR_STOP=1 -f src/db/tests/lead_sem_foco_vai_para_diretor.test.sql
-- Se todas as conferências passarem, mostra "OK: sem foco na diretoria, o lead fica com o diretor".
-- A roleta roda em dias sem dados reais (29 a 31/01/2030, horário de Recife).
BEGIN;

DO $$
DECLARE
  dir uuid := gen_random_uuid(); a uuid := gen_random_uuid(); z uuid := gen_random_uuid();
  d1 uuid; d2 uuid; e1 uuid; x uuid; y uuid; l1 uuid; l2 uuid; l3 uuid; l4 uuid; l5 uuid; r record;
BEGIN
  INSERT INTO auth.users (id, email, aud, role)
  SELECT u, 'semfoco-' || t || '@exemplo.invalid', 'authenticated', 'authenticated' FROM unnest(ARRAY[dir, a, z], ARRAY['dir', 'a', 'z']) AS q(u, t);
  INSERT INTO public.profiles (id, nome, email, ativo, cargo, status) VALUES
    (dir, 'Sem foco Diretor', 'semfoco-dir@exemplo.invalid', true, 'diretor', 'aprovado'),
    (a, 'Sem foco A', 'semfoco-a@exemplo.invalid', true, 'corretor', 'aprovado'),
    (z, 'Sem foco Z', 'semfoco-z@exemplo.invalid', true, 'corretor', 'aprovado')
  ON CONFLICT (id) DO UPDATE SET nome = EXCLUDED.nome, email = EXCLUDED.email, ativo = EXCLUDED.ativo, cargo = EXCLUDED.cargo, status = EXCLUDED.status;
  INSERT INTO public.diretorias (nome) VALUES ('Teste Sem foco 1 ' || a) RETURNING id INTO d1;
  INSERT INTO public.diretorias (nome) VALUES ('Teste Sem foco 2 ' || a) RETURNING id INTO d2;  -- sem diretor
  INSERT INTO public.equipes (nome, diretoria_id) VALUES ('Teste Sem foco ' || a, d1) RETURNING id INTO e1;
  UPDATE public.profiles SET diretoria_id = d1 WHERE id = dir;
  UPDATE public.profiles SET equipe_id = e1 WHERE id = a;
  SELECT e.id INTO x FROM public.empreendimentos e ORDER BY e.criado_em, e.id LIMIT 1;
  SELECT e.id INTO y FROM public.empreendimentos e WHERE e.id <> x ORDER BY e.criado_em, e.id LIMIT 1;
  IF y IS NULL THEN RAISE EXCEPTION 'O teste precisa de pelo menos 2 empreendimentos cadastrados.'; END IF;
  UPDATE public.empreendimentos SET diretoria_id = d1 WHERE id = x;
  UPDATE public.empreendimentos SET diretoria_id = NULL WHERE id = y;
  -- Z tem foco em X, mas é de fora da diretoria.
  INSERT INTO public.corretor_focos (corretor_id, empreendimento_id) VALUES (z, x);
  INSERT INTO public.roleta_chegadas (dia, corretor_id, chegou_em, ordem, apto, reserva) VALUES
    ('2030-01-29', a, '2030-01-29 08:30-03', 1, true, false), ('2030-01-29', z, '2030-01-29 08:31-03', 2, true, false);

  -- 1. Terça: A chegou, mas sem foco em X. Até as 10h05 o lead espera (a reserva ainda pode chegar); depois, vai ao diretor.
  INSERT INTO public.leads (nome, empreendimento_id, status, criado_em) VALUES ('Sem foco 1', x, 'novo', '2030-01-29 09:10-03') RETURNING id INTO l1;
  INSERT INTO public.leads (nome, empreendimento_id, status, criado_em) VALUES ('Sem foco 2', y, 'novo', '2030-01-29 09:11-03') RETURNING id INTO l2;
  PERFORM public.roleta_distribuir('2030-01-29 09:59-03');
  SELECT * INTO r FROM public.leads WHERE id = l1;
  IF r.corretor_id IS NOT NULL OR r.aguardando_gerente_id IS NOT NULL THEN RAISE EXCEPTION '1: antes das 10h05 o lead devia esperar'; END IF;
  PERFORM public.roleta_distribuir('2030-01-29 10:05-03');
  SELECT * INTO r FROM public.leads WHERE id = l1;
  IF r.corretor_id IS NOT NULL OR r.aguardando_gerente_id IS DISTINCT FROM dir THEN RAISE EXCEPTION '1: depois das 10h05 o lead devia ficar com o diretor'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.lead_atividades WHERE lead_id = l1 AND descricao LIKE 'Ficou com Sem foco Diretor para distribuir:%') THEN RAISE EXCEPTION '1: faltou o histórico'; END IF;
  -- Sem diretoria marcada, nada muda: continua esperando na roleta.
  IF (SELECT aguardando_gerente_id FROM public.leads WHERE id = l2) IS NOT NULL THEN RAISE EXCEPTION '1: sem diretoria não vai ao diretor'; END IF;

  -- 2. Com foco, vai direto ao corretor da diretoria, não ao diretor. O que já está com o diretor não volta à roleta.
  INSERT INTO public.corretor_focos (corretor_id, empreendimento_id) VALUES (a, x);
  INSERT INTO public.leads (nome, empreendimento_id, status, criado_em) VALUES ('Sem foco 3', x, 'novo', '2030-01-29 11:00-03') RETURNING id INTO l3;
  PERFORM public.roleta_distribuir('2030-01-29 11:01-03');
  IF (SELECT corretor_id FROM public.leads WHERE id = l3) IS DISTINCT FROM a THEN RAISE EXCEPTION '2: devia ir para A'; END IF;
  IF (SELECT corretor_id FROM public.leads WHERE id = l1) IS NOT NULL THEN RAISE EXCEPTION '2: o lead do diretor não pode voltar à roleta'; END IF;

  -- 3. Quarta, ninguém chegou: a roleta não começa, e depois das 10h05 o lead vai ao diretor.
  INSERT INTO public.leads (nome, empreendimento_id, status, criado_em) VALUES ('Sem foco 4', x, 'novo', '2030-01-30 08:00-03') RETURNING id INTO l4;
  PERFORM public.roleta_distribuir('2030-01-30 09:30-03');
  IF (SELECT aguardando_gerente_id FROM public.leads WHERE id = l4) IS NOT NULL THEN RAISE EXCEPTION '3: antes das 10h05 devia esperar'; END IF;
  PERFORM public.roleta_distribuir('2030-01-30 10:05-03');
  IF (SELECT aguardando_gerente_id FROM public.leads WHERE id = l4) IS DISTINCT FROM dir THEN RAISE EXCEPTION '3: sem ninguém no dia, devia ficar com o diretor'; END IF;
  IF EXISTS (SELECT 1 FROM public.roleta_dias WHERE dia = '2030-01-30') THEN RAISE EXCEPTION '3: a roleta não devia começar'; END IF;

  -- 4. Diretoria sem diretor (ou com ele desativado): o lead continua esperando.
  UPDATE public.empreendimentos SET diretoria_id = d2 WHERE id = x;
  INSERT INTO public.leads (nome, empreendimento_id, status, criado_em) VALUES ('Sem foco 5', x, 'novo', '2030-01-31 08:00-03') RETURNING id INTO l5;
  PERFORM public.roleta_distribuir('2030-01-31 10:05-03');
  UPDATE public.empreendimentos SET diretoria_id = d1 WHERE id = x;
  UPDATE public.profiles SET ativo = false WHERE id = dir;
  PERFORM public.roleta_distribuir('2030-01-31 10:06-03');
  SELECT * INTO r FROM public.leads WHERE id = l5;
  IF r.corretor_id IS NOT NULL OR r.aguardando_gerente_id IS NOT NULL THEN RAISE EXCEPTION '4: sem diretor ativo, devia continuar esperando'; END IF;
END $$;

SELECT 'OK: sem foco na diretoria, o lead fica com o diretor' AS resultado;

ROLLBACK;
