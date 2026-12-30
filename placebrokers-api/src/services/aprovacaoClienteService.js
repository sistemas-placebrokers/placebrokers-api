'use strict';

const { AppError } = require('../errors/AppError');
const { toPublicCliente } = require('./clienteservice');

/** Clientes cadastrados pelo próprio corretor: valem depois que o gerente dele (ou o admin) aprovar. */
class AprovacaoClienteService {
  /** @param {{ clienteRepository, equipeRepository, avisos?: { avisarClienteDecidido: Function } }} deps */
  constructor({ clienteRepository, equipeRepository, avisos = null }) {
    this.clientes = clienteRepository;
    this.equipes = equipeRepository;
    this.avisos = avisos;
  }

  /** @private ids dos corretores do gerente; null = todos (admin) */
  async _corretoresDo(usuario) {
    if (usuario.cargo === 'admin') return null;
    const times = await this.equipes.listarTimesDoGerente(usuario.id);
    return (await this.equipes.listarMembrosPorEquipes(times.map((t) => t.id))).map((m) => m.id);
  }

  async listar(usuario) {
    return (await this.clientes.listarAguardandoAprovacao(await this._corretoresDo(usuario))).map(toPublicCliente);
  }

  /**
   * Aprovado: vale como qualquer cliente. Recusado: o cadastro é apagado.
   * Quem trocou de telefone volta para cá e pode já ter visita ou venda: esse não se apaga.
   */
  async decidir(id, aprovado, usuario) {
    if (typeof aprovado !== 'boolean') throw new AppError('VALIDATION_ERROR', 'Informe se o cliente foi aprovado.', 400);
    const cliente = await this.clientes.buscarPorId(id);
    if (!cliente) throw new AppError('NOT_FOUND', 'Cliente não encontrado.', 404);
    const ids = await this._corretoresDo(usuario);
    if (ids && !ids.includes(cliente.corretor?.id)) throw new AppError('FORBIDDEN', 'Esse cliente não é de um corretor da sua equipe.', 403);
    if (!aprovado) {
      const { vendas, agendamentos } = await this.clientes.contarVinculos(id);
      if (vendas > 0 || agendamentos > 0) {
        throw new AppError('CONFLICT', `Esse cliente já tem ${vendas > 0 ? 'venda' : 'visita'} registrada e não pode ser apagado. Se o telefone novo estiver errado, peça ao corretor para corrigir e depois aprove.`, 409);
      }
    }
    const mudou = aprovado ? await this.clientes.aprovar(id) : await this.clientes.recusar(cliente);
    if (!mudou) throw new AppError('CONFLICT', 'Esse cadastro já foi decidido.', 409);
    this.avisos?.avisarClienteDecidido(cliente.corretor?.id, cliente.nome, aprovado);
    return { aprovado };
  }
}

module.exports = { AprovacaoClienteService };
