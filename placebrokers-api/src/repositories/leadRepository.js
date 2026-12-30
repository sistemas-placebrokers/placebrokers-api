'use strict';

const { supabaseAdmin } = require('../config/supabase');
const { todasAsLinhas } = require('../utils/todasAsLinhas');

const LEAD_SELECT = `
  id,
  nome,
  email,
  telefone,
  origem,
  mensagem,
  status,
  criado_em,
  atribuido_em,
  atendido_antes,
  aceite_ate,
  aguardando_gerente_id,
  movimentado_em,
  parado_avisado_em,
  painel_a_partir_de,
  no_painel_desde,
  saida_motivo,
  saida_em,
  saida_por,
  tentativas,
  etapas,
  etapa_conversas,
  segmento,
  empreendimento:empreendimentos ( id, nome, bairro, cidade, uf ),
  corretor:profiles!leads_corretor_id_fkey ( id, nome ),
  visitas:agendamentos!agendamentos_lead_origem_id_fkey ( data_hora, status, tipo ),
  carteira:clientes!clientes_lead_id_fkey ( visitas:agendamentos!agendamentos_cliente_id_fkey ( data_hora, status, tipo ) )
`;

class LeadRepository {
  /** @returns {Promise<object[]>} */
  async listar() {
    return todasAsLinhas(() => supabaseAdmin
      .from('leads')
      .select(LEAD_SELECT)
      .order('criado_em', { ascending: false })
      .order('id'));
  }

  // Evita trazer leads de outras equipes para memoria do servidor.
  async listarPorCorretores(corretorIds) {
    if (!corretorIds.length) return [];
    return todasAsLinhas(() => supabaseAdmin
      .from('leads')
      .select(LEAD_SELECT)
      .in('corretor_id', corretorIds)
      .order('criado_em', { ascending: false })
      .order('id'));
  }

  /** Leads de corretor desativado que ficaram com o gerente para distribuir (ninguém da equipe tinha foco). */
  async listarAguardandoGerente(gerenteId) {
    const { data, error } = await supabaseAdmin
      .from('leads')
      .select(LEAD_SELECT)
      .eq('aguardando_gerente_id', gerenteId)
      .is('corretor_id', null)
      .order('criado_em', { ascending: false });
    if (error) throw error;
    return data ?? [];
  }

  async listarPorCorretor(corretorId) {
     const { data, error } = await supabaseAdmin
       .from('leads')
       .select(LEAD_SELECT)
       .eq('corretor_id', corretorId)
       // Encerrado some para o corretor. O gerente continua vendo (listarPorCorretores).
       .neq('status', 'perdido')
       .order('criado_em', { ascending: false });
     if (error) throw error;
     return data;
   }
   
  /** @param {string} id @returns {Promise<object|null>} */
  async buscarPorId(id) {
    const { data, error } = await supabaseAdmin.from('leads').select(LEAD_SELECT).eq('id', id).maybeSingle();
    if (error) throw error;
    return data;
  }

  /** @param {string} id @param {string} status @returns {Promise<object|null>} */
  async atualizarStatus(id, status) {
    const { data, error } = await supabaseAdmin
      .from('leads')
      // Lead que sai de "novo" não espera mais aceite da roleta.
      .update(status === 'novo' ? { status } : { status, aceite_ate: null })
      .eq('id', id)
      .select(LEAD_SELECT)
      .maybeSingle();
    if (error) throw error;
    return data;
  }

  /** Anota no histórico do lead algo que não é atendimento (ex.: repasse). */
  async anotarNoHistorico(leadId, autorId, descricao) {
    const { error } = await supabaseAdmin
      .from('lead_atividades')
      .insert({ lead_id: leadId, autor_id: autorId, tipo: 'observacao', descricao });
    if (error) throw error;
  }

  /** Saída do lead, marcada pelo gerente ou pelo corretor dele (função marcar_saida_do_lead, numa transação no banco). */
  async marcarSaida(id, gerenteId, motivo) {
    const { error } = await supabaseAdmin.rpc('marcar_saida_do_lead', { p_lead_id: id, p_gerente_id: gerenteId, p_motivo: motivo });
    if (error) throw error;
  }

  /** @param {string} id @param {string|null} corretorId @param {string} [desde] @returns {Promise<object|null>} */
  async atribuirCorretor(id, corretorId, desde = new Date().toISOString()) {
    const { data, error } = await supabaseAdmin
      .from('leads')
      // Repasse reinicia o relógio do atendimento para o novo corretor e libera um novo aviso
      // (notificado_em nulo), senão quem recebe o lead repassado nunca é avisado.
      .update({ corretor_id: corretorId, atribuido_em: corretorId ? desde : null, notificado_em: null, aceite_ate: null, aguardando_gerente_id: null })
      .eq('id', id)
      .select(LEAD_SELECT)
      .maybeSingle();
    if (error) throw error;
    return data;
  }

