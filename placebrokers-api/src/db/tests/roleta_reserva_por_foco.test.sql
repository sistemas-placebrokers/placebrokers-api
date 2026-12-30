-- Teste da migração 20261222_roleta_reserva_por_foco.sql (rodar depois dela).
-- Cria perfis, equipes e leads falsos (usa 2 empreendimentos que já existem) e termina com ROLLBACK:
-- nada fica gravado.
--   psql "$DATABASE_URL_TESTE" -v ON_ERROR_STOP=1 -f src/db/tests/roleta_reserva_por_foco.test.sql
-- Se todas as conferências passarem, mostra "OK: reserva conta só quem tem foco".
-- A roleta roda em dias sem dados reais (22 a 24/01/2030, horário de Recife).
BEGIN;

DO $$
DECLARE
  a uuid := gen_random_uuid();  -- principal, foco em X, equipe 1
  b uuid := gen_random_uuid();  -- principal, foco só em Y (nunca chega a 2), equipe 2
  r uuid := gen_random_uuid();  -- reserva, foco em X, equipe 1
  e1 uuid; e2 uuid; x uuid; y uuid;
  l uuid[] := '{}'; v uuid; i integer;
BEGIN
  INSERT INTO auth.users (id, email, aud, role)
  SELECT u, 'foco-' || n || '@exemplo.invalid', 'authenticated', 'authenticated' FROM unnest(ARRAY[a, b, r], ARRAY['a', 'b', 'r']) AS t(u, n);
  INSERT INTO public.profiles (id, nome, email, ativo, cargo, status) VALUES
    (a, 'Foco A', 'foco-a@exemplo.invalid', true, 'corretor', 'aprovado'),
    (b, 'Foco B', 'foco-b@exemplo.invalid', true, 'corretor', 'aprovado'),
    (r, 'Foco R', 'foco-r@exemplo.invalid', true, 'corretor', 'aprovado')
  ON CONFLICT (id) DO UPDATE SET nome = EXCLUDED.nome, email = EXCLUDED.email, ativo = EXCLUDED.ativo, cargo = EXCLUDED.cargo, status = EXCLUDED.status;
  INSERT INTO public.equipes (nome) VALUES ('Teste Foco 1 ' || a) RETURNING id INTO e1;
  INSERT INTO public.equipes (nome) VALUES ('Teste Foco 2 ' || b) RETURNING id INTO e2;
  UPDATE public.profiles SET equipe_id = e1 WHERE id IN (a, r);
  UPDATE public.profiles SET equipe_id = e2 WHERE id = b;
  SELECT e.id INTO x FROM public.empreendimentos e ORDER BY e.criado_em, e.id LIMIT 1;
  SELECT e.id INTO y FROM public.empreendimentos e WHERE e.id <> x ORDER BY e.criado_em, e.id LIMIT 1;
  IF y IS NULL THEN RAISE EXCEPTION 'O teste precisa de pelo menos 2 empreendimentos cadastrados.'; END IF;
  INSERT INTO public.corretor_focos (corretor_id, empreendimento_id) VALUES (a, x), (b, y), (r, x);
  INSERT INTO public.roleta_chegadas (dia, corretor_id, chegou_em, ordem, apto, reserva)
  SELECT d, c, d + time '12:00', o, true, c = r
    FROM unnest(ARRAY['2030-01-22', '2030-01-23', '2030-01-24']::date[]) d, unnest(ARRAY[a, b, r]) WITH ORDINALITY AS t(c, o);

  -- 1. B, sem foco em X, não segura a reserva: A recebe 2 e o 3º lead de X vai para R.
  FOR i IN 1..3 LOOP
    INSERT INTO public.leads (nome, empreendimento_id, status, criado_em)
    VALUES ('Foco ' || i, x, 'novo', '2030-01-22 09:10-03'::timestamptz + make_interval(mins => i)) RETURNING id INTO v;
    l := l || v;
  END LOOP;
  PERFORM public.roleta_distribuir('2030-01-22 09:20-03');
  IF (SELECT corretor_id FROM public.leads WHERE id = l[1]) IS DISTINCT FROM a OR (SELECT corretor_id FROM public.leads WHERE id = l[2]) IS DISTINCT FROM a THEN
    RAISE EXCEPTION '1: os 2 primeiros leads de X deviam ir para A, da lista principal';
  END IF;
  IF (SELECT corretor_id FROM public.leads WHERE id = l[3]) IS DISTINCT FROM r THEN RAISE EXCEPTION '1: o 3º lead de X devia ir para a reserva'; END IF;
  UPDATE public.leads SET aceite_ate = NULL WHERE corretor_id IN (a, b, r);  -- aceitos: não vencem no passo seguinte

  -- 2. Ninguém da principal com foco em X: a reserva recebe na hora.
  UPDATE public.roleta_chegadas SET apto = false WHERE dia = '2030-01-23' AND corretor_id = a;
  INSERT INTO public.leads (nome, empreendimento_id, status, criado_em) VALUES ('Foco 4', x, 'novo', '2030-01-23 09:10-03') RETURNING id INTO v;
  PERFORM public.roleta_distribuir('2030-01-23 09:20-03');
  IF (SELECT corretor_id FROM public.leads WHERE id = v) IS DISTINCT FROM r THEN RAISE EXCEPTION '2: sem principal com foco, a reserva recebe'; END IF;
  UPDATE public.leads SET aceite_ate = NULL WHERE corretor_id IN (a, b, r);  -- aceitos: não vencem no passo seguinte

  -- 3. Lead preso à equipe 1: B (equipe 2) passa a ter foco em X, mas não segura a reserva da equipe 1.
  --    Num lead comum, B segura.
  INSERT INTO public.corretor_focos (corretor_id, empreendimento_id) VALUES (b, x);
  UPDATE public.roleta_chegadas SET apto = false WHERE dia = '2030-01-24' AND corretor_id = a;
  INSERT INTO public.leads (nome, empreendimento_id, status, criado_em) VALUES ('Foco 5', x, 'novo', '2030-01-24 09:10-03') RETURNING id INTO v;
  PERFORM public.roleta_distribuir('2030-01-24 09:20-03');
  IF (SELECT corretor_id FROM public.leads WHERE id = v) IS DISTINCT FROM b THEN RAISE EXCEPTION '3: lead comum vai para B, da principal'; END IF;
  INSERT INTO public.leads (nome, empreendimento_id, status, criado_em, roleta_equipe_id) VALUES ('Foco 6', x, 'novo', '2030-01-24 09:11-03', e1) RETURNING id INTO v;
  PERFORM public.roleta_distribuir('2030-01-24 09:21-03');
  IF (SELECT corretor_id FROM public.leads WHERE id = v) IS DISTINCT FROM r THEN RAISE EXCEPTION '3: lead da equipe 1 devia ir para a reserva da equipe 1'; END IF;
END $$;

SELECT 'OK: reserva conta só quem tem foco' AS resultado;

ROLLBACK;
