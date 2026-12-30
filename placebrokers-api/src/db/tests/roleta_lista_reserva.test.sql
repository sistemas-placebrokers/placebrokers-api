-- Teste da lista de reserva (20261221) com os horários da 20261231_roleta_horarios_da_recepcao.sql (rodar depois dela).
-- Cria perfis e leads falsos (usa 1 empreendimento que já existe) e termina com ROLLBACK: nada fica gravado.
-- Funciona no SQL Editor do Supabase e no psql:
--   psql "$DATABASE_URL_TESTE" -v ON_ERROR_STOP=1 -f src/db/tests/roleta_lista_reserva.test.sql
-- Se todas as conferências passarem, mostra "OK: listas principal e reserva".
-- A roleta roda num dia sem dados reais (quarta 16/01/2030, horário de Recife).
BEGIN;

DO $$
DECLARE
  a uuid := gen_random_uuid();  -- chega 08h30: principal
  b uuid := gen_random_uuid();  -- lançado 09h14: principal
  r uuid := gen_random_uuid();  -- lançado 10h04: reserva
  f uuid := gen_random_uuid();  -- lançado 10h05: fora da lista
  x uuid;
  l uuid[] := '{}';
  v uuid;
  c record;
  i integer;
BEGIN
  INSERT INTO auth.users (id, email, aud, role) VALUES
    (a, 'reserva-a@exemplo.invalid', 'authenticated', 'authenticated'),
    (b, 'reserva-b@exemplo.invalid', 'authenticated', 'authenticated'),
    (r, 'reserva-r@exemplo.invalid', 'authenticated', 'authenticated'),
    (f, 'reserva-f@exemplo.invalid', 'authenticated', 'authenticated');
  INSERT INTO public.profiles (id, nome, email, ativo, cargo, status) VALUES
    (a, 'Reserva A', 'reserva-a@exemplo.invalid', true, 'corretor', 'aprovado'),
    (b, 'Reserva B', 'reserva-b@exemplo.invalid', true, 'corretor', 'aprovado'),
    (r, 'Reserva R', 'reserva-r@exemplo.invalid', true, 'corretor', 'aprovado'),
    (f, 'Reserva F', 'reserva-f@exemplo.invalid', true, 'corretor', 'aprovado')
  ON CONFLICT (id) DO UPDATE
    SET nome = EXCLUDED.nome, email = EXCLUDED.email, ativo = EXCLUDED.ativo,
        cargo = EXCLUDED.cargo, status = EXCLUDED.status;
  SELECT e.id INTO x FROM public.empreendimentos e ORDER BY e.criado_em, e.id LIMIT 1;
  IF x IS NULL THEN RAISE EXCEPTION 'O teste precisa de pelo menos 1 empreendimento cadastrado.'; END IF;
  INSERT INTO public.corretor_focos (corretor_id, empreendimento_id) VALUES (a, x), (b, x), (r, x), (f, x);
  UPDATE public.roleta_regras SET prazo_aceite_min = 10;

  -- 1. Lançado até 09h15: principal; até 10h05: reserva; depois: fora (não recebe).
  SELECT * INTO c FROM public.roleta_registrar_chegada(a, NULL, '2030-01-16 08:30-03');
  IF NOT c.apto OR c.reserva THEN RAISE EXCEPTION '1: 08h30 devia ser principal'; END IF;
  SELECT * INTO c FROM public.roleta_registrar_chegada(b, NULL, '2030-01-16 09:14-03');
  IF NOT c.apto OR c.reserva THEN RAISE EXCEPTION '1: 09h14 devia ser principal'; END IF;
  SELECT * INTO c FROM public.roleta_registrar_chegada(r, NULL, '2030-01-16 10:04-03');
  IF NOT c.apto OR NOT c.reserva THEN RAISE EXCEPTION '1: 10h04 devia ser reserva'; END IF;
  SELECT * INTO c FROM public.roleta_registrar_chegada(f, NULL, '2030-01-16 10:05-03');
  IF c.apto OR NOT c.reserva THEN RAISE EXCEPTION '1: 10h05 devia ficar fora da lista'; END IF;
  -- Marcar de novo devolve a mesma situação.
  SELECT * INTO c FROM public.roleta_registrar_chegada(r, NULL, '2030-01-16 11:00-03');
  IF c.novo OR NOT c.reserva OR c.ordem <> 3 THEN RAISE EXCEPTION '1: segunda marcação devia devolver a mesma posição'; END IF;

  -- Leads criados às 09h10, um minuto de diferença entre eles.
  FOR i IN 1..5 LOOP
    INSERT INTO public.leads (nome, empreendimento_id, status, criado_em)
    VALUES ('Cliente Reserva ' || i, x, 'novo', '2030-01-16 09:10-03'::timestamptz + make_interval(mins => i))
    RETURNING id INTO v;
    l := l || v;
  END LOOP;

  -- 2. A roleta não começa sozinha antes das 09h15.
  DELETE FROM public.roleta_dias WHERE dia = '2030-01-16';
  IF public.roleta_distribuir('2030-01-16 09:14:59-03') <> 0 OR EXISTS (SELECT 1 FROM public.roleta_dias WHERE dia = '2030-01-16') THEN
    RAISE EXCEPTION '2: a roleta não podia começar às 09h14';
  END IF;

  -- 3. Com os 3 primeiros leads, só a principal recebe: A, B, A. A reserva ainda não.
  UPDATE public.leads SET roleta_desde = '2030-01-17 00:00-03' WHERE id = ANY (l[4:5]);  -- seguram os 2 últimos
  PERFORM public.roleta_distribuir('2030-01-16 09:20-03');
  IF NOT EXISTS (SELECT 1 FROM public.roleta_dias WHERE dia = '2030-01-16' AND iniciada_por IS NULL) THEN
    RAISE EXCEPTION '3: a roleta devia ter começado sozinha';
  END IF;
  IF (SELECT corretor_id FROM public.leads WHERE id = l[1]) IS DISTINCT FROM a
     OR (SELECT corretor_id FROM public.leads WHERE id = l[2]) IS DISTINCT FROM b
     OR (SELECT corretor_id FROM public.leads WHERE id = l[3]) IS DISTINCT FROM a THEN
    RAISE EXCEPTION '3: a ordem devia ser A, B, A';
  END IF;

  -- 4. 4º lead: B completa 2. 5º lead: todos da principal com 2, a reserva recebe.
  UPDATE public.leads SET roleta_desde = criado_em WHERE id = ANY (l[4:5]);
  PERFORM public.roleta_distribuir('2030-01-16 09:22-03');
  IF (SELECT corretor_id FROM public.leads WHERE id = l[4]) IS DISTINCT FROM b THEN
    RAISE EXCEPTION '4: o 4º lead devia ir para B';
  END IF;
  IF (SELECT corretor_id FROM public.leads WHERE id = l[5]) IS DISTINCT FROM r THEN
    RAISE EXCEPTION '4: o 5º lead devia ir para a reserva';
  END IF;
  IF EXISTS (SELECT 1 FROM public.roleta_entregas WHERE corretor_id = f) THEN
    RAISE EXCEPTION '4: quem entrou depois das 10h05 não podia receber';
  END IF;

  -- 5. O admin libera quem entrou depois das 10h05: entra como reserva (não passa na frente da reserva).
  UPDATE public.roleta_chegadas SET apto = true WHERE dia = '2030-01-16' AND corretor_id = f;
  IF NOT (SELECT reserva FROM public.roleta_chegadas WHERE dia = '2030-01-16' AND corretor_id = f) THEN
    RAISE EXCEPTION '5: liberado pelo admin continua na reserva';
  END IF;

  -- 6. A recepção pôs para rodar às 08h50: quem é lançado depois, até 09h15, continua na principal.
  DELETE FROM public.roleta_chegadas WHERE dia = '2030-01-17';
  INSERT INTO public.roleta_dias (dia, iniciada_em, iniciada_por) VALUES ('2030-01-17', '2030-01-17 08:50-03', NULL)
  ON CONFLICT (dia) DO NOTHING;
  SELECT * INTO c FROM public.roleta_registrar_chegada(b, NULL, '2030-01-17 08:55-03');
  IF NOT c.apto OR c.reserva THEN RAISE EXCEPTION '6: a roleta rodando não fecha a lista principal'; END IF;

  -- 7. Domingo continua sem roleta.
  SELECT * INTO c FROM public.roleta_registrar_chegada(a, NULL, '2030-01-20 08:00-03');
  IF c.apto THEN RAISE EXCEPTION '7: domingo não tem roleta'; END IF;
END $$;

SELECT 'OK: listas principal e reserva' AS resultado;

ROLLBACK;
