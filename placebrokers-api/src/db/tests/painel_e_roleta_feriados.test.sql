-- Teste da migração 20261222_painel_e_roleta_feriados.sql (rodar depois dela).
-- Cria perfis e leads falsos (usa 1 empreendimento que já existe) e termina com ROLLBACK: nada fica gravado.
--   psql "$DATABASE_URL_TESTE" -v ON_ERROR_STOP=1 -f src/db/tests/painel_e_roleta_feriados.test.sql
-- Se todas as conferências passarem, mostra "OK: feriado não conta na roleta nem no painel".
-- Usa a sexta 07/09/2029 (Independência) e a semana em volta, sem dados reais.
BEGIN;

UPDATE public.leads SET movimentado_em = '2031-01-01', no_painel_desde = NULL;
UPDATE public.roleta_regras SET painel_limite_dia = 20;

DO $$
DECLARE
  a uuid := gen_random_uuid();
  x uuid; l uuid; n uuid;
  velho timestamptz := '2029-08-01 10:00-03';
BEGIN
  -- 1. Prazos: o feriado inteiro não conta; o domingo conta.
  IF public.prazo_sem_feriado('2029-09-05 10:00-03', 72) <> '2029-09-09 10:00-03' THEN RAISE EXCEPTION '1: quarta 10h + 72h passando pelo feriado = domingo 10h'; END IF;
  IF public.prazo_sem_feriado('2029-09-07 15:00-03', 24) <> '2029-09-09 00:00-03' THEN RAISE EXCEPTION '1: contagem que começa no feriado só corre a partir da meia-noite'; END IF;
  IF public.prazo_sem_feriado('2029-09-04 10:00-03', 24) <> '2029-09-05 10:00-03' THEN RAISE EXCEPTION '1: sem feriado no meio nada muda'; END IF;
  IF public.prazo_sem_feriado('2029-09-14 10:00-03', 72) <> '2029-09-17 10:00-03' THEN RAISE EXCEPTION '1: domingo conta'; END IF;
  -- Feriados do Natal e do Ano-Novo, e a Sexta-feira Santa, estão na lista.
  IF (SELECT count(*) FROM public.feriados WHERE dia IN ('2026-12-25', '2027-01-01', '2027-03-06', '2027-03-26', '2027-06-24')) <> 5 THEN
    RAISE EXCEPTION '1: faltou feriado na lista';
  END IF;

  INSERT INTO auth.users (id, email, aud, role) VALUES (a, 'feriado-a@exemplo.invalid', 'authenticated', 'authenticated');
  INSERT INTO public.profiles (id, nome, email, ativo, cargo, status) VALUES (a, 'Feriado A', 'feriado-a@exemplo.invalid', true, 'corretor', 'aprovado')
  ON CONFLICT (id) DO UPDATE SET nome = EXCLUDED.nome, email = EXCLUDED.email, ativo = EXCLUDED.ativo, cargo = EXCLUDED.cargo, status = EXCLUDED.status;
  SELECT e.id INTO x FROM public.empreendimentos e ORDER BY e.criado_em, e.id LIMIT 1;

  -- 2. Parado desde terça, 20h: aviso na quinta, 20h. As 72 horas venceriam na sexta, 20h, mas a sexta não conta.
  INSERT INTO public.leads (nome, corretor_id, status, atribuido_em) VALUES ('Feriado Um', a, 'em_atendimento', velho) RETURNING id INTO l;
  UPDATE public.leads SET movimentado_em = '2029-09-04 20:00-03' WHERE id = l;
  IF (SELECT count(*) FROM public.painel_avisar_parados('2029-09-06 20:00-03')) <> 1 THEN RAISE EXCEPTION '2: faltou o aviso de quinta'; END IF;
  IF (SELECT painel_a_partir_de FROM public.leads WHERE id = l) IS DISTINCT FROM '2029-09-08 20:00-03'::timestamptz THEN
    RAISE EXCEPTION '2: o corretor devia ver sábado, 20h';
  END IF;
  IF public.painel_publicar('2029-09-07 14:00-03') <> 0 THEN RAISE EXCEPTION '2: feriado não publica'; END IF;
  IF public.painel_publicar('2029-09-08 14:00-03') <> 0 THEN RAISE EXCEPTION '2: no sábado ainda não deu 72 horas'; END IF;
  IF public.painel_publicar('2029-09-10 08:00-03') <> 1 THEN RAISE EXCEPTION '2: devia sair na segunda, 8h'; END IF;

  -- 3. No feriado o aviso não sai, e nem quem já estava na fila é publicado.
  INSERT INTO public.leads (nome, corretor_id, status, atribuido_em) VALUES ('Feriado Dois', a, 'em_atendimento', velho) RETURNING id INTO n;
  UPDATE public.leads SET movimentado_em = velho WHERE id = n;
  IF (SELECT count(*) FROM public.painel_avisar_parados('2029-09-07 10:00-03')) <> 0 THEN RAISE EXCEPTION '3: aviso no feriado'; END IF;
  UPDATE public.leads SET parado_avisado_em = '2029-09-01 10:00-03' WHERE id = n;
  IF public.painel_publicar('2029-09-07 11:00-03') <> 0 THEN RAISE EXCEPTION '3: lote no feriado'; END IF;
  IF public.painel_publicar('2029-09-08 08:00-03') <> 1 THEN RAISE EXCEPTION '3: no sábado, depois do feriado, publica'; END IF;

  -- 4. Roleta: no feriado o lead novo espera; no dia seguinte vai para quem tem foco.
  INSERT INTO public.corretor_focos (corretor_id, empreendimento_id) VALUES (a, x) ON CONFLICT DO NOTHING;
  INSERT INTO public.roleta_chegadas (dia, corretor_id, chegou_em, ordem, apto) VALUES
    ('2029-09-07', a, '2029-09-07 08:00-03', 1, true), ('2029-09-08', a, '2029-09-08 08:00-03', 1, true);
  INSERT INTO public.leads (nome, empreendimento_id, status, criado_em) VALUES ('Feriado Três', x, 'novo', '2029-09-07 09:00-03') RETURNING id INTO n;
  PERFORM public.roleta_distribuir('2029-09-07 10:00-03');
  IF (SELECT corretor_id FROM public.leads WHERE id = n) IS NOT NULL THEN RAISE EXCEPTION '4: roleta rodou no feriado'; END IF;
  PERFORM public.roleta_distribuir('2029-09-08 10:00-03');
  IF (SELECT corretor_id FROM public.leads WHERE id = n) IS DISTINCT FROM a THEN RAISE EXCEPTION '4: no sábado o lead devia ir para A'; END IF;
END $$;

SELECT 'OK: feriado não conta na roleta nem no painel' AS resultado;

ROLLBACK;
