'use strict';

const { AppError } = require('../errors/AppError');
const { normalizarTelefone } = require('../utils/telefone');

const LEAD_STATUSES = ['novo', 'em_atendimento', 'convertido', 'perdido'];
const MOTIVOS_SAIDA = ['desistiu', 'sem_renda', 'ja_comprou', 'numero_errado', 'nao_quer_contato'];
const SEGMENTOS = ['mcmv', 'medio_padrao', 'alto_padrao', 'litoral'];
const STATUS_PERMITIDOS_AO_CORRETOR = ['novo', 'em_atendimento'];
const MOTIVO_POR_EXTENSO = { desistiu: 'desistiu', sem_renda: 'sem renda', ja_comprou: 'já comprou', numero_errado: 'número errado', nao_quer_contato: 'não quer contato' };

const EMAIL_REGEX = /^[^\s@]+@[^\s@]+\.[^\s@]+$/;

/**
 * Nome e telefone obrigatórios; e-mail opcional, mas válido se vier.
 * @param {{ nome: string, email?: string|null, telefone: string }} dados
 * @returns {Record<string,string>}
 */
function validarLead({ nome, email, telefone } = {}) {
  const erros = {};
  if (!nome?.trim()) erros.nome = 'Informe o nome.';
  if (email?.trim() && !EMAIL_REGEX.test(email.trim())) erros.email = 'E-mail inválido.';

  const fone = normalizarTelefone(telefone);
  if (!fone.ok) erros.telefone = fone.erro;

  return erros;
}

function toPublicEmpreendimento(e) {
  if (!e) return null;
  return { id: e.id, nome: e.nome, bairro: e.bairro, cidade: e.cidade, uf: e.uf };
}

function toPublicCorretor(c) {
  if (!c) return null;
  return { id: c.id, nome: c.nome };
}

/** Pediu para não ser mais procurado: o contato fica só no banco, para reconhecer o cliente se ele voltar, e não aparece em lista nenhuma. */
const semContato = (lead) => lead?.saida_motivo === 'nao_quer_contato';

// Conversas que recomeçam o prazo na mesma etapa. O banco é quem decide (c_limite, na 20261229_lead_precisa_avancar.sql).
const LIMITE_CONVERSAS = 2;

const DIA_MS = 24 * 60 * 60 * 1000;

/** Compromissos marcados do lead (ligados a ele ou ao cliente dele), do mais cedo ao mais tarde. */
const marcados = (row) => [...(row.visitas ?? []), ...(row.carteira ?? []).flatMap((c) => c.visitas ?? [])]
  .filter((v) => v.status === 'agendado' || v.status === 'confirmado')
  .sort((a, b) => new Date(a.data_hora) - new Date(b.data_hora));

/** Próxima visita ao imóvel que ainda vai acontecer. */
const proximaVisita = (row, agora) => marcados(row).find((v) => v.tipo === 'visita_imovel' && new Date(v.data_hora) > agora)?.data_hora ?? null;

/**
 * Quando o lead vai para o painel, ou null se nada corre contra o corretor. Mesma conta do banco (leads_em_contagem):
 * compromisso marcado segura o lead até a hora dele, com teto de 30 dias desde a última conversa. O aviso anterior a isso não vale mais.
 */
function prazoNoPainel(row) {
  if (!row.corretor || !row.parado_avisado_em) return null;
  const movimentado = new Date(row.movimentado_em).getTime();
  const ultimo = marcados(row).at(-1);
  const desde = Math.max(movimentado, Math.min(ultimo ? new Date(ultimo.data_hora).getTime() : 0, movimentado + 30 * DIA_MS));
  return new Date(row.parado_avisado_em).getTime() > desde ? row.painel_a_partir_de : null;
}

