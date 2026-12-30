'use strict';

const { AppError } = require('../errors/AppError');
const { relogioLocal } = require('./roletaService');
const { toPublicLead } = require('./leadService');

const RECUSAS = {
  ja_foi: 'Esse lead já foi pego.',
  era_seu: 'Esse lead já esteve com você. Agora só outro corretor pode pegar.',
  limite: 'Você já pegou o máximo de leads do painel por hoje.',
};

const toPublicLimites = (r) => ({ dia: r.painel_limite_dia, corretor: r.painel_limite_corretor });

/** Painel de leads parados (UC06 e UC07): 72 horas sem movimentação e o lead fica disponível para todos. */
class PainelLeadsService {
  /** @param {{ painelRepository: object, leadRepository: object, equipeRepository?: object, relogio?: () => Date }} deps */
  constructor({ painelRepository, leadRepository, equipeRepository = null, relogio = () => new Date() }) {
    this.painelRepository = painelRepository;
    this.leadRepository = leadRepository;
    this.equipeRepository = equipeRepository;
    this.relogio = relogio;
  }

  /** Corretores das equipes do gerente (id → nome), para mostrar no painel com quem estava o lead que saiu delas. */
  async _corretoresDoGerente(gerenteId) {
    const equipes = await this.equipeRepository.listarTimesDoGerente(gerenteId);
    return new Map((await this.equipeRepository.listarMembrosPorEquipes(equipes.map((e) => e.id))).map((m) => [m.id, m.nome]));
  }

  /** Sem nome nem contato do cliente. O corretor não vê o que já esteve com ele: só outro pode pegar. O gerente só acompanha. */
  async listar(usuario) {
    const ehCorretor = usuario.cargo === 'corretor';
    const { dia } = relogioLocal(this.relogio());
    const [rows, limites, feriados, pegosHoje, daEquipe] = await Promise.all([
      this.painelRepository.listar(),
      this.painelRepository.limites(),
      this.painelRepository.proximosFeriados(dia),
      ehCorretor ? this.painelRepository.pegosDesde(usuario.id, `${dia}T00:00:00-03:00`) : null,
      usuario.cargo === 'gerente' ? this._corretoresDoGerente(usuario.id) : null,
    ]);
    const jaFoiDele = (row) => row.publicacoes.some((p) => p.corretor_anterior_id === usuario.id) || (row.nao_volta_para ?? []).includes(usuario.id);
    const leads = rows.filter((row) => !ehCorretor || !jaFoiDele(row)).map((row) => {
      const atual = row.publicacoes.reduce((a, b) => (new Date(b.publicado_em) > new Date(a.publicado_em) ? b : a));
      const e = row.empreendimento;
      return {
        id: row.id,
        empreendimento: e ? { id: e.id, nome: e.nome, bairro: e.bairro, cidade: e.cidade, uf: e.uf } : null,
        paradoDesde: atual.parado_desde,
        publicadoEm: atual.publicado_em,
        ...(daEquipe ? { daEquipe: daEquipe.has(atual.corretor_anterior_id), estavaCom: daEquipe.get(atual.corretor_anterior_id) ?? null } : {}),
      };
    });
    leads.sort((a, b) => new Date(a.paradoDesde) - new Date(b.paradoDesde));
    return { leads, limites: toPublicLimites(limites), feriados, ...(ehCorretor ? { pegosHoje } : {}) };
  }

  /** O primeiro que toca fica com o lead: o contato aparece e a contagem recomeça. */
  async pegar(id, usuario) {
    const resultado = await this.painelRepository.pegar(id, usuario.id);
    if (RECUSAS[resultado]) throw new AppError('CONFLICT', RECUSAS[resultado], 409);
    return toPublicLead(await this.leadRepository.buscarPorId(id));
  }

  async salvarLimites({ dia, corretor } = {}) {
    const erros = {};
    if (!Number.isInteger(dia) || dia < 1 || dia > 500) erros.dia = 'Use um número de 1 a 500.';
    if (!Number.isInteger(corretor) || corretor < 1 || corretor > 50) erros.corretor = 'Use um número de 1 a 50.';
    if (Object.keys(erros).length) throw new AppError('VALIDATION_ERROR', 'Verifique os campos destacados.', 400, erros);
    return toPublicLimites(await this.painelRepository.salvarLimites({ dia, corretor }));
  }
}

module.exports = { PainelLeadsService };
