'use strict';
const { AppError } = require('../errors/AppError');
const { toPublicLead } = require('./leadService');
const TIPOS = ['ligacao','whatsapp','email','visita','observacao'];
// Lembrete de retorno sem nota: retorno sem nota não suspende a contagem
// do lead parado, porque não registra conversa.
const RESULTADOS = ['conversou', 'nao_atendeu'];
// Avanço do cliente contado na conversa. As etapas de visita o banco marca pela agenda.
const ETAPAS = ['interesse', 'documentos'];
// O que o site e o app gravam sozinhos quando o corretor toca em Ligar ou WhatsApp. Abrir a conversa não é falar com o
// cliente: fica no histórico, mas não recomeça as 72 horas (migração 20261228_lead_parado_contato_real.sql).
const AUTOMATICAS = ['Ligou para o cliente pelo app.', 'Abriu a conversa no WhatsApp pelo app.'];
const NOTA_PADRAO_RETORNO = 'Pediu para retornar em outro horário.';
// O histórico é o que o gerente confere: o corretor corrige um engano na hora, mas não reescreve depois.
const MINUTOS_PARA_CORRIGIR = 15;
/**
 * Quem não informa o resultado (o formulário do histórico e o app) conta como conversa quando descreve o contato com as
 * próprias palavras. Observação solta e registro automático não contam.
 */
