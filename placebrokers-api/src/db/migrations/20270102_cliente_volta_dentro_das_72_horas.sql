-- Place Brokers PI4: cliente que se cadastra de novo só continua com o corretor dentro das 72 horas (26/12/2026).
-- * Continua com o corretor, que recebe o aviso "Cliente voltou pelo site", se o lead estiver dentro das 72 horas ou se ele estiver
--   em contato com o cliente (conversa, retorno combinado ou visita marcada seguram o prazo).
-- * Passou disso, ou foi encerrado: entra na roleta como lead novo, e quem estava com ele não recebe de volta de jeito nenhum
--   (nem pela roleta, nem pelo painel) e não é avisado.
-- * Antes, o lead vencido continuava com o corretor até sair no próximo lote do painel, e voltar pelo site o devolvia para ele.
-- * Se só quem perdeu tiver o foco, continua valendo: vai para o diretor.
-- Aditivo: troca uma função (mudanças marcadas nela). Rodar DEPOIS da 20261230_lead_encerrado_regra_final.sql. A API não muda.
BEGIN;

CREATE OR REPLACE FUNCTION public.registrar_lead_site(p_nome text, p_email text, p_telefone text, p_empreendimento_id uuid, p_mensagem text, p_segmento text DEFAULT NULL::text)
 RETURNS TABLE(lead_id uuid, repetido boolean)
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $func$
DECLARE
  v_email text := nullif(lower(btrim(p_email)), '');
  v_tel text := nullif(regexp_replace(coalesce(p_telefone, ''), '\D', '', 'g'), '');
  v_nome text := btrim(p_nome);
  v_msg text := nullif(btrim(p_mensagem), '');
  v_lead public.leads%ROWTYPE;
  v_achou boolean;
  v_id uuid;
  v_desc text;
  v_sai boolean := false;
  v_encerrado boolean;
  v_passou boolean := false;