function toPublicLead(row, agora = new Date()) {
  return {
    id: row.id,
    nome: row.nome,
    email: semContato(row) ? null : row.email,
    telefone: semContato(row) ? null : row.telefone,
    origem: row.origem,
    mensagem: row.mensagem,
    status: row.status,
    criadoEm: row.criado_em,
    atribuidoEm: row.atribuido_em ?? null,
    // Lead que voltou para a roleta (cliente que voltou ou corretor desativado).
    atendidoAntes: Boolean(row.atendido_antes),
    // Lead da roleta esperando o aceite do corretor: até lá o contato fica escondido para ele.
    aceiteAte: esperaAceite(row) ? row.aceite_ate : null,
    // Sem corretor com foco: o lead espera o gerente (corretor desativado) ou o diretor (diretoria do empreendimento) distribuir.
    comGerente: Boolean(row.aguardando_gerente_id) && !row.corretor && !row.saida_motivo,
    // Lead parado: no painel (sem corretor) ou avisado de que vai para lá, se não houve movimentação depois do aviso.
    noPainelDesde: row.no_painel_desde ?? null,
    vaiAoPainelEm: prazoNoPainel(row),
    visitaEm: proximaVisita(row, agora),
    // Motivo da saída: 'desistiu' | 'sem_renda' | 'ja_comprou' | 'numero_errado' | 'nao_quer_contato'.
    saidaMotivo: row.saida_motivo ?? null,
    saidaEm: row.saida_em ?? null,
    // Encerrado pelo próprio corretor: o gerente confere e, se for o caso, reabre.
    encerradoPeloCorretor: Boolean(row.saida_motivo && row.saida_por && row.saida_por === row.corretor?.id),
    // Tentativas seguidas sem resposta, desde a última conversa.
    tentativas: row.tentativas ?? 0,
    // Etapas já alcançadas e, gastas as conversas da etapa atual, o aviso de que só um passo novo recomeça as 72 horas.
    etapas: row.etapas ?? [],
    precisaAvancar: (row.etapa_conversas ?? 0) >= LIMITE_CONVERSAS && !captadoPeloCorretor(row),
    // O que o cliente procura, quando ainda não escolheu o empreendimento.
    segmento: row.segmento ?? null,
    corretor: toPublicCorretor(row.corretor),
    empreendimento: toPublicEmpreendimento(row.empreendimento),
  };
}

// Só lead "novo" espera aceite: se o status mudou por outro caminho (ex.: conversão pelo admin), o prazo não vale mais.
const esperaAceite = (row) => Boolean(row?.aceite_ate) && row.status === 'novo';
// Cadastrado pelo próprio corretor: nasce já atribuído a ele. Repassado depois, é lead da Place (mesma conta do banco, em leads_em_contagem).
const captadoPeloCorretor = (row) => row.origem === 'corretor'
  && Math.abs(new Date(row.atribuido_em ?? row.criado_em) - new Date(row.criado_em)) <= 60000;
const MSG_ENCERRADO = 'Este lead foi encerrado. Fale com o seu gerente para reabrir.';
const SO_GERENTE_REABRE = 'Este lead foi encerrado. Só o gerente da equipe reabre, escolhendo o corretor.';
const MSG_ACEITE = 'Aceite o lead primeiro: os dados do cliente aparecem depois do aceite.';

/** Para o corretor, lead esperando aceite vai sem nome, telefone, e-mail e mensagem. Gerente e admin veem tudo. */
function ocultarAteAceite(lead, usuario) {
  if (!lead?.aceiteAte || usuario?.cargo !== 'corretor') return lead;
  return { ...lead, nome: null, email: null, telefone: null, mensagem: null };
}

/** Número tirado de um lead como "errado" não volta como cliente próprio de um corretor. */
const numeroErrado = () => new AppError('CONFLICT', 'Este número saiu de um lead da Place como número errado. Fale com o administrador para cadastrar.', 409, { telefone: 'Fale com o administrador.' });

class LeadService {
  /**
   * @param {object} deps
   * @param {{ listar: Function, listarPorCorretor: Function, buscarPorId: Function, atualizarStatus: Function, atribuirCorretor: Function, criar: Function }} deps.leadRepository
   * @param {{ criar: Function }} deps.clienteRepository
   * @param {{ distribuirEmSegundoPlano: Function }} [deps.roleta] entrega o lead novo pela roleta do dia
   */
  constructor({ leadRepository, clienteRepository, roleta = null, avisos = null }) {
    this.leadRepository = leadRepository;
    this.clienteRepository = clienteRepository;
    this.roleta = roleta;
    this.avisos = avisos;
  }

