-- Place Brokers PI4: roleta em fila única.
-- Antes: o rodízio andava separado por empreendimento (ponteiro de quem recebeu o último lead daquele produto).
-- Agora: uma fila só, na ordem de chegada. O lead vai para o primeiro da fila que tem foco no empreendimento;
-- quem recebe desce para o fim da fila; quem foi pulado por não ter foco continua onde estava.
-- Na prática: ordena por "recebeu há mais tempo" (quem ainda não recebeu hoje vem antes, por ordem de chegada).
-- Cliente que se recadastra continua no mesmo lead e no mesmo corretor, e não mexe na fila (não gera entrega nova).
-- Repasse manual não mexe na fila: quem recebeu o lead da roleta continua "lá embaixo" e quem recebe o repasse
-- não desce. Para isso a roleta passa a guardar quem recebeu a entrega (leads.roleta_corretor_id), em vez de
-- olhar o corretor atual do lead. Lead que o admin atribui na mão (sem passar pela roleta) também não conta.
-- Aditivo: só cria uma coluna e troca a função roleta_distribuir.
BEGIN;

ALTER TABLE public.leads ADD COLUMN IF NOT EXISTS roleta_corretor_id uuid REFERENCES public.profiles(id) ON DELETE SET NULL;
CREATE INDEX IF NOT EXISTS leads_roleta_corretor_idx ON public.leads (roleta_dia, roleta_corretor_id) WHERE roleta_corretor_id IS NOT NULL;
-- Entregas que a roleta já fez antes desta migration: quem tinha o lead na hora é quem recebeu.
UPDATE public.leads SET roleta_corretor_id = corretor_id WHERE roleta_dia IS NOT NULL AND roleta_corretor_id IS NULL;

CREATE OR REPLACE FUNCTION public.roleta_distribuir(p_agora timestamptz DEFAULT now())
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $func$
DECLARE
  v_local timestamp := p_agora AT TIME ZONE 'America/Recife';
  v_dia date := (p_agora AT TIME ZONE 'America/Recife')::date;
  v_dow integer := extract(isodow FROM (p_agora AT TIME ZONE 'America/Recife'))::integer;
  v_abre time;
  v_lead record;
  v_corretor uuid;
  v_ordem integer;
  v_total integer := 0;
BEGIN
  IF v_dow = 7 THEN RETURN 0; END IF;
  v_abre := CASE WHEN v_dow = 6 THEN time '08:00' ELSE time '07:00' END;
  IF v_local::time < v_abre OR v_local::time >= time '18:00' THEN RETURN 0; END IF;

  PERFORM pg_advisory_xact_lock(hashtext('roleta:' || v_dia::text));

  -- A lista fecha sozinha às 09h se a recepção ainda não iniciou a roleta.
  IF NOT EXISTS (SELECT 1 FROM public.roleta_dias d WHERE d.dia = v_dia) THEN
    IF v_local::time >= time '09:00'
       AND EXISTS (SELECT 1 FROM public.roleta_chegadas c WHERE c.dia = v_dia AND c.apto) THEN
      INSERT INTO public.roleta_dias (dia, iniciada_em, iniciada_por) VALUES (v_dia, p_agora, NULL)
      ON CONFLICT (dia) DO NOTHING;
    ELSE
      RETURN 0;
    END IF;
  END IF;

  FOR v_lead IN
    SELECT l.id, l.empreendimento_id
      FROM public.leads l
     WHERE l.corretor_id IS NULL
       AND l.status = 'novo'::public.lead_status
       AND l.criado_em >= p_agora - interval '7 days'
       AND l.criado_em <= p_agora
     ORDER BY l.criado_em
     FOR UPDATE SKIP LOCKED
  LOOP
    -- Só quem tem foco no empreendimento recebe; sem empreendimento, fica com o admin.
    IF v_lead.empreendimento_id IS NULL THEN CONTINUE; END IF;

    SELECT c.corretor_id, c.ordem INTO v_corretor, v_ordem
      FROM public.roleta_chegadas c
      JOIN public.profiles p ON p.id = c.corretor_id
     WHERE c.dia = v_dia AND c.apto
       AND p.ativo AND p.cargo = 'corretor'::public.user_role AND p.status::text = 'aprovado'
       AND EXISTS (
             SELECT 1 FROM public.corretor_focos f
              WHERE f.corretor_id = c.corretor_id AND f.empreendimento_id = v_lead.empreendimento_id)
     -- Fila única: quem nunca recebeu hoje vem primeiro (na ordem de chegada); depois, quem recebeu
     -- há mais tempo. Quem recebe um lead desce para o fim; quem foi pulado por falta de foco mantém a vez.
     ORDER BY (SELECT max(l3.roleta_seq) FROM public.leads l3
                WHERE l3.roleta_dia = v_dia AND l3.roleta_corretor_id = c.corretor_id) NULLS FIRST,
              c.ordem
     LIMIT 1;

    IF v_corretor IS NULL THEN CONTINUE; END IF;

    UPDATE public.leads
       SET corretor_id = v_corretor, atribuido_em = p_agora, roleta_dia = v_dia,
           roleta_corretor_id = v_corretor, roleta_seq = nextval('public.roleta_entrega_seq')
     WHERE id = v_lead.id;

    INSERT INTO public.lead_atividades (lead_id, autor_id, tipo, descricao)
    VALUES (v_lead.id, NULL, 'observacao', 'Recebido pela roleta (nº ' || v_ordem || ' da lista de chegada).');

    v_total := v_total + 1;
    v_corretor := NULL;
  END LOOP;

  RETURN v_total;
END;
$func$;

REVOKE ALL ON FUNCTION public.roleta_distribuir(timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.roleta_distribuir(timestamptz) TO service_role;

COMMIT;
