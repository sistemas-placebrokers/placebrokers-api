'use strict';

const { supabaseAdmin } = require('../config/supabase');
const { RoletaRepository } = require('./roletaRepository');

const CAMPOS_AVISO = 'id, nome, telefone, email, mensagem, origem, status, corretor_id, atribuido_em, aceite_ate, empreendimento:empreendimentos(nome), corretor:profiles!leads_corretor_id_fkey(nome, email, aviso_lead_email, ativo)';

class NotificacaoRepository {
  /** Web Push: { endpoint, p256dh, auth }. App (Expo): { endpoint: token do Expo, tipo: 'expo' }. */
  async salvarInscricao(usuarioId, { endpoint, p256dh = null, auth = null, tipo = 'web' }) {
    const { error } = await supabaseAdmin
      .from('push_inscricoes')
      .upsert({ usuario_id: usuarioId, endpoint, p256dh, auth, tipo }, { onConflict: 'endpoint' });
    if (error) throw error;
  }

  async removerInscricao(usuarioId, endpoint) {
    const { error } = await supabaseAdmin.from('push_inscricoes').delete().eq('usuario_id', usuarioId).eq('endpoint', endpoint);
    if (error) throw error;
  }

  /** Inscrição que o serviço de push diz não existir mais (celular trocado, permissão retirada). */
  async removerPorEndpoint(endpoint) {
    const { error } = await supabaseAdmin.from('push_inscricoes').delete().eq('endpoint', endpoint);
    if (error) throw error;
  }

  async inscricoesDe(usuarioId) {
    const { data, error } = await supabaseAdmin.from('push_inscricoes').select('endpoint, p256dh, auth, tipo').eq('usuario_id', usuarioId);
    if (error) throw error;
    return data ?? [];
  }

  async marcarEnvio(endpoint) {
    await supabaseAdmin.from('push_inscricoes').update({ ultimo_envio_em: new Date().toISOString() }).eq('endpoint', endpoint);
  }

  /**
   * Leads que chegaram a um corretor (roleta ou repasse) e ainda não geraram aviso.
   * Vale qualquer status menos "perdido": o lead pode ser convertido ou entrar em atendimento
   * segundos depois da atribuição, antes da verificação (a cada 30 s) passar por ele.
   */
  async leadsParaAvisar(desdeIso) {
    const { data, error } = await supabaseAdmin
      .from('leads')
      .select(CAMPOS_AVISO)
      .is('notificado_em', null)
      .not('corretor_id', 'is', null)
      .neq('status', 'perdido')
      .gte('atribuido_em', desdeIso)
      .order('atribuido_em', { ascending: true })
      .limit(50);
    if (error) throw error;
    return data ?? [];
  }

  /** Um lead com os dados do aviso (cliente que voltou pelo site). */
  async leadParaAviso(leadId) {
    const { data, error } = await supabaseAdmin.from('leads').select(CAMPOS_AVISO).eq('id', leadId).maybeSingle();
    if (error) throw error;
    return data ?? null;
  }

  /**
   * Marca o lead como avisado e devolve o horário gravado (ou null se outro processo já marcou).
   * O horário serve para desfazer a reserva com liberarAviso se o aviso não chegar.
   */
  async reservarAviso(leadId) {
    const quando = new Date().toISOString();
    const { data, error } = await supabaseAdmin
      .from('leads')
      .update({ notificado_em: quando })
      .eq('id', leadId)
      .is('notificado_em', null)
      .select('id');
    if (error) throw error;
    return (data ?? []).length > 0 ? quando : null;
  }

  /** Desfaz a reserva, só se ela ainda for a mesma (não apaga o aviso de um repasse que veio depois). */
  async liberarAviso(leadId, reservadoEm) {
    const { error } = await supabaseAdmin
      .from('leads')
      .update({ notificado_em: null })
      .eq('id', leadId)
      .eq('notificado_em', reservadoEm);
    if (error) throw error;
  }