  async listar() {
    const rows = await this.leadRepository.listar();
    return rows.map((row) => toPublicLead(row));
  }

  /** Consulta a carteira da equipe no banco, mantendo o mesmo formato da API. */
  async listarPorCorretores(corretorIds) {
    const rows = await this.leadRepository.listarPorCorretores(corretorIds);
    return rows.map((row) => toPublicLead(row));
  }

  async listarAguardandoGerente(gerenteId) {
    const rows = await this.leadRepository.listarAguardandoGerente(gerenteId);
    return rows.map((row) => toPublicLead(row));
  }

  async listarDoCorretor(usuario) {
    const rows = await this.leadRepository.listarPorCorretor(usuario.id);
    return rows.map((row) => ocultarAteAceite(toPublicLead(row), usuario));
  }

  /**
   * @param {string} id
   * @param {string} status
   * @param {{ id: string, cargo: string }} [usuario]
   */
  async atualizarStatus(id, status, usuario) {
    if (!LEAD_STATUSES.includes(status)) {
      throw new AppError('VALIDATION_ERROR', 'Status inválido.', 400, {
        status: 'Selecione um status válido.',
      });
    }

    if (usuario && usuario.cargo !== 'admin') {
      if (status === 'perdido') {
        throw new AppError('FORBIDDEN', 'Para encerrar, abra o lead, toque em Encerrar e escolha o motivo.', 403);
      }
      if (!STATUS_PERMITIDOS_AO_CORRETOR.includes(status)) {
        throw new AppError('FORBIDDEN', 'A conversão em cliente é feita pelo administrador.', 403);
      }
      const lead = await this.leadRepository.buscarPorId(id);
      if (!lead) throw new AppError('NOT_FOUND', 'Lead não encontrado.', 404);
      if (lead.corretor?.id !== usuario.id) {
        throw new AppError('FORBIDDEN', 'Esse lead não está atribuído a você.', 403);
      }
      if (esperaAceite(lead)) throw new AppError('CONFLICT', MSG_ACEITE, 409);
      if (lead.status === 'convertido') throw new AppError('CONFLICT', 'Este lead já virou cliente e não muda mais de situação.', 409);
      if (lead.saida_motivo) throw new AppError('CONFLICT', MSG_ENCERRADO, 409);
    } else if (status !== 'perdido' && (await this.leadRepository.buscarPorId(id))?.saida_motivo) {
      throw new AppError('CONFLICT', SO_GERENTE_REABRE, 409);
    }

    const row = await this.leadRepository.atualizarStatus(id, status);
    if (!row) throw new AppError('NOT_FOUND', 'Lead não encontrado.', 404);
    return toPublicLead(row);
  }

  /** O corretor encerra o próprio lead, com motivo. O gerente é avisado, e só ele (ou o admin) reabre. */
  async encerrar(id, motivo, usuario) {
    const lead = await this._leadDoUsuario(id, usuario);
    if (esperaAceite(lead)) throw new AppError('CONFLICT', MSG_ACEITE, 409);
    const encerrado = await this.marcarSaida(id, motivo, usuario);
    this.avisos?.avisarLeadEncerrado?.(usuario, encerrado.nome, MOTIVO_POR_EXTENSO[motivo]);
    return encerrado;
  }

  /** Saída do lead. Quem pode marcar (gerente do corretor) é conferido na rota. */
  async marcarSaida(id, motivo, gerente) {
    if (!MOTIVOS_SAIDA.includes(motivo)) {
      throw new AppError('VALIDATION_ERROR', 'Escolha o motivo da saída.', 400, { motivo: 'Motivo inválido.' });
    }
    try {
      await this.leadRepository.marcarSaida(id, gerente.id, motivo);
    } catch (err) {
      if (err?.message === 'PB_LEAD_NAO_E_SEU') throw new AppError('CONFLICT', 'Este lead não está mais com você.', 409);
      if (err?.message === 'PB_LEAD_CONVERTIDO') throw new AppError('CONFLICT', 'Este lead já virou cliente com venda.', 409);
      if (err?.message === 'PB_VENDA_PENDENTE') {
        throw new AppError('CONFLICT', 'Este cliente tem uma venda pendente. Confirme ou recuse a venda antes.', 409);
      }
      throw err;
    }
    return toPublicLead(await this.leadRepository.buscarPorId(id));
  }