  /**
   * Corretor aceita o lead da roleta (função aceitar_lead, numa transação no banco).
   * @returns {Promise<'aceito'|'ja_liberado'|'nao_e_seu'>}
   */
  async aceitar(id, corretorId) {
    const { data, error } = await supabaseAdmin.rpc('aceitar_lead', { p_lead_id: id, p_corretor_id: corretorId });
    if (error) throw error;
    return data;
  }

  /**
   * Lead vindo do site: se o e-mail ou o telefone já existir, registra o contato no lead
   * existente (numa transação no banco) em vez de criar outro.
   * @param {{ nome: string, email: string|null, telefone: string, empreendimentoId: string|null, mensagem: string|null, segmento: string|null }} dados
   * @returns {Promise<{ leadId: string, repetido: boolean }>}
   */
  async registrarDoSite({ nome, email, telefone, empreendimentoId, mensagem, segmento }) {
    const { data, error } = await supabaseAdmin.rpc('registrar_lead_site', {
      p_nome: nome,
      p_email: email,
      p_telefone: telefone,
      p_empreendimento_id: empreendimentoId ?? null,
      p_mensagem: mensagem ?? null,
      p_segmento: segmento ?? null,
    });
    if (error) throw error;
    const linha = Array.isArray(data) ? data[0] : data;
    return { leadId: linha?.lead_id, repetido: Boolean(linha?.repetido) };
  }

  /**
   * @param {{ nome: string, email: string, telefone: string, empreendimentoId: string|null, mensagem: string|null, origem: string }} dados
   * @returns {Promise<object>}
   */
  async criar({ nome, email, telefone, empreendimentoId, mensagem, origem }) {
    const { data, error } = await supabaseAdmin
      .from('leads')
      .insert({
        nome,
        email,
        telefone,
        empreendimento_id: empreendimentoId ?? null,
        mensagem: mensagem ?? null,
        origem,
        status: 'novo',
      })
      .select(LEAD_SELECT)
      .single();
    if (error) throw error;
    return data;
  }

  /** Lead captado pelo próprio corretor (indicação, plantão): já nasce na carteira dele. */
  async criarDoCorretor({ nome, email, telefone, empreendimentoId, mensagem, corretorId }) {
    const { data, error } = await supabaseAdmin
      .from('leads')
      .insert({
        nome,
        email,
        telefone,
        empreendimento_id: empreendimentoId ?? null,
        mensagem: mensagem ?? null,
        origem: 'corretor',
        status: 'novo',
        corretor_id: corretorId,
        atribuido_em: new Date().toISOString(),
      })
      .select(LEAD_SELECT)
      .single();
    if (error) throw error;
    return data;
  }

  /** Atualiza os dados de contato do lead. */
  async atualizarDados(id, { nome, email, telefone, mensagem, empreendimentoId }) {
    const campos = {};
    if (nome !== undefined) campos.nome = nome;
    if (email !== undefined) campos.email = email;
    if (telefone !== undefined) campos.telefone = telefone;
    if (mensagem !== undefined) campos.mensagem = mensagem;
    if (empreendimentoId !== undefined) campos.empreendimento_id = empreendimentoId;
    const { data, error } = await supabaseAdmin
      .from('leads').update(campos).eq('id', id).select(LEAD_SELECT).maybeSingle();
    if (error) throw error;
    return data;
  }

  /** Cliente, agendamento ou venda ligados ao lead (barram a exclusão). */
  async contarVinculos(id) {
    const contar = (tabela, coluna) =>
      supabaseAdmin.from(tabela).select('id', { count: 'exact', head: true }).eq(coluna, id);
    const respostas = await Promise.all([
      contar('clientes', 'lead_id'),
      contar('agendamentos', 'lead_id'),
      contar('agendamentos', 'lead_origem_id'),
    ]);
    const erro = respostas.find((r) => r.error);
    if (erro) throw erro.error;
    const [clientes, agLead, agOrigem] = respostas.map((r) => r.count ?? 0);
    return { clientes, agendamentos: agLead + agOrigem };
  }

  /** @param {string} id @returns {Promise<boolean>} */
  async excluir(id) {
    const { data, error } = await supabaseAdmin.from('leads').delete().eq('id', id).select('id');
    if (error) throw error;
    return (data ?? []).length > 0;
  }

  /** O número já saiu de algum lead como "número errado"? (a frase é a de marcar_saida_do_lead, no banco) */
  async foiNumeroErrado(telefone) {
    const { data, error } = await supabaseAdmin
      .from('lead_atividades').select('id').eq('descricao', `Saída do lead: número errado (${telefone}).`).limit(1);
    if (error) throw error;
    return (data ?? []).length > 0;
  }

  /** Primeiro lead com o mesmo telefone ou o mesmo e-mail (consultas separadas, sem montar filtro em texto). */
  async buscarPorContato({ email, telefone } = {}) {
    for (const [coluna, valor] of [['telefone', telefone], ['email', email]]) {
      if (!valor) continue;
      const { data, error } = await supabaseAdmin.from('leads').select('id').eq(coluna, valor).limit(1);
      if (error) throw error;
      if (data?.length) return data[0];
    }
    return null;
  }
}

module.exports = { LeadRepository };
