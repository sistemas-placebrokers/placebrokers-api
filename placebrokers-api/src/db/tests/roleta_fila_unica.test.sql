-- Teste da roleta em fila única (migration 20261215_roleta_fila_unica.sql).
-- Rodar em banco de teste (local ou branch), NUNCA na produção: ele cria perfis falsos e termina com ROLLBACK.
--   psql "$DATABASE_URL_TESTE" -v ON_ERROR_STOP=1 -f src/db/tests/roleta_fila_unica.test.sql
-- Se todas as conferências passarem, imprime "OK: roleta em fila única".
-- Cenário (terça 15/12/2026, 10h de Recife): chegada A, B, C (ordem 1, 2, 3). Focos: A = Y e Z, B = X, C = X e Y.
BEGIN;

CREATE TEMP TABLE _ids (nome text PRIMARY KEY, id uuid);
INSERT INTO _ids SELECT n, gen_random_uuid() FROM unnest(ARRAY['A','B','C','X','Y','Z']) n;

INSERT INTO public.profiles (id, ativo, cargo, status)
SELECT id, true, 'corretor'::public.user_role, 'aprovado' FROM _ids WHERE nome IN ('A','B','C');
INSERT INTO public.empreendimentos (id) SELECT id FROM _ids WHERE nome IN ('X','Y','Z');

INSERT INTO public.roleta_chegadas (dia, corretor_id, chegou_em, ordem, apto)
SELECT '2026-12-15', i.id, '2026-12-15 07:00-03'::timestamptz + (o || ' minutes')::interval, o, true
  FROM (VALUES ('A',1),('B',2),('C',3)) v(nome,o) JOIN _ids i ON i.nome = v.nome;

INSERT INTO public.corretor_focos (corretor_id, empreendimento_id)
SELECT c.id, e.id FROM (VALUES ('A','Y'),('A','Z'),('B','X'),('C','X'),('C','Y')) v(c_nome,e_nome)
  JOIN _ids c ON c.nome = v.c_nome JOIN _ids e ON e.nome = v.e_nome;

-- Leads em sequência: X, Y, X, Y, Z, X. Fila a cada passo (quem recebe desce ao fim):
--   X -> B (A não tem foco em X e continua na frente)  fila: A, C, B
--   Y -> A                                              fila: C, B, A
--   X -> C                                              fila: B, A, C
--   Y -> A (B não tem Y; A está à frente de C)          fila: B, C, A
--   Z -> A (único com foco em Z)                        fila: B, C, A
--   X -> B                                              fila: C, A, B
INSERT INTO public.leads (empreendimento_id, criado_em, status)
SELECT e.id, '2026-12-15 09:30-03'::timestamptz + (v.n || ' minutes')::interval, 'novo'
  FROM (VALUES (1,'X'),(2,'Y'),(3,'X'),(4,'Y'),(5,'Z'),(6,'X')) v(n,e_nome) JOIN _ids e ON e.nome = v.e_nome;

SELECT public.roleta_distribuir('2026-12-15 10:00-03'::timestamptz) AS distribuidos \gset

DO $$
DECLARE
  v_esperado text[] := ARRAY['B','A','C','A','A','B'];  -- quem deve receber cada lead, na ordem
  v_real text[];
BEGIN
  SELECT array_agg(c.nome ORDER BY l.criado_em) INTO v_real
    FROM public.leads l JOIN _ids c ON c.id = l.corretor_id;
  IF v_real IS DISTINCT FROM v_esperado THEN
    RAISE EXCEPTION 'Ordem errada. Esperado %, veio %', v_esperado, v_real;
  END IF;
END $$;
-- Repasse manual não mexe na fila. Fila agora: C, A, B (B recebeu o lead 6, o último).
-- O gerente repassa o lead 6 (de B) para C. Se o repasse mexesse na fila, B voltaria ao topo e receberia o próximo X.
UPDATE public.leads SET corretor_id = (SELECT id FROM _ids WHERE nome = 'C')
 WHERE criado_em = '2026-12-15 09:36-03'::timestamptz;
INSERT INTO public.leads (empreendimento_id, criado_em, status)
SELECT id, '2026-12-15 09:37-03', 'novo' FROM _ids WHERE nome = 'X';           -- lead 7
SELECT public.roleta_distribuir('2026-12-15 10:01-03'::timestamptz) \gset
-- Atribuição manual de lead que estava aguardando também não conta. Fila agora: A, B, C (C recebeu o 7).
INSERT INTO public.leads (empreendimento_id, corretor_id, criado_em, status)
SELECT x.id, b.id, '2026-12-15 09:38-03', 'novo' FROM _ids x, _ids b WHERE x.nome = 'X' AND b.nome = 'B';  -- lead 8, na mão para B
INSERT INTO public.leads (empreendimento_id, criado_em, status)
SELECT id, '2026-12-15 09:39-03', 'novo' FROM _ids WHERE nome = 'X';           -- lead 9
SELECT public.roleta_distribuir('2026-12-15 10:02-03'::timestamptz) \gset

DO $$
DECLARE v_real text[];
BEGIN
  SELECT array_agg(c.nome ORDER BY l.criado_em) INTO v_real
    FROM public.leads l JOIN _ids c ON c.id = l.corretor_id
   WHERE l.criado_em >= '2026-12-15 09:37-03';
  -- lead 7 -> C (primeiro da fila com X); lead 8 -> B (na mão); lead 9 -> B (A não tem X, B é o primeiro com X)
  IF v_real IS DISTINCT FROM ARRAY['C','B','B'] THEN
    RAISE EXCEPTION 'Repasse/atribuição manual mexeram na fila. Esperado {C,B,B}, veio %', v_real;
  END IF;
END $$;
SELECT 'OK: roleta em fila única' AS resultado;

ROLLBACK;
