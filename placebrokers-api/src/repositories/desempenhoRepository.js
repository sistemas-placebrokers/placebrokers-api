'use strict';

const { supabaseAdmin } = require('../config/supabase');
const { todasAsLinhas } = require('../utils/todasAsLinhas');

/** Dados brutos para o painel de atendimento da equipe (só dos corretores informados). */
class DesempenhoRepository {
  async carregar(corretorIds, desdeIso) {
    if (!corretorIds.length) return { leads: [], atividades: [], agendamentos: [], vendas: [] };

    const [leads, agendamentos, vendas] = await Promise.all([
      supabaseAdmin
        .from('leads')
        .select('id, nome, status, origem, criado_em, atribuido_em, corretor_id, empreendimento:empreendimentos(nome)')
        .in('corretor_id', corretorIds)
        .or(`status.eq.novo,criado_em.gte.${desdeIso},atribuido_em.gte.${desdeIso}`),
      supabaseAdmin.from('agendamentos').select('corretor_id, tipo, status, criado_em').in('corretor_id', corretorIds).gte('criado_em', desdeIso),
      supabaseAdmin.from('vendas').select('corretor_id, status, valor, criado_em').in('corretor_id', corretorIds).gte('criado_em', desdeIso),
    ]);
    for (const r of [leads, agendamentos, vendas]) if (r.error) throw r.error;

    const ids = (leads.data ?? []).map((l) => l.id);
    let atividades = [];
    // Em lotes, para não estourar o tamanho da URL quando a equipe tem muitos leads.
    for (let i = 0; i < ids.length; i += 200) {
      const { data, error } = await supabaseAdmin
        .from('lead_atividades')
        .select('lead_id, tipo, criado_em')
        .in('lead_id', ids.slice(i, i + 200))
        .in('tipo', ['ligacao', 'whatsapp']);
      if (error) throw error;
      atividades = atividades.concat(data ?? []);
    }

    return { leads: leads.data ?? [], atividades, agendamentos: agendamentos.data ?? [], vendas: vendas.data ?? [] };
  }

  /**
   * Linhas do painel de desempenho entre desdeIso (incluso) e anteIso (excluso): leads recebidos, entregas
   * da roleta aceitas, visitas realizadas e vendas confirmadas. O corte fino por período é feito no service.
   */
  async carregarPainel(corretorIds, desdeIso, anteIso) {
    if (!corretorIds.length) return { leads: [], entregas: [], visitas: [], vendas: [] };
    const [leads, entregas, visitas, vendas] = await Promise.all([
      todasAsLinhas(() => supabaseAdmin
        .from('leads')
        .select('id, corretor_id, criado_em, atribuido_em, clientes!clientes_lead_id_fkey ( vendas!vendas_cliente_id_fkey ( status ) )')
        .in('corretor_id', corretorIds)
        .or(`and(atribuido_em.gte.${desdeIso},atribuido_em.lt.${anteIso}),and(atribuido_em.is.null,criado_em.gte.${desdeIso},criado_em.lt.${anteIso})`)
        .order('id')),
      todasAsLinhas(() => supabaseAdmin
        .from('roleta_entregas')
        .select('corretor_id, entregue_em, aceito_em')
        .in('corretor_id', corretorIds)
        .not('aceito_em', 'is', null)
        .gte('entregue_em', desdeIso)
        .lt('entregue_em', anteIso)
        .order('id')),
      todasAsLinhas(() => supabaseAdmin
        .from('agendamentos')
        .select('corretor_id, cliente_id, data_hora')
        .in('corretor_id', corretorIds)
        .eq('tipo', 'visita_imovel')
        .eq('status', 'realizado')
        .gte('data_hora', desdeIso)
        .lt('data_hora', anteIso)
        .order('id')),
      todasAsLinhas(() => supabaseAdmin
        .from('vendas')
        .select('corretor_id, cliente_id, valor, criado_em, confirmado_em')
        .in('corretor_id', corretorIds)
        .eq('status', 'confirmada')
        .or(`and(confirmado_em.gte.${desdeIso},confirmado_em.lt.${anteIso}),and(confirmado_em.is.null,criado_em.gte.${desdeIso},criado_em.lt.${anteIso})`)
        .order('id')),
    ]);
    const comprou = (l) => (l.clientes ?? []).some((c) => (c.vendas ?? []).some((v) => v.status === 'confirmada'));
    return { leads: leads.map(({ clientes, ...l }) => ({ ...l, comprou: comprou({ clientes }) })), entregas, visitas, vendas };
  }
}

module.exports = { DesempenhoRepository };
