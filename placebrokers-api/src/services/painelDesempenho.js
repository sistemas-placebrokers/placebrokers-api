'use strict';

const { AppError } = require('../errors/AppError');

// Painel de desempenho por corretor e por equipe (Anexo I, item 15; caso de uso UC11).
// Regras de 21/12/2026: ranking por VGV; o corretor vê só os próprios números; o gerente vê só as equipes
// dele; o diretor vê as equipes da diretoria dele; o admin vê todas.
// Conversões são taxas do período: visitas realizadas ÷ leads recebidos e, dos clientes que
// visitaram, quantos compraram. Venda sem visita (a da base, por exemplo) conta em vendas e VGV, mas não nesta taxa:
// ela entra em "lead → venda", que é, dos leads recebidos no período, quantos já têm venda confirmada.

const MAX_DIAS = 366;
const DIA_MS = 24 * 60 * 60 * 1000;
const DATA_REGEX = /^\d{4}-\d{2}-\d{2}$/;
const UUID_REGEX = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

const hojeEmRecife = (agora) => agora.toLocaleDateString('en-CA', { timeZone: 'America/Recife' });

function somarDias(data, dias) {
  const d = new Date(`${data}T00:00:00Z`);
  d.setUTCDate(d.getUTCDate() + dias);
  return d.toISOString().slice(0, 10);
}

const dataValida = (data) => typeof data === 'string' && DATA_REGEX.test(data) && !Number.isNaN(Date.parse(`${data}T00:00:00Z`)) && somarDias(data, 0) === data;
const diasEntre = (de, ate) => Math.round((Date.parse(`${ate}T00:00:00Z`) - Date.parse(`${de}T00:00:00Z`)) / DIA_MS) + 1;

/** Dias de Recife (UTC-3, sem horário de verão) viram instantes: [início do primeiro dia, início do dia seguinte ao último). */
const janela = ({ de, ate }) => ({ de, ate, desde: new Date(`${de}T00:00:00-03:00`), antes: new Date(`${somarDias(ate, 1)}T00:00:00-03:00`) });

/** Período escolhido (padrão: últimos 30 dias) e o anterior, com o mesmo número de dias. */
function resolverPeriodo({ de, ate } = {}, agora = new Date()) {
  const fim = ate || hojeEmRecife(agora);
  const erros = {};
  if (!dataValida(fim)) erros.ate = 'Data final inválida (use AAAA-MM-DD).';
  const inicio = de || (erros.ate ? null : somarDias(fim, -29));
  if (de && !dataValida(inicio)) erros.de = 'Data inicial inválida (use AAAA-MM-DD).';
  if (!Object.keys(erros).length) {
    if (inicio > fim) erros.de = 'A data inicial vem depois da final.';
    else if (diasEntre(inicio, fim) > MAX_DIAS) erros.de = 'Período máximo de 366 dias.';
  }
  if (Object.keys(erros).length) throw new AppError('VALIDATION_ERROR', 'Filtros inválidos.', 400, erros);
  const dias = diasEntre(inicio, fim);
  const fimAnterior = somarDias(inicio, -1);
  return { atual: janela({ de: inicio, ate: fim }), anterior: janela({ de: somarDias(fimAnterior, -(dias - 1)), ate: fimAnterior }), dias };
}

function mediana(valores) {
  if (!valores.length) return null;
  const v = [...valores].sort((a, b) => a - b);
  const meio = Math.floor(v.length / 2);
  return v.length % 2 ? v[meio] : Math.round((v[meio - 1] + v[meio]) / 2);
}

const pct = (parte, total) => (total > 0 ? Math.round((parte / total) * 1000) / 10 : null);

/** Indicadores de um grupo de corretores numa janela. */
function indicadores(ids, dados, j) {
  const dentro = (iso) => {
    if (!iso) return false;
    const t = new Date(iso);
    return t >= j.desde && t < j.antes;
  };
  const leads = dados.leads.filter((l) => ids.has(l.corretor_id) && dentro(l.atribuido_em ?? l.criado_em));
  const aceites = dados.entregas.filter((e) => ids.has(e.corretor_id) && e.aceito_em && dentro(e.entregue_em));
  const visitas = dados.visitas.filter((a) => ids.has(a.corretor_id) && dentro(a.data_hora));
  const vendas = dados.vendas.filter((v) => ids.has(v.corretor_id) && dentro(v.confirmado_em ?? v.criado_em));
  const visitaram = new Set(visitas.map((a) => a.cliente_id).filter(Boolean));
  const compraram = new Set(vendas.map((v) => v.cliente_id).filter((id) => visitaram.has(id)));
  const tempos = aceites.map((e) => Math.max(0, Math.round((new Date(e.aceito_em) - new Date(e.entregue_em)) / 60000)));
  return {
    leadsRecebidos: leads.length,
    aceites: aceites.length,
    tempoAceiteMin: mediana(tempos),
    visitas: visitas.length,
    vendas: vendas.length,
    vgv: vendas.reduce((t, v) => t + Number(v.valor || 0), 0),
    conversaoLeadVisita: pct(visitas.length, leads.length),
    conversaoVisitaVenda: pct(compraram.size, visitaram.size),
    conversaoLeadVenda: pct(leads.filter((l) => l.comprou).length, leads.length),
  };
}

/** Ranking por VGV; empate: mais vendas, depois nome. */
const porVgv = (a, b) => b.atual.vgv - a.atual.vgv || b.atual.vendas - a.atual.vendas || a.nome.localeCompare(b.nome, 'pt-BR');

function posicoes(lista) {
  return lista.sort(porVgv).map((x, i) => ({ ...x, posicao: i + 1 }));
}