  /**
   * @param {string} id
   * @param {string|null} corretorId
   * @param {{ id: string, nome?: string, cargo: string }|null} [autor] quem passou o lead, para o histórico
   */
  async atribuirCorretor(id, corretorId, autor = null) {
    const atual = await this.leadRepository.buscarPorId(id);
    if (atual?.saida_motivo && autor?.cargo !== 'gerente') throw new AppError('CONFLICT', SO_GERENTE_REABRE, 409);
    // Venda pendente de outro corretor barra o repasse (decisão de 18/11): primeiro o gerente
    // confirma ou recusa a venda; senão o cliente iria para um corretor e a venda ficaria com outro.
    if (corretorId && this.clienteRepository.vendaPendenteDoLead) {
      const pendente = await this.clienteRepository.vendaPendenteDoLead(id, corretorId);
      if (pendente) {
        const de = pendente.corretorNome ? ` com ${pendente.corretorNome}` : '';
        throw new AppError('CONFLICT', `Este cliente tem uma venda pendente${de}. Confirme ou recuse a venda antes de repassar o lead.`, 409);
      }
    }
    let row;
    try {
      // Encerrado por engano e reaberto com quem cadastrou: continua sendo lead dele, fora do painel.
      const continuaDele = Boolean(atual?.saida_motivo && corretorId && atual.corretor?.id === corretorId && captadoPeloCorretor(atual));
      row = await this.leadRepository.atribuirCorretor(id, corretorId ?? null, continuaDele ? atual.atribuido_em : undefined);
    } catch (err) {
      if (err?.code === '23503' || err?.code === '22P02') {
        throw new AppError('VALIDATION_ERROR', 'Corretor inválido.', 400, { corretorId: 'Selecione um corretor válido.' });
      }
      throw err;
    }
    if (!row) throw new AppError('NOT_FOUND', 'Lead não encontrado.', 404);
    // Lead encerrado que ganha corretor volta a ser atendido (o banco apaga o motivo da saída).
    if (corretorId && row.status === 'perdido') row = await this.leadRepository.atualizarStatus(id, 'novo');
    // O cliente ligado ao lead acompanha o repasse; senão o novo corretor não consegue agendar
    // ("Cliente não encontrado na sua carteira"). Lead sem corretor não mexe na carteira.
    if (corretorId) {
      await this.clienteRepository.moverDoLeadParaCorretor(id, corretorId);
      // Visitas que ainda vão acontecer seguem o cliente; as que já passaram ficam com quem atendeu.
      await this.clienteRepository.moverVisitasFuturasDoLead?.(id, corretorId, new Date().toISOString());
    }
    if (autor) {
      const quem = `por ${autor.nome} (${autor.cargo})`;
      const descricao = row.corretor ? `Lead passado para ${row.corretor.nome} ${quem}.` : `Lead retirado do corretor ${quem}.`;
      // O repasse já foi feito: se só a anotação falhar, não devolve erro para quem passou.
      await this.leadRepository.anotarNoHistorico(id, autor.id, descricao)
        .catch((err) => console.error('[lead] repasse sem anotação no histórico', err?.message ?? err));
    }
    return toPublicLead(row);
  }

  /**
   * @param {string} id
   * @returns {Promise<{ cliente: object, lead: object }>}
   */
  async converterEmCliente(id) {
    if ((await this.leadRepository.buscarPorId(id))?.saida_motivo) throw new AppError('CONFLICT', SO_GERENTE_REABRE, 409);
    // A RPC faz INSERT do cliente + UPDATE do lead numa transacao do PostgreSQL.
    // A consulta apos o COMMIT preserva o formato existente da API.
    const clienteId = await this.clienteRepository.converterLeadEmCliente(id);
    const [cliente, atualizado] = await Promise.all([
      this.clienteRepository.buscarPorId(clienteId),
      this.leadRepository.buscarPorId(id),
    ]);
    if (!cliente || !atualizado) {
      throw new AppError('SERVER_ERROR', 'Conversão realizada, mas não foi possível consultar seu resultado. Atualize a página.');
    }
    return { cliente, lead: toPublicLead(atualizado) };
  }

  /**
   * Leva o lead para a carteira do corretor como cliente, para poder agendar visita e lançar venda.
   * Reaproveita o cliente que já existe (ligado ao lead ou com o mesmo e-mail/telefone).
   * @param {string} id
   * @param {{ id: string, cargo: string }} usuario
   * @returns {Promise<{ cliente: object, criado: boolean }>}
   */
  async garantirCliente(id, usuario) {
    const lead = await this.leadRepository.buscarPorId(id);
    if (!lead) throw new AppError('NOT_FOUND', 'Lead não encontrado.', 404);
    if (usuario.cargo !== 'admin' && lead.corretor?.id !== usuario.id) {
      throw new AppError('FORBIDDEN', 'Esse lead não está atribuído a você.', 403);
    }
    if (usuario.cargo !== 'admin' && esperaAceite(lead)) throw new AppError('CONFLICT', MSG_ACEITE, 409);
    if (usuario.cargo !== 'admin' && lead.saida_motivo) throw new AppError('CONFLICT', MSG_ENCERRADO, 409);
    const corretorId = lead.corretor?.id;
    if (!corretorId) {
      throw new AppError('VALIDATION_ERROR', 'Atribua um corretor ao lead antes de agendar.', 400);
    }

    const jaLigado = await this.clienteRepository.buscarPorLeadId(id);
    if (jaLigado) return { cliente: jaLigado, criado: false };

    const telefone = normalizarTelefone(lead.telefone).digitos ?? (lead.telefone ?? '').replace(/\D/g, '');
    const email = lead.email?.trim().toLowerCase() || null;
    const mesmoContato = await this.clienteRepository.buscarPorContato({ email, telefone: telefone || null });
    if (mesmoContato) {
      if (mesmoContato.corretor?.id !== corretorId) {
        throw new AppError('CONFLICT', 'Este contato já é cliente de outro corretor. Fale com o administrador.', 409);
      }
      const ligado = mesmoContato.lead ? null : await this.clienteRepository.vincularLead(mesmoContato.id, id);
      await this._emAtendimento(lead);
      return { cliente: ligado ?? mesmoContato, criado: false };
    }

    let cliente;
    try {
      cliente = await this.clienteRepository.criar({
        nome: lead.nome, email, telefone: telefone || null, corretorId, leadId: id, observacoes: null,
        // Lead que o próprio corretor captou: vale depois que o gerente aprovar.
        aguardaAprovacao: usuario.cargo !== 'admin' && lead.origem === 'corretor',
      });
    } catch (err) {
      // Dois cliques ao mesmo tempo: o índice único de clientes.lead_id barra o segundo.
      if (err?.code !== '23505') throw err;
      cliente = await this.clienteRepository.buscarPorLeadId(id);
      if (!cliente) throw err;
      return { cliente, criado: false };
    }
    await this._emAtendimento(lead);
    return { cliente, criado: true };
  }

  /** @private */
  async _emAtendimento(lead) {
    if (lead.status === 'novo') await this.leadRepository.atualizarStatus(lead.id, 'em_atendimento');
  }

  /**
   * @param {{ nome: string, email?: string|null, telefone: string, empreendimentoId?: string|null, mensagem?: string|null, segmento?: string|null }} dados
   */
  async criar({ nome, email, telefone, empreendimentoId, mensagem, segmento }) {
    const erros = validarLead({ nome, email, telefone });
    if (segmento && !SEGMENTOS.includes(segmento)) erros.segmento = 'Segmento inválido.';
    if (Object.keys(erros).length) {
      throw new AppError('VALIDATION_ERROR', 'Verifique os campos destacados.', 400, erros);
    }

    // Mesmo e-mail ou mesmo telefone = mesma pessoa: o banco junta no lead que já existe.
    let registrado;
    try {
      registrado = await this.leadRepository.registrarDoSite({
        nome: nome.trim(),
        email: email?.trim().toLowerCase() || null,
        telefone: normalizarTelefone(telefone).digitos,
        empreendimentoId: empreendimentoId ?? null,
        mensagem: mensagem?.trim() || null,
        segmento: segmento || null,
      });
    } catch (err) {
      if (err?.code === '23503' || err?.code === '22P02') {
        throw new AppError('VALIDATION_ERROR', 'Empreendimento inválido.', 400, { empreendimentoId: 'Empreendimento não encontrado.' });
      }
      throw err;
    }
    // Lead novo sem corretor: a roleta do dia entrega (fora do horário, ele espera a próxima).
    this.roleta?.distribuirEmSegundoPlano();
    // Mesma pessoa voltando: se o lead já tem corretor, ele é avisado. Em segundo plano, para o
    // formulário responder na hora; o próprio aviso registra no log se não chegar.
    if (registrado.repetido && this.avisos) {
      Promise.resolve()
        .then(() => this.avisos.avisarClienteVoltou(registrado.leadId))
        .catch((err) => console.error('[aviso] cliente voltou pelo site', err?.message ?? err));
    }
    return registrado;
  }

  /** Lead visível: admin vê todos, corretor só os da própria carteira. */
  async _leadDoUsuario(id, usuario) {
    const lead = await this.leadRepository.buscarPorId(id);
    if (!lead) throw new AppError('NOT_FOUND', 'Lead não encontrado.', 404);
    if (usuario.cargo !== 'admin' && lead.corretor?.id !== usuario.id) {
      throw new AppError('FORBIDDEN', 'Esse lead não está atribuído a você.', 403);
    }
    // Encerrado some para o corretor, inclusive pelo link direto. O histórico fica com o gerente.
    if (usuario.cargo !== 'admin' && lead.status === 'perdido') throw new AppError('CONFLICT', MSG_ENCERRADO, 409);
    return lead;
  }

  async buscarPorId(id, usuario) {
    return ocultarAteAceite(toPublicLead(await this._leadDoUsuario(id, usuario)), usuario);
  }

  /**
   * O corretor aceita o lead da roleta: o contato aparece e o lead vai para "em atendimento".
   * Se o prazo venceu e o lead já foi para outro corretor, avisa (409).
   */
  async aceitar(id, usuario) {
    const resultado = await this.leadRepository.aceitar(id, usuario.id);
    if (resultado === 'nao_e_seu') {
      throw new AppError('CONFLICT', 'O prazo para aceitar acabou e esse lead foi para o próximo corretor da fila.', 409);
    }
    const lead = await this.leadRepository.buscarPorId(id);
    if (!lead) throw new AppError('NOT_FOUND', 'Lead não encontrado.', 404);
    return toPublicLead(lead);
  }

  /** @private Nome e telefone obrigatórios; e-mail opcional (captação na rua, plantão). */
  _validarContato(dados, { exigirCampos = true } = {}) {
    const erros = {};
    const limpo = {};
    if (dados.nome !== undefined || exigirCampos) {
      if (!dados.nome?.trim()) erros.nome = 'Informe o nome.';
      else limpo.nome = dados.nome.trim();
    }
    if (dados.telefone !== undefined || exigirCampos) {
      const fone = normalizarTelefone(dados.telefone);
      if (!fone.ok) erros.telefone = fone.erro;
      else limpo.telefone = fone.digitos;
    }
    if (dados.email !== undefined) {
      const email = dados.email?.trim().toLowerCase() || null;
      if (email && !EMAIL_REGEX.test(email)) erros.email = 'E-mail inválido.';
      else limpo.email = email;
    }
    if (dados.mensagem !== undefined) {
      const mensagem = dados.mensagem?.trim() || null;
      if (mensagem && mensagem.length > 2000) erros.mensagem = 'Use no máximo 2000 caracteres.';
      else limpo.mensagem = mensagem;
    }
    if (dados.empreendimentoId !== undefined) limpo.empreendimentoId = dados.empreendimentoId || null;
    if (Object.keys(erros).length) {
      throw new AppError('VALIDATION_ERROR', 'Verifique os campos destacados.', 400, erros);
    }
    return limpo;
  }

