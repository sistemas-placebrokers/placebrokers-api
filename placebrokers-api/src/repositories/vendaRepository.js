'use strict';

const { supabaseAdmin } = require('../config/supabase');
const { todasAsLinhas } = require('../utils/todasAsLinhas');

const SELECT = `
  *,
  corretor:profiles!corretor_id ( id, nome ),
  corretor_anterior:profiles!corretor_anterior_id ( id, nome ),
  cliente:clientes ( id, nome ),
  empreendimento:empreendimentos ( id, nome, cidade, uf )
`;

class VendaRepository {
  async listarTodas() {
    return todasAsLinhas(() => supabaseAdmin
      .from('vendas')
      .select(SELECT)
      .order('criado_em', { ascending: false })
      .order('id'));
  }

  async listarPorCorretor(corretorId) {
    const { data, error } = await supabaseAdmin
      .from('vendas')
      .select(SELECT)
      .eq('corretor_id', corretorId)
      .order('criado_em', { ascending: false });
    if (error) throw error;
    return data;
  }

  /** @param {string[]} corretorIds */
  async listarPorCorretores(corretorIds) {
    if (!corretorIds.length) return [];
    return todasAsLinhas(() => supabaseAdmin
      .from('vendas')
      .select(SELECT)
      .in('corretor_id', corretorIds)
      .order('criado_em', { ascending: false })
      .order('id'));
  }

  async buscarPorId(id) {
    const { data, error } = await supabaseAdmin.from('vendas').select(SELECT).eq('id', id).maybeSingle();
    if (error) throw error;
    return data;
  }

  async criar(dados) {
    const { data, error } = await supabaseAdmin.from('vendas').insert(dados).select(SELECT).single();
    if (error) throw error;
    return data;
  }

  /** Venda da base (função registrar_venda_da_base, numa transação no banco). @returns {Promise<string>} id da venda */
  async registrarDaBase({ gerenteId, corretorId, nome, telefone, empreendimentoId, valor, unidade, dataVenda }) {
    const { data, error } = await supabaseAdmin.rpc('registrar_venda_da_base', {
      p_gerente_id: gerenteId, p_corretor_id: corretorId, p_nome: nome, p_telefone: telefone,
      p_empreendimento_id: empreendimentoId, p_valor: valor, p_unidade: unidade, p_data_venda: dataVenda,
    });
    if (error) throw error;
    return data;
  }

  /** Vendas da base de clientes que estavam com este corretor, com o gerente que registrou. */
  async listarPerdidas(corretorId) {
    const { data, error } = await supabaseAdmin
      .from('vendas').select(SELECT).eq('corretor_anterior_id', corretorId).order('criado_em', { ascending: false });
    if (error) throw error;
    const vendas = data ?? [];
    const ids = [...new Set(vendas.map((v) => v.confirmado_por).filter(Boolean))];
    if (!ids.length) return vendas;
    const { data: gerentes, error: erroGerentes } = await supabaseAdmin.from('profiles').select('id, nome').in('id', ids);
    if (erroGerentes) throw erroGerentes;
    return vendas.map((v) => ({ ...v, gerente: gerentes.find((g) => g.id === v.confirmado_por) ?? null }));
  }

  async converterLeadDoCliente(clienteId) {
    if (!clienteId) return;
    const { data: cliente } = await supabaseAdmin.from('clientes').select('lead_id').eq('id', clienteId).maybeSingle();
    if (!cliente?.lead_id) return;
    await supabaseAdmin.from('leads').update({ status: 'convertido' }).eq('id', cliente.lead_id);
  }

  async atualizar(id, dados) {
    const { data, error } = await supabaseAdmin.from('vendas').update(dados).eq('id', id).select(SELECT).single();
    if (error) throw error;
    return data;
  }

  /** @param {string} id @returns {Promise<boolean>} */
  async excluir(id) {
    const { data, error } = await supabaseAdmin.from('vendas').delete().eq('id', id).select('id');
    if (error) throw error;
    return (data ?? []).length > 0;
  }
}

module.exports = { VendaRepository };