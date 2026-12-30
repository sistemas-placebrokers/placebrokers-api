-- Teste da migração 20261223_venda_da_base.sql (rodar depois dela).
-- Cria perfis, leads e clientes falsos (usa 1 empreendimento que já existe) e termina com ROLLBACK: nada fica gravado.
--   psql "$DATABASE_URL_TESTE" -v ON_ERROR_STOP=1 -f src/db/tests/venda_da_base.test.sql
-- Se todas as conferências passarem, mostra "OK: venda da base sem duplicar cliente".
BEGIN;

DO $$
DECLARE
  g uuid := gen_random_uuid(); a uuid := gen_random_uuid(); n uuid := gen_random_uuid();  -- gerente, corretor antigo, corretor novo
  x uuid; l uuid; c uuid; v uuid; r record; erro text;
BEGIN
  INSERT INTO auth.users (id, email, aud, role)
  SELECT u, 'base-' || t || '@exemplo.invalid', 'authenticated', 'authenticated' FROM unnest(ARRAY[g, a, n], ARRAY['g', 'a', 'n']) AS q(u, t);
  INSERT INTO public.profiles (id, nome, email, ativo, cargo, status) VALUES
    (g, 'Base Gerente', 'base-g@exemplo.invalid', true, 'gerente', 'aprovado'),
    (a, 'Base Antigo', 'base-a@exemplo.invalid', true, 'corretor', 'aprovado'),
    (n, 'Base Novo', 'base-n@exemplo.invalid', true, 'corretor', 'aprovado')
  ON CONFLICT (id) DO UPDATE SET nome = EXCLUDED.nome, email = EXCLUDED.email, ativo = EXCLUDED.ativo, cargo = EXCLUDED.cargo, status = EXCLUDED.status;
  SELECT e.id INTO x FROM public.empreendimentos e ORDER BY e.criado_em, e.id LIMIT 1;
  IF x IS NULL THEN RAISE EXCEPTION 'O teste precisa de pelo menos 1 empreendimento cadastrado.'; END IF;

  -- 1. Lead com o corretor antigo, já na carteira: nada é duplicado e tudo passa para quem vendeu.
  INSERT INTO public.leads (nome, telefone, empreendimento_id, corretor_id, status) VALUES ('Base Cliente 1', '00900000001', x, a, 'em_atendimento') RETURNING id INTO l;
  INSERT INTO public.clientes (nome, telefone, corretor_id, lead_id) VALUES ('Base Cliente 1', '00900000001', a, l) RETURNING id INTO c;
  v := public.registrar_venda_da_base(g, n, 'Nome Digitado', '00900000001', x, 200000, NULL, current_date);
  SELECT * INTO r FROM public.vendas WHERE id = v;
  IF r.corretor_id <> n OR r.corretor_anterior_id IS DISTINCT FROM a OR r.cliente_id <> c OR r.status <> 'confirmada' OR r.confirmado_por <> g OR NOT r.da_base THEN
    RAISE EXCEPTION '1: a venda devia ser do corretor novo, confirmada pelo gerente, com o antigo guardado';
  END IF;
  IF (SELECT count(*) FROM public.clientes WHERE telefone = '00900000001') <> 1 OR (SELECT corretor_id FROM public.clientes WHERE id = c) <> n THEN
    RAISE EXCEPTION '1: o cliente devia ser um só, com o corretor novo';
  END IF;
  SELECT * INTO r FROM public.leads WHERE id = l;
  IF r.corretor_id <> n OR r.status <> 'convertido' OR r.nome <> 'Base Cliente 1' THEN RAISE EXCEPTION '1: o lead devia estar convertido com o corretor novo'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.lead_atividades WHERE lead_id = l AND descricao = 'Venda da base: vendido por Base Novo, gerente Base Gerente. Antes estava com Base Antigo.') THEN
    RAISE EXCEPTION '1: faltou o histórico no lead';
  END IF;

  -- 2. A mesma venda de novo (dois cliques) não entra duas vezes.
  BEGIN
    PERFORM public.registrar_venda_da_base(g, n, 'Base Cliente 1', '00900000001', x, 200000, NULL, current_date);
    RAISE EXCEPTION '2: a venda repetida devia ser recusada';
  EXCEPTION WHEN raise_exception THEN
    GET STACKED DIAGNOSTICS erro = MESSAGE_TEXT;
    IF erro <> 'PB_VENDA_REPETIDA' THEN RAISE; END IF;
  END;

  -- 3. Venda pendente de outro corretor barra: primeiro o gerente dele decide.
  INSERT INTO public.clientes (nome, telefone, corretor_id) VALUES ('Base Cliente 2', '00900000002', a) RETURNING id INTO c;
  INSERT INTO public.vendas (corretor_id, cliente_id, empreendimento_id, valor, status) VALUES (a, c, x, 1000, 'pendente');
  BEGIN
    PERFORM public.registrar_venda_da_base(g, n, 'Base Cliente 2', '00900000002', x, 200000, NULL, current_date);
    RAISE EXCEPTION '3: a venda pendente devia barrar';
  EXCEPTION WHEN raise_exception THEN
    GET STACKED DIAGNOSTICS erro = MESSAGE_TEXT;
    IF erro <> 'PB_VENDA_PENDENTE' THEN RAISE; END IF;
  END;

  -- 4. Telefone que não existe (base impressa): cria o cliente com quem vendeu, já aprovado e sem corretor anterior.
  v := public.registrar_venda_da_base(g, n, 'Base Cliente 3', '00900000003', x, 200000, 'Torre A, 1203', current_date);
  IF NOT EXISTS (SELECT 1 FROM public.vendas s JOIN public.clientes k ON k.id = s.cliente_id
                  WHERE s.id = v AND k.nome = 'Base Cliente 3' AND k.corretor_id = n AND NOT k.aguarda_aprovacao AND s.corretor_anterior_id IS NULL) THEN
    RAISE EXCEPTION '4: devia criar o cliente com o corretor que vendeu';
  END IF;

  -- 5. Lead sem corretor (na roleta ou no painel) e cliente do próprio vendedor: sem corretor anterior.
  INSERT INTO public.leads (nome, telefone, empreendimento_id, status) VALUES ('Base Cliente 4', '00900000004', x, 'novo');
  v := public.registrar_venda_da_base(g, n, 'Base Cliente 4', '00900000004', x, 200000, NULL, current_date);
  IF (SELECT corretor_anterior_id FROM public.vendas WHERE id = v) IS NOT NULL THEN RAISE EXCEPTION '5: lead sem corretor não tem anterior'; END IF;
  INSERT INTO public.clientes (nome, telefone, corretor_id, aguarda_aprovacao) VALUES ('Base Cliente 5', '00900000005', n, true) RETURNING id INTO c;
  v := public.registrar_venda_da_base(g, n, 'Base Cliente 5', '00900000005', x, 200000, NULL, current_date);
  IF (SELECT corretor_anterior_id FROM public.vendas WHERE id = v) IS NOT NULL OR (SELECT aguarda_aprovacao FROM public.clientes WHERE id = c) THEN
    RAISE EXCEPTION '5: cliente do próprio vendedor fica aprovado e sem anterior';
  END IF;
END $$;

SELECT 'OK: venda da base sem duplicar cliente' AS resultado;

ROLLBACK;
