-- Place Brokers PI4: cliente cadastrado pelo corretor espera o gerente, e venda da base sem duplicar cliente
-- (regras de 22/12/2026; Anexo I, melhoria d; caso de uso UC14).
-- * O cliente que o próprio corretor cadastra só recebe visita e venda depois que o gerente aprovar. Assim ninguém
--   puxa para si os clientes de uma base impressa. Os clientes que já existem continuam valendo.
-- * Venda da base: só o gerente registra, e ela já entra confirmada. O cliente é achado pelo telefone (de qualquer
--   equipe ou diretoria) e passa para o corretor que vendeu, com o VGV; se não existir, é criado.
--   O corretor anterior fica guardado na venda, para ver quem vendeu.
-- Aditivo: cria três colunas e uma função. Rodar ANTES de publicar a API desta versão.
BEGIN;

ALTER TABLE public.clientes ADD COLUMN IF NOT EXISTS aguarda_aprovacao boolean NOT NULL DEFAULT false;
ALTER TABLE public.vendas
  ADD COLUMN IF NOT EXISTS da_base boolean NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS corretor_anterior_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL;
CREATE INDEX IF NOT EXISTS vendas_corretor_anterior_idx ON public.vendas (corretor_anterior_id) WHERE corretor_anterior_id IS NOT NULL;

COMMENT ON COLUMN public.clientes.aguarda_aprovacao IS 'Cadastrado pelo corretor e ainda não aprovado pelo gerente: não recebe visita nem venda.';
COMMENT ON COLUMN public.vendas.corretor_anterior_id IS 'Venda da base: com quem o cliente estava antes.';

-- Quem pode registrar (gerente, corretor da equipe dele) é conferido na API.
CREATE OR REPLACE FUNCTION public.registrar_venda_da_base(
  p_gerente_id uuid,
  p_corretor_id uuid,
  p_nome text,
  p_telefone text,
  p_empreendimento_id uuid,
  p_valor numeric,
  p_unidade text,
  p_data_venda date
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $func$
DECLARE
  v_lead public.leads%ROWTYPE;
  v_cliente public.clientes%ROWTYPE;
  v_anterior uuid;
  v_venda uuid;
BEGIN
  -- Dois envios do mesmo cliente ao mesmo tempo: o segundo espera e encontra o que o primeiro gravou.
  PERFORM pg_advisory_xact_lock(hashtext('venda_da_base:' || p_telefone));

  -- Mesmo telefone = mesma pessoa. Prefere o lead ainda em aberto, como no cadastro do site.
  SELECT * INTO v_lead FROM public.leads l
   WHERE l.telefone = p_telefone
   ORDER BY CASE l.status::text WHEN 'novo' THEN 0 WHEN 'em_atendimento' THEN 0 WHEN 'perdido' THEN 1 ELSE 2 END, l.criado_em DESC
   LIMIT 1 FOR UPDATE;
  SELECT * INTO v_cliente FROM public.clientes c
   WHERE c.lead_id = v_lead.id OR regexp_replace(coalesce(c.telefone, ''), '\D', '', 'g') = p_telefone
   ORDER BY (c.lead_id = v_lead.id) DESC NULLS LAST, c.criado_em
   LIMIT 1 FOR UPDATE;

  IF EXISTS (SELECT 1 FROM public.vendas v WHERE v.cliente_id = v_cliente.id AND v.status = 'pendente'::public.venda_status) THEN
    RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'PB_VENDA_PENDENTE';
  END IF;
  IF EXISTS (SELECT 1 FROM public.vendas v
              WHERE v.cliente_id = v_cliente.id AND v.da_base AND v.corretor_id = p_corretor_id
                AND v.empreendimento_id = p_empreendimento_id AND v.data_venda = p_data_venda) THEN
    RAISE EXCEPTION USING ERRCODE = 'P0001', MESSAGE = 'PB_VENDA_REPETIDA';
  END IF;

  v_anterior := nullif(coalesce(v_lead.corretor_id, v_cliente.corretor_id), p_corretor_id);

  IF v_cliente.id IS NULL THEN
    INSERT INTO public.clientes (nome, telefone, corretor_id, lead_id)
    VALUES (p_nome, p_telefone, p_corretor_id, v_lead.id)
    RETURNING * INTO v_cliente;
  ELSE
    UPDATE public.clientes SET corretor_id = p_corretor_id, aguarda_aprovacao = false WHERE id = v_cliente.id;
    -- Visitas que ainda vão acontecer seguem o cliente, como no repasse.
    UPDATE public.agendamentos a SET corretor_id = p_corretor_id
     WHERE a.cliente_id = v_cliente.id AND a.data_hora >= now()
       AND a.status IN ('agendado'::public.agendamento_status, 'confirmado'::public.agendamento_status);
  END IF;

  INSERT INTO public.vendas (corretor_id, cliente_id, empreendimento_id, valor, unidade, data_venda, status,
                             confirmado_por, confirmado_em, da_base, corretor_anterior_id)
  VALUES (p_corretor_id, v_cliente.id, p_empreendimento_id, p_valor, p_unidade, p_data_venda, 'confirmada'::public.venda_status,
          p_gerente_id, now(), true, v_anterior)
  RETURNING id INTO v_venda;

  IF v_lead.id IS NOT NULL THEN
    UPDATE public.leads
       SET corretor_id = p_corretor_id, status = 'convertido'::public.lead_status, aceite_ate = NULL, aguardando_gerente_id = NULL,
           roleta_equipe_id = NULL,
           -- Não gera o aviso de "lead novo" para quem vendeu.
           atribuido_em = now(), notificado_em = now(), atualizado_em = now()
     WHERE id = v_lead.id;

    INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao)
    VALUES (v_lead.id, p_gerente_id, 'observacao',
            'Venda da base: vendido por ' || (SELECT p.nome FROM public.profiles p WHERE p.id = p_corretor_id)
            || ', gerente ' || (SELECT p.nome FROM public.profiles p WHERE p.id = p_gerente_id)
            || coalesce('. Antes estava com ' || (SELECT p.nome FROM public.profiles p WHERE p.id = v_anterior), '') || '.');
  END IF;

  RETURN v_venda;
END;
$func$;

REVOKE ALL ON FUNCTION public.registrar_venda_da_base(uuid, uuid, text, text, uuid, numeric, text, date) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.registrar_venda_da_base(uuid, uuid, text, text, uuid, numeric, text, date) TO service_role;

NOTIFY pgrst, 'reload schema';

COMMIT;