BEGIN
  -- Serializa os envios do site: dois cliques ao mesmo tempo não geram dois leads.
  PERFORM pg_advisory_xact_lock(hashtext('registrar_lead_site'));

  -- Mesma pessoa = mesmo e-mail ou mesmo telefone. Prefere o lead ainda em aberto.
  SELECT * INTO v_lead
    FROM public.leads l
   WHERE (v_email IS NOT NULL AND lower(l.email) = v_email)
      OR (v_tel IS NOT NULL AND l.telefone = v_tel)
   ORDER BY CASE l.status::text WHEN 'novo' THEN 0 WHEN 'em_atendimento' THEN 0 WHEN 'perdido' THEN 1 ELSE 2 END,
            l.criado_em DESC
   LIMIT 1
   FOR UPDATE;
  v_achou := FOUND;

  v_desc := 'Novo contato pelo site'
    || CASE WHEN v_achou AND lower(v_nome) <> lower(btrim(v_lead.nome)) THEN ' com o nome "' || v_nome || '"' ELSE '' END
    || CASE WHEN v_achou AND v_email IS NOT NULL AND v_lead.email IS DISTINCT FROM v_email THEN ' · e-mail ' || v_email ELSE '' END
    || CASE WHEN v_achou AND v_tel IS NOT NULL AND v_lead.telefone IS DISTINCT FROM v_tel THEN ' · telefone ' || v_tel ELSE '' END
    || coalesce('. ' || v_msg, '');

  IF v_achou AND v_lead.status <> 'convertido'::public.lead_status THEN
    v_encerrado := v_lead.status = 'perdido'::public.lead_status;
    -- Mudança: passou das 72 horas sem conversa, retorno ou visita marcada. É a mesma conta do painel de leads (feriado não
    -- conta; lead cadastrado pelo próprio corretor, esperando aceite ou com venda fica de fora).
    v_passou := EXISTS (SELECT 1 FROM public.leads_em_contagem() c
                         WHERE c.lead_id = v_lead.id AND public.prazo_sem_feriado(c.desde, 72) <= now());
    -- Corretor desativado, lead encerrado ou fora das 72 horas: o lead sai dele (menos com venda pendente, que o gerente resolve antes).
    IF v_encerrado OR v_lead.corretor_id IS NOT NULL THEN
      v_sai := v_encerrado OR v_passou OR (SELECT p.ativo IS NOT TRUE FROM public.profiles p WHERE p.id = v_lead.corretor_id);
      v_sai := coalesce(v_sai, true) AND NOT EXISTS (
        SELECT 1 FROM public.clientes c JOIN public.vendas v ON v.cliente_id = c.id
         WHERE c.lead_id = v_lead.id AND v.status = 'pendente'::public.venda_status);
    END IF;

    UPDATE public.leads
       SET status = CASE WHEN status = 'perdido'::public.lead_status THEN 'novo'::public.lead_status ELSE status END,
           email = coalesce(email, v_email),
           telefone = coalesce(telefone, v_tel),
           -- Nova oportunidade: vale o empreendimento que o cliente escolheu agora.
           empreendimento_id = coalesce(p_empreendimento_id, empreendimento_id),
           segmento = coalesce(p_segmento, segmento),
           -- Lead sem corretor volta a contar os 7 dias da roleta a partir de agora.
           -- Encerrado, fora das 72 horas ou no painel: volta como lead novo, com a mensagem de agora. Quem perdeu não recebe de novo.
           mensagem = CASE WHEN v_encerrado OR v_passou OR no_painel_desde IS NOT NULL THEN coalesce(v_msg, mensagem) ELSE mensagem END,
           nao_volta_para = CASE WHEN (v_encerrado OR v_passou) AND v_sai AND corretor_id IS NOT NULL
                                 THEN array_remove(nao_volta_para, corretor_id) || corretor_id ELSE nao_volta_para END,
           roleta_desde = CASE WHEN corretor_id IS NULL THEN now() ELSE roleta_desde END,
           atualizado_em = now()
     WHERE id = v_lead.id;

    INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao)
    VALUES (v_lead.id, NULL, 'observacao',
            left(v_desc || CASE WHEN v_encerrado AND NOT v_sai THEN ' (lead reaberto)' ELSE '' END, 2000));

    IF v_sai THEN
      PERFORM public.devolver_lead_roleta(v_lead.id,
        CASE WHEN v_encerrado THEN 'Voltou para a roleta como lead novo: estava encerrado e o cliente se cadastrou de novo.'
             WHEN v_passou THEN 'Voltou para a roleta como lead novo: mais de 72 horas sem conversa e o cliente se cadastrou de novo.'
             ELSE 'Voltou para a roleta: o cliente voltou pelo site e o corretor anterior está desativado.' END);
      -- O cliente sai da carteira de quem perdeu e segue o lead no aceite.
      IF v_encerrado OR v_passou THEN UPDATE public.clientes c SET corretor_id = NULL WHERE c.lead_id = v_lead.id; END IF;
    END IF;

    RETURN QUERY SELECT v_lead.id, true;
    RETURN;
  END IF;

  -- Pessoa nova, ou já cliente voltando com novo interesse: abre um lead novo.
  INSERT INTO public.leads (nome, email, telefone, empreendimento_id, segmento, mensagem, origem, status)
  VALUES (v_nome, v_email, v_tel, p_empreendimento_id, p_segmento,
          nullif(CASE WHEN v_achou THEN 'Já é cliente (voltou pelo site). ' ELSE '' END || coalesce(v_msg, ''), ''),
          'site', 'novo'::public.lead_status)
  RETURNING id INTO v_id;

  IF v_achou THEN
    INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao)
    VALUES (v_id, NULL, 'observacao', left('Mesma pessoa do lead convertido ' || v_lead.id::text || '. ' || v_desc, 2000));
  END IF;

  RETURN QUERY SELECT v_id, v_achou;
END;
$func$;

NOTIFY pgrst, 'reload schema';

COMMIT;
