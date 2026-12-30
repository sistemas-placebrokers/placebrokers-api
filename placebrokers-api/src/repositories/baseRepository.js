'use strict';

const { supabaseAdmin } = require('../config/supabase');

class BaseRepository {
  /** @returns {Promise<{ id: string|null, leads: object[] }>} função gerar_base, numa transação no banco */
  async gerar({ usuarioId, corretorIds, campanha, empreendimentoId, segmento, de, ate }) {
    const { data, error } = await supabaseAdmin.rpc('gerar_base', {
      p_usuario_id: usuarioId,
      p_corretores: corretorIds,
      p_campanha: campanha,
      p_empreendimento_id: empreendimentoId,
      p_segmento: segmento,
      p_de: de,
      p_ate: ate,
    });
    if (error) throw error;
    return data;
  }

  async listarGeradasPor(usuarioIds) {
    const { data, error } = await supabaseAdmin
      .from('bases')
      .select('id, campanha, segmento, de, ate, total, gerada_em, empreendimento:empreendimentos ( nome ), autor:profiles ( nome )')
      .in('gerada_por', usuarioIds)
      .order('gerada_em', { ascending: false })
      .limit(100);
    if (error) throw error;
    return data;
  }
}

module.exports = { BaseRepository };