  /**
   * Leads que ficaram com o responsável da diretoria (nenhum corretor dela com foco no dia) e ainda não geraram aviso.
   * Os de corretor desativado têm roleta_equipe_id e já são avisados na desativação.
   */
  async leadsComResponsavelParaAvisar() {
    const { data, error } = await supabaseAdmin
      .from('leads')
      .select('id, responsavel:profiles!leads_aguardando_gerente_id_fkey(id, cargo)')
      .not('aguardando_gerente_id', 'is', null)
      .is('corretor_id', null)
      .is('roleta_equipe_id', null)
      .is('notificado_em', null)
      .eq('status', 'novo')
      .limit(50);
    if (error) throw error;
    return data ?? [];
  }

  /** Nome do feriado do dia, ou null. */
  async feriado(dia) {
    return new RoletaRepository().feriado(dia);
  }

  /**
   * Marca como avisados os leads que esperam corretor na roleta (os mesmos 7 dias dela) e devolve quantos são.
   * Tudo num update só: se a roleta entregar o lead neste instante, ele não é marcado e o corretor é avisado.
   */
  async reservarLeadsSemCorretor(limite) {
    const { data, error } = await supabaseAdmin
      .from('leads')
      .update({ notificado_em: new Date().toISOString() })
      .is('corretor_id', null)
      .is('aguardando_gerente_id', null)
      .is('notificado_em', null)
      .eq('status', 'novo')
      .gte('roleta_desde', new Date(limite.getTime() - 7 * 24 * 60 * 60 * 1000).toISOString())
      .lte('roleta_desde', limite.toISOString())
      .select('id');
    if (error) throw error;
    return (data ?? []).length;
  }

  async adminsAtivos() {
    const { data, error } = await supabaseAdmin.from('profiles').select('id').eq('cargo', 'admin').eq('ativo', true);
    if (error) throw error;
    return (data ?? []).map((p) => p.id);
  }

  /** Entregas da roleta que venceram sem aceite e cujo gerente ainda não foi avisado. */
  async entregasVencidasParaAvisar(desdeIso) {
    const { data, error } = await supabaseAdmin
      .from('roleta_entregas')
      .select('id, lead_id, corretor_id, venceu_em, corretor:profiles!roleta_entregas_corretor_id_fkey(nome, equipe_id), lead:leads!roleta_entregas_lead_id_fkey(empreendimento:empreendimentos(nome))')
      .not('venceu_em', 'is', null)
      .is('gerente_avisado_em', null)
      .gte('venceu_em', desdeIso)
      .order('venceu_em', { ascending: true })
      .limit(50);
    if (error) throw error;
    return data ?? [];
  }

  /** Marca o aviso ao gerente (uma vez por entrega). Devolve false se outro processo já marcou. */
  async reservarAvisoVencido(entregaId) {
    const { data, error } = await supabaseAdmin
      .from('roleta_entregas')
      .update({ gerente_avisado_em: new Date().toISOString() })
      .eq('id', entregaId)
      .is('gerente_avisado_em', null)
      .select('id');
    if (error) throw error;
    return (data ?? []).length > 0;
  }

  /** Leads que completaram 48 horas sem movimentação. O banco marca e devolve cada um uma vez por contagem. */
  async leadsParadosParaAvisar() {
    const { data, error } = await supabaseAdmin.rpc('painel_avisar_parados');
    if (error) throw error;
    return data ?? [];
  }

  /** Marca o lote recém-publicado no painel como avisado e devolve quantos leads saíram (0 se outro processo já avisou). */
  async reservarAvisoPainel(desdeIso) {
    const { data, error } = await supabaseAdmin
      .from('painel_publicacoes')
      .update({ avisado_em: new Date().toISOString() })
      .is('avisado_em', null)
      .gte('publicado_em', desdeIso)
      .select('id');
    if (error) throw error;
    return (data ?? []).length;
  }

  async corretoresAtivos() {
    const { data, error } = await supabaseAdmin
      .from('profiles').select('id').eq('cargo', 'corretor').eq('status', 'aprovado').eq('ativo', true);
    if (error) throw error;
    return (data ?? []).map((p) => p.id);
  }

  /** Gerente da equipe (ou null). */
  async gerenteDaEquipe(equipeId) {
    if (!equipeId) return null;
    const { data, error } = await supabaseAdmin.from('equipes').select('gerente_id').eq('id', equipeId).maybeSingle();
    if (error) throw error;
    return data?.gerente_id ?? null;
  }
}

module.exports = { NotificacaoRepository };