  /** @private Mesmo telefone ou e-mail = mesma pessoa (regra da Place). */
  async _recusarContatoRepetido({ email, telefone }, ignorarId = null) {
    if (!this.leadRepository.buscarPorContato) return;
    const existente = await this.leadRepository.buscarPorContato({ email, telefone });
    // No cadastro (sem lead para ignorar), confere também a carteira de clientes.
    const cliente = ignorarId ? null : await this.clienteRepository.buscarPorContato?.({ email, telefone });
    if ((existente && existente.id !== ignorarId) || cliente) {
      throw new AppError('CONFLICT', 'Esse contato já é um lead cadastrado.', 409);
    }
    if (telefone && await this.leadRepository.foiNumeroErrado?.(telefone)) throw numeroErrado();
  }

  _erroDeImovel(err) {
    if (err?.code === '23503' || err?.code === '22P02') {
      return new AppError('VALIDATION_ERROR', 'Empreendimento inválido.', 400, { empreendimentoId: 'Empreendimento não encontrado.' });
    }
    return err;
  }

  /** Lead captado pelo próprio corretor: entra direto na carteira dele, sem roleta. */
  async criarDoCorretor(dados = {}, usuario) {
    const limpo = this._validarContato(dados);
    await this._recusarContatoRepetido(limpo);
    try {
      const row = await this.leadRepository.criarDoCorretor({ ...limpo, corretorId: usuario.id });
      return toPublicLead(row);
    } catch (err) {
      throw this._erroDeImovel(err);
    }
  }

  async atualizarDados(id, dados = {}, usuario) {
    const atual = await this._leadDoUsuario(id, usuario);
    if (usuario.cargo !== 'admin' && esperaAceite(atual)) throw new AppError('CONFLICT', MSG_ACEITE, 409);
    const limpo = this._validarContato(dados, { exigirCampos: false });
    if (!Object.keys(limpo).length) throw new AppError('VALIDATION_ERROR', 'Nada para alterar.', 400);
    // Trocar o contato de um lead da Place esconderia o cliente do próximo corretor. Só dá para completar o que falta.
    if (usuario.cargo !== 'admin' && !captadoPeloCorretor(atual)) {
      const trocou = ['telefone', 'email'].find((c) => limpo[c] !== undefined && atual[c] && limpo[c] !== atual[c]);
      if (trocou) {
        throw new AppError('FORBIDDEN', 'O contato deste lead só pode ser trocado pelo administrador. Se mudou, anote no histórico.', 403, { [trocou]: 'Não pode ser trocado.' });
      }
    }
    if (limpo.email || limpo.telefone) await this._recusarContatoRepetido(limpo, id);
    try {
      const row = await this.leadRepository.atualizarDados(id, limpo);
      if (!row) throw new AppError('NOT_FOUND', 'Lead não encontrado.', 404);
      return toPublicLead(row);
    } catch (err) {
      if (err instanceof AppError) throw err;
      throw this._erroDeImovel(err);
    }
  }

  /**
   * Corretor só exclui lead que ele mesmo captou; lead do site/roleta é da Place.
   * Lead que já virou cliente ou tem agendamento não sai (histórico).
   */
  async excluir(id, usuario) {
    const lead = await this._leadDoUsuario(id, usuario);
    if (usuario.cargo !== 'admin' && !captadoPeloCorretor(lead)) {
      throw new AppError('FORBIDDEN', 'Só dá para excluir lead que você mesmo cadastrou.', 403);
    }
    const vinculos = await this.leadRepository.contarVinculos(id);
    if (vinculos.clientes > 0 || vinculos.agendamentos > 0) {
      throw new AppError('CONFLICT', 'Lead com cliente ou agendamento não pode ser excluído.', 409);
    }
    const excluiu = await this.leadRepository.excluir(id);
    if (!excluiu) throw new AppError('NOT_FOUND', 'Lead não encontrado.', 404);
  }
}

module.exports = { LeadService, toPublicLead, validarLead, numeroErrado, semContato };
