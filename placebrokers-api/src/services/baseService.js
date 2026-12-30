'use strict';

const { AppError } = require('../errors/AppError');

const SEGMENTOS = ['mcmv', 'medio_padrao', 'alto_padrao', 'litoral'];
const dataValida = (v) => /^\d{4}-\d{2}-\d{2}$/.test(v ?? '') && new Date(`${v}T00:00:00Z`).toISOString().slice(0, 10) === v;

/** Base para campanha: lista de leads que o diretor (diretoria) ou o gerente (equipe) imprime. */
class BaseService {
  /** @param {{ baseRepository, equipeRepository }} deps */
  constructor({ baseRepository, equipeRepository }) {
    this.bases = baseRepository;
    this.equipes = equipeRepository;
  }

  /** @private equipes do gerente ou da diretoria do diretor */
  async _times(usuario) {
    if (usuario.cargo === 'gerente') return this.equipes.listarTimesDoGerente(usuario.id);
    return usuario.diretoria_id ? this.equipes.listarTimesPorDiretoria(usuario.diretoria_id) : [];
  }

  async gerar({ campanha, empreendimentoId, segmento, de, ate }, usuario) {
    const nome = typeof campanha === 'string' ? campanha.trim() : '';
    const erros = {};
    if (!nome || nome.length > 80) erros.campanha = 'Informe o nome da campanha, com até 80 caracteres.';
    if (Boolean(empreendimentoId) === Boolean(segmento) || (segmento && !SEGMENTOS.includes(segmento))) erros.foco = 'Escolha um empreendimento ou um segmento.';
    if (!dataValida(de)) erros.de = 'Informe a data inicial.';
    if (!dataValida(ate)) erros.ate = 'Informe a data final.';
    else if (!erros.de && ate < de) erros.ate = 'A data final vem depois da inicial.';
    if (Object.keys(erros).length) throw new AppError('VALIDATION_ERROR', 'Verifique os campos destacados.', erros);

    const times = await this._times(usuario);
    const corretorIds = (await this.equipes.listarMembrosPorEquipes(times.map((t) => t.id))).map((m) => m.id);
    try {
      return await this.bases.gerar({
        usuarioId: usuario.id, corretorIds, campanha: nome, empreendimentoId: empreendimentoId || null, segmento: segmento || null, de, ate,
      });
    } catch (err) {
      if (err?.code === '22P02') throw new AppError('VALIDATION_ERROR', 'Empreendimento inválido.', { foco: 'Escolha um empreendimento da lista.' });
      throw err;
    }
  }

  async listar(usuario) {
    // O diretor também vê as que os gerentes da diretoria geraram.
    const gerentes = usuario.cargo === 'diretor' ? (await this._times(usuario)).map((t) => t.gerente_id).filter(Boolean) : [];
    return (await this.bases.listarGeradasPor([...new Set([usuario.id, ...gerentes])])).map((b) => ({
      id: b.id,
      campanha: b.campanha,
      empreendimento: b.empreendimento?.nome ?? null,
      segmento: b.segmento,
      de: b.de,
      ate: b.ate,
      total: b.total,
      geradaEm: b.gerada_em,
      geradaPor: b.autor?.nome ?? null,
    }));
  }
}

module.exports = { BaseService };
