'use strict';

const { supabaseAdmin } = require('../config/supabase');

/** Painel de leads parados (regras no banco: migração 20261222_lead_parado_painel.sql). */
class PainelLeadsRepository {
  /** Leads no painel, sem nome nem contato do cliente (LGPD): quem não pegou o lead não recebe esses dados. */
  async listar() {
    const { data, error } = await supabaseAdmin
      .from('leads')
      .select('id, nao_volta_para, empreendimento:empreendimentos ( id, nome, bairro, cidade, uf ), publicacoes:painel_publicacoes ( corretor_anterior_id, parado_desde, publicado_em )')
      .not('no_painel_desde', 'is', null);
    if (error) throw error;
    return data ?? [];
  }

  /** @returns {Promise<'pego'|'ja_foi'|'era_seu'|'limite'>} */
  async pegar(leadId, corretorId) {
    const { data, error } = await supabaseAdmin.rpc('painel_pegar', { p_lead_id: leadId, p_corretor_id: corretorId });
    if (error) throw error;
    return data;
  }

  /** Quantos leads do painel o corretor pegou desde o começo do dia. */
  async pegosDesde(corretorId, desdeIso) {
    const { count, error } = await supabaseAdmin
      .from('painel_publicacoes')
      .select('id', { count: 'exact', head: true })
      .eq('pego_por', corretorId)
      .gte('pego_em', desdeIso);
    if (error) throw error;
    return count ?? 0;
  }

  /** Próximos feriados (AAAA-MM-DD): neles o painel não publica. */
  async proximosFeriados(dia) {
    const { data, error } = await supabaseAdmin.from('feriados').select('dia').gte('dia', dia).order('dia', { ascending: true }).limit(5);
    if (error) throw error;
    return (data ?? []).map((f) => f.dia);
  }

  async limites() {
    const { data, error } = await supabaseAdmin.from('roleta_regras').select('painel_limite_dia, painel_limite_corretor').eq('id', true).single();
    if (error) throw error;
    return data;
  }

  async salvarLimites({ dia, corretor }) {
    const { data, error } = await supabaseAdmin
      .from('roleta_regras')
      .update({ painel_limite_dia: dia, painel_limite_corretor: corretor, atualizado_em: new Date().toISOString() })
      .eq('id', true)
      .select('painel_limite_dia, painel_limite_corretor')
      .single();
    if (error) throw error;
    return data;
  }
}

module.exports = { PainelLeadsRepository };