/**
 * @param {object} p
 * @param {{ id, nome, ativo, equipe_id }[]} p.membros corretores visíveis
 * @param {{ id, nome }[]} p.equipes equipes visíveis (vazio para o corretor: ele não vê números da equipe)
 * @param {{ leads, entregas, visitas, vendas }} p.dados linhas do período atual e do anterior
 * @param {ReturnType<typeof resolverPeriodo>} p.periodo
 */
function calcularPainel({ membros, equipes, dados, periodo }) {
  const nomeEquipe = new Map(equipes.map((e) => [e.id, e.nome]));
  const bloco = (ids) => ({ atual: indicadores(ids, dados, periodo.atual), anterior: indicadores(ids, dados, periodo.anterior) });

  const corretores = posicoes(membros.map((m) => ({
    id: m.id,
    nome: m.nome,
    ativo: m.ativo !== false,
    equipe: m.equipe_id && nomeEquipe.has(m.equipe_id) ? { id: m.equipe_id, nome: nomeEquipe.get(m.equipe_id) } : null,
    ...bloco(new Set([m.id])),
  })));

  const listaEquipes = posicoes(equipes.map((e) => {
    const ids = new Set(membros.filter((m) => m.equipe_id === e.id).map((m) => m.id));
    return { id: e.id, nome: e.nome, corretores: ids.size, ...bloco(ids) };
  }));

  return {
    periodo: { de: periodo.atual.de, ate: periodo.atual.ate, dias: periodo.dias },
    anterior: { de: periodo.anterior.de, ate: periodo.anterior.ate },
    total: bloco(new Set(membros.map((m) => m.id))),
    equipes: listaEquipes,
    corretores,
  };
}

class PainelDesempenhoService {
  /**
   * @param {object} deps
   * @param {{ listar, listarTimes, listarTimesDoGerente, listarTimesPorDiretoria, listarMembrosPorEquipes, buscarPorId }} deps.equipeRepository
   * @param {{ carregarPainel: Function }} deps.desempenhoRepository
   * @param {() => Date} [deps.relogio]
   */
  constructor({ equipeRepository, desempenhoRepository, relogio = () => new Date() }) {
    this.equipes = equipeRepository;
    this.repo = desempenhoRepository;
    this.relogio = relogio;
  }

  /** Equipes e corretores que o usuário pode ver. O corretor só vê a si mesmo, sem números da equipe. */
  async escopo(usuario) {
    const aprovadosCorretores = (lista) => lista.filter((m) => m.cargo === 'corretor' && m.status === 'aprovado');
    switch (usuario?.cargo) {
      case 'admin': {
        const [equipes, corretores] = await Promise.all([
          this.equipes.listarTimes(),
          this.equipes.listar({ status: 'aprovado', cargo: 'corretor' }),
        ]);
        return { equipes, membros: aprovadosCorretores(corretores) };
      }
      case 'diretor': {
        if (!usuario.diretoria_id) throw new AppError('FORBIDDEN', 'Sua conta ainda não tem diretoria. Peça ao administrador para vincular.', 403);
        const equipes = await this.equipes.listarTimesPorDiretoria(usuario.diretoria_id);
        const membros = await this.equipes.listarMembrosPorEquipes(equipes.map((e) => e.id));
        return { equipes, membros: aprovadosCorretores(membros) };
      }
      case 'gerente': {
        const equipes = await this.equipes.listarTimesDoGerente(usuario.id);
        const membros = await this.equipes.listarMembrosPorEquipes(equipes.map((e) => e.id));
        return { equipes, membros: aprovadosCorretores(membros) };
      }
      case 'corretor': {
        const eu = await this.equipes.buscarPorId(usuario.id);
        return { equipes: [], membros: eu ? [{ ...eu, equipe_id: null }] : [] };
      }
      default:
        throw new AppError('FORBIDDEN', 'Acesso negado.', 403);
    }
  }

  /**
   * @param {{ id: string, cargo: string, diretoria_id?: string }} usuario
   * @param {{ de?: string, ate?: string, equipeId?: string, corretorId?: string }} filtros
   */
  async painel(usuario, filtros = {}) {
    const { equipeId, corretorId } = filtros;
    if (equipeId && !UUID_REGEX.test(equipeId)) throw new AppError('VALIDATION_ERROR', 'Filtros inválidos.', 400, { equipeId: 'Equipe inválida.' });
    if (corretorId && !UUID_REGEX.test(corretorId)) throw new AppError('VALIDATION_ERROR', 'Filtros inválidos.', 400, { corretorId: 'Corretor inválido.' });
    const periodo = resolverPeriodo(filtros, this.relogio());

    let { equipes, membros } = await this.escopo(usuario);
    if (equipeId) {
      if (!equipes.some((e) => e.id === equipeId)) throw new AppError('FORBIDDEN', 'Você não tem acesso a essa equipe.', 403);
      equipes = equipes.filter((e) => e.id === equipeId);
      membros = membros.filter((m) => m.equipe_id === equipeId);
    }
    if (corretorId) {
      if (!membros.some((m) => m.id === corretorId)) throw new AppError('FORBIDDEN', 'Você não tem acesso a esse corretor.', 403);
      membros = membros.filter((m) => m.id === corretorId);
      equipes = equipes.filter((e) => membros.some((m) => m.equipe_id === e.id));
    }

    const dados = await this.repo.carregarPainel(membros.map((m) => m.id), periodo.anterior.desde.toISOString(), periodo.atual.antes.toISOString());
    return calcularPainel({ membros, equipes, dados, periodo });
  }
}

module.exports = { PainelDesempenhoService, calcularPainel, resolverPeriodo, indicadores };