function resultadoPeloTexto(tipo, descricao, temRetorno) {
  if (AUTOMATICAS.includes(descricao) || descricao === NOTA_PADRAO_RETORNO || descricao.length < 10) return null;
  return temRetorno || ['ligacao', 'whatsapp', 'visita'].includes(tipo) ? 'conversou' : null;
}
function publico(row) {
  return {
    id: row.id, leadId: row.lead_id, autorId: row.autor_id,
    tipo: row.tipo, descricao: row.descricao, resultado: row.resultado ?? null, etapa: row.etapa ?? null,
    proximoContatoEm: row.proximo_contato_em, criadoEm: row.criado_em,
  };
}
class LeadAtividadeService {
  constructor({ leadRepository, atividadeRepository }) {
    this.leadRepository = leadRepository;
    this.atividadeRepository = atividadeRepository;
  }
  async autorizar(leadId, usuario) {
    const lead = await this.leadRepository.buscarPorId(leadId);
    if (!lead) throw new AppError('NOT_FOUND', 'Lead não encontrado.');
    if (usuario.cargo !== 'admin' &&
        (usuario.cargo !== 'corretor' || lead.corretor?.id !== usuario.id)) {
      throw new AppError('FORBIDDEN', 'Este lead não está atribuído a você.');
    }
    // Antes do aceite o corretor não vê o histórico (ele traz nome e contato do cliente).
    if (usuario.cargo === 'corretor' && lead.aceite_ate && lead.status === 'novo') {
      throw new AppError('CONFLICT', 'Aceite o lead primeiro: o histórico aparece depois do aceite.');
    }
    if (usuario.cargo === 'corretor' && lead.status === 'perdido') {
      throw new AppError('CONFLICT', 'Este lead foi encerrado. Fale com o seu gerente para reabrir.');
    }
    return lead;
  }
  async listar(leadId, usuario) {
    await this.autorizar(leadId, usuario);
    return (await this.atividadeRepository.listar(leadId)).map(publico);
  }
  /** Gerente: só leitura, e só de lead que está com um corretor da equipe dele. */
  async listarDaEquipe(leadId, corretorIds, gerenteId = null) {
    const lead = await this.leadRepository.buscarPorId(leadId);
    if (!lead) throw new AppError('NOT_FOUND', 'Lead não encontrado.');
    const comGerente = Boolean(gerenteId) && !lead.corretor?.id && lead.aguardando_gerente_id === gerenteId;
    if (!comGerente && (!lead.corretor?.id || !corretorIds.includes(lead.corretor.id))) {
      throw new AppError('FORBIDDEN', 'Esse lead não está com um corretor da sua equipe.');
    }
    return (await this.atividadeRepository.listar(leadId)).map(publico);
  }
  async registrar(leadId, usuario, dados = {}) {
    await this.autorizar(leadId, usuario);
    const { resultado } = dados;
    const descricao = (typeof dados.descricao === 'string' ? dados.descricao.trim() : '')
      || (resultado === 'nao_atendeu' ? 'Tentou falar com o cliente e não conseguiu.' : '')
      || (dados.proximoContatoEm ? NOTA_PADRAO_RETORNO : '');
    const tipo = dados.tipo;
    const erros = {};
    if (!TIPOS.includes(tipo)) erros.tipo = 'Selecione um tipo de atividade.';
    if (!descricao || descricao.length > 2000) erros.descricao = 'Descreva o atendimento (1 a 2000 caracteres).';
    if (resultado !== undefined && resultado !== null && !RESULTADOS.includes(resultado)) erros.resultado = 'Informe se conversou ou não.';
    if (resultado === 'conversou' && (AUTOMATICAS.includes(descricao) || descricao === NOTA_PADRAO_RETORNO || descricao.length < 5)) {
      erros.descricao = 'Conte em poucas palavras o que ficou combinado.';
    }
    const etapa = dados.etapa || null;
    if (etapa && (!ETAPAS.includes(etapa) || resultado !== 'conversou')) erros.etapa = 'Etapa inválida.';
    let proximoContato = null;
    if (dados.proximoContatoEm !== undefined && dados.proximoContatoEm !== null && dados.proximoContatoEm !== '') {
      const data = new Date(dados.proximoContatoEm);
      if (!Number.isFinite(data.getTime())) erros.proximoContatoEm = 'Data inválida.';
      else if (data <= new Date()) erros.proximoContatoEm = 'Escolha um horário daqui pra frente.';
      else proximoContato = data.toISOString();
    }
    if (Object.keys(erros).length) throw new AppError('VALIDATION_ERROR', 'Verifique os campos.', erros);
    const atividade = await this.atividadeRepository.criar({
      lead_id: leadId, autor_id: usuario.id, tipo,
      descricao, proximo_contato_em: proximoContato,
      resultado: resultado ?? resultadoPeloTexto(tipo, descricao, Boolean(proximoContato)),
      ...(etapa ? { etapa } : {}),
    });
    if (atividade.resultado !== 'conversou') return publico(atividade);
    // O banco decide se a conversa recomeçou as 72 horas (na mesma etapa, só duas): a tela conta para o corretor.
    const lead = await this.leadRepository.buscarPorId(leadId);
    return {
      ...publico(atividade),
      renovou: new Date(lead.movimentado_em) >= new Date(atividade.criado_em),
      precisaAvancar: toPublicLead(lead).precisaAvancar,
      etapas: lead.etapas ?? [],
    };
  }

  async _atividadeDoUsuario(leadId, atividadeId, usuario) {
    await this.autorizar(leadId, usuario);
    const atividade = await this.atividadeRepository.buscarPorId(atividadeId);
    if (!atividade || atividade.lead_id !== leadId) throw new AppError('NOT_FOUND', 'Atividade não encontrada.');
    return atividade;
  }
  async buscar(leadId, atividadeId, usuario) {
    return publico(await this._atividadeDoUsuario(leadId, atividadeId, usuario));
  }
  async atualizar(leadId, atividadeId, usuario, dados = {}) {
    const atividade = await this._atividadeDoUsuario(leadId, atividadeId, usuario);
    if (usuario.cargo !== 'admin' && atividade.autor_id !== usuario.id) {
      throw new AppError('FORBIDDEN', 'Só quem registrou a atividade pode alterá-la.');
    }
    if (usuario.cargo !== 'admin' && Date.now() - new Date(atividade.criado_em) > MINUTOS_PARA_CORRIGIR * 60000) {
      throw new AppError('CONFLICT', `Só dá para corrigir até ${MINUTOS_PARA_CORRIGIR} minutos depois. Registre uma nova atividade.`, 409);
    }
    const campos = {};
    const erros = {};
    if (dados.tipo !== undefined) {
      if (!TIPOS.includes(dados.tipo)) erros.tipo = 'Selecione um tipo de atividade.';
      else campos.tipo = dados.tipo;
    }
    if (dados.descricao !== undefined) {
      const descricao = typeof dados.descricao === 'string' ? dados.descricao.trim() : '';
      if (!descricao || descricao.length > 2000) erros.descricao = 'Descreva o atendimento (1 a 2000 caracteres).';
      else campos.descricao = descricao;
    }
    if (dados.proximoContatoEm !== undefined) {
      if (dados.proximoContatoEm === null || dados.proximoContatoEm === '') campos.proximo_contato_em = null;
      else {
        const data = new Date(dados.proximoContatoEm);
        if (!Number.isFinite(data.getTime())) erros.proximoContatoEm = 'Data inválida.';
        else if (data <= new Date()) erros.proximoContatoEm = 'Escolha um horário daqui pra frente.';
        else campos.proximo_contato_em = data.toISOString();
      }
    }
    if (Object.keys(erros).length) throw new AppError('VALIDATION_ERROR', 'Verifique os campos.', erros);
    if (!Object.keys(campos).length) return publico(atividade);
    const row = await this.atividadeRepository.atualizar(atividadeId, campos);
    if (!row) throw new AppError('NOT_FOUND', 'Atividade não encontrada.');
    return publico(row);
  }
  /** Só o admin: o corretor não apaga o que ficou no histórico do lead. */
  async excluir(leadId, atividadeId, usuario) {
    await this._atividadeDoUsuario(leadId, atividadeId, usuario);
    if (usuario.cargo !== 'admin') throw new AppError('FORBIDDEN', 'O histórico do lead não pode ser apagado.');
    const excluiu = await this.atividadeRepository.excluir(atividadeId);
    if (!excluiu) throw new AppError('NOT_FOUND', 'Atividade não encontrada.');
  }

  /**
   * Retornos marcados pelo corretor (lembretes): o próximo contato mais recente de cada lead
   * em aberto, de 7 dias atrás até 7 dias à frente. Some quando o corretor registra
   * qualquer atividade depois do horário marcado (o retorno foi feito).
   */
  async retornos(usuario, agora = new Date()) {
    if (usuario?.cargo !== 'corretor') throw new AppError('FORBIDDEN', 'Disponível apenas para corretores.');
    const dia = 24 * 60 * 60 * 1000;
    const desde = new Date(agora.getTime() - 7 * dia).toISOString();
    const ate = new Date(agora.getTime() + 7 * dia).toISOString();
    const linhas = await this.atividadeRepository.proximosDoCorretor(usuario.id, desde, ate);

    const porLead = new Map();
    for (const a of linhas) {
      if (!a.lead || (a.lead.aceite_ate && a.lead.status === 'novo') || ['convertido', 'perdido'].includes(a.lead.status)) continue;
      const atual = porLead.get(a.lead_id);
      if (!atual || new Date(a.criado_em) > new Date(atual.criado_em)) porLead.set(a.lead_id, a);
    }
    const ultima = await this.atividadeRepository.ultimaAtividadePorLead([...porLead.keys()]);

    return [...porLead.values()]
      .filter((a) => !(ultima[a.lead_id] && new Date(ultima[a.lead_id]) > new Date(a.proximo_contato_em)))
      .sort((x, y) => new Date(x.proximo_contato_em) - new Date(y.proximo_contato_em))
      .map((a) => ({
        atividadeId: a.id,
        leadId: a.lead_id,
        nome: a.lead.nome,
        telefone: a.lead.telefone,
        empreendimento: a.lead.empreendimento ? { id: a.lead.empreendimento.id, nome: a.lead.empreendimento.nome } : null,
        nota: a.descricao,
        proximoContatoEm: a.proximo_contato_em,
        atrasado: new Date(a.proximo_contato_em) < agora,
      }));
  }
}
module.exports = { LeadAtividadeService, TIPOS, RESULTADOS, NOTA_PADRAO_RETORNO };
