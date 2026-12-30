'use strict';

// 22/12/2026: cliente que o corretor cadastra espera o gerente aprovar (ninguém puxa para si os clientes de uma base).
const { ClienteService } = require('./clienteservice');
const { AprovacaoClienteService } = require('./aprovacaoClienteService');
const { LeadService } = require('./leadService');
const { VendaService } = require('./vendaservice');

const corretor = { id: 'c1', cargo: 'corretor', nome: 'Bruno' };
const novo = { nome: 'Maria', telefone: '(81) 99999-8888' };
const linha = { id: 'cli1', nome: 'Maria', telefone: '81999998888', corretor: { id: 'c1', nome: 'Bruno' }, aguarda_aprovacao: true };

describe('cadastro pelo corretor', () => {
  function preparar({ lead = null } = {}) {
    const clienteRepository = {
      buscarPorContato: jest.fn().mockResolvedValue(null),
      buscarPorId: jest.fn().mockResolvedValue({ ...linha, aguarda_aprovacao: false }),
      criar: jest.fn((d) => Promise.resolve({ ...linha, aguarda_aprovacao: d.aguardaAprovacao })),
      atualizar: jest.fn().mockResolvedValue(linha),
    };
    const leadRepository = { buscarPorContato: jest.fn().mockResolvedValue(lead) };
    const avisos = { avisarClienteParaAprovar: jest.fn() };
    return { clienteRepository, leadRepository, avisos, service: new ClienteService({ clienteRepository, leadRepository, avisos }) };
  }

  test('entra aguardando e avisa o gerente; o do admin já entra valendo', async () => {
    const { service, clienteRepository, avisos } = preparar();
    await expect(service.criar(novo, corretor)).resolves.toMatchObject({ aguardaAprovacao: true });
    expect(avisos.avisarClienteParaAprovar).toHaveBeenCalledWith(corretor, 'Maria');
    await service.criar({ ...novo, corretorId: 'c1' }, { id: 'a1', cargo: 'admin' });
    expect(clienteRepository.criar).toHaveBeenLastCalledWith(expect.objectContaining({ aguardaAprovacao: false }));
    expect(avisos.avisarClienteParaAprovar).toHaveBeenCalledTimes(1);
  });

  test('recusa contato que já é lead da Place', async () => {
    const { service, clienteRepository } = preparar({ lead: { id: 'l1' } });
    await expect(service.criar(novo, corretor)).rejects.toMatchObject({ code: 'CONFLICT', message: expect.stringContaining('fale com o seu gerente') });
    expect(clienteRepository.criar).not.toHaveBeenCalled();
  });

  test('trocar o telefone volta a pedir aprovação; mudar só o nome não', async () => {
    const { service, clienteRepository } = preparar();
    await service.atualizar('cli1', { telefone: '81988887777' }, corretor);
    expect(clienteRepository.atualizar).toHaveBeenLastCalledWith('cli1', { telefone: '81988887777', aguardaAprovacao: true });
    await service.atualizar('cli1', { nome: 'Maria Silva', telefone: '81999998888' }, corretor);
    expect(clienteRepository.atualizar).toHaveBeenLastCalledWith('cli1', { nome: 'Maria Silva', telefone: '81999998888' });
  });

  test('lead captado pelo corretor: confere clientes e o cliente nasce aguardando', async () => {
    const clienteRepository = {
      buscarPorContato: jest.fn().mockResolvedValue({ id: 'cli9' }),
      buscarPorLeadId: jest.fn().mockResolvedValue(null),
      criar: jest.fn().mockResolvedValue(linha),
    };
    const leadRepository = {
      buscarPorContato: jest.fn().mockResolvedValue(null),
      criarDoCorretor: jest.fn(),
      buscarPorId: jest.fn().mockResolvedValue({ id: 'l1', nome: 'Maria', telefone: '81999998888', origem: 'corretor', status: 'em_atendimento', corretor: { id: 'c1' } }),
    };
    const service = new LeadService({ leadRepository, clienteRepository });
    await expect(service.criarDoCorretor(novo, corretor)).rejects.toMatchObject({ code: 'CONFLICT' });
    expect(leadRepository.criarDoCorretor).not.toHaveBeenCalled();
    clienteRepository.buscarPorContato.mockResolvedValue(null);
    await service.garantirCliente('l1', corretor);
    expect(clienteRepository.criar).toHaveBeenCalledWith(expect.objectContaining({ aguardaAprovacao: true }));
  });

  test('sem aprovação não lança venda', async () => {
    const vendaRepository = { criar: jest.fn() };
    const service = new VendaService({ vendaRepository, equipeRepository: {}, clienteRepository: { buscarPorId: jest.fn().mockResolvedValue(linha) } });
    await expect(service.criar({ valor: 1000, clienteId: 'cli1', unidade: '1', dataVenda: '2026-12-22' }, corretor)).rejects.toMatchObject({ code: 'CONFLICT' });
    expect(vendaRepository.criar).not.toHaveBeenCalled();
  });
});

describe('aprovação', () => {
  const gerente = { id: 'g1', cargo: 'gerente' };
  function preparar(cliente = linha) {
    const clienteRepository = {
      listarAguardandoAprovacao: jest.fn().mockResolvedValue([linha]),
      buscarPorId: jest.fn().mockResolvedValue(cliente),
      aprovar: jest.fn().mockResolvedValue(true),
      recusar: jest.fn().mockResolvedValue(true),
      contarVinculos: jest.fn().mockResolvedValue({ vendas: 0, agendamentos: 0 }),
    };
    const equipeRepository = {
      listarTimesDoGerente: jest.fn().mockResolvedValue([{ id: 't1' }]),
      listarMembrosPorEquipes: jest.fn().mockResolvedValue([{ id: 'c1' }]),
    };
    const avisos = { avisarClienteDecidido: jest.fn() };
    return { clienteRepository, avisos, service: new AprovacaoClienteService({ clienteRepository, equipeRepository, avisos }) };
  }

  test('gerente vê só os da equipe; admin vê todos', async () => {
    const { service, clienteRepository } = preparar();
    await expect(service.listar(gerente)).resolves.toMatchObject([{ id: 'cli1', aguardaAprovacao: true }]);
    expect(clienteRepository.listarAguardandoAprovacao).toHaveBeenLastCalledWith(['c1']);
    await service.listar({ id: 'a1', cargo: 'admin' });
    expect(clienteRepository.listarAguardandoAprovacao).toHaveBeenLastCalledWith(null);
  });

  test('aprova ou recusa, e avisa o corretor', async () => {
    const { service, clienteRepository, avisos } = preparar();
    await expect(service.decidir('cli1', true, gerente)).resolves.toEqual({ aprovado: true });
    expect(avisos.avisarClienteDecidido).toHaveBeenLastCalledWith('c1', 'Maria', true);
    await expect(service.decidir('cli1', false, gerente)).resolves.toEqual({ aprovado: false });
    expect(clienteRepository.recusar).toHaveBeenCalledWith(linha);
    await expect(service.decidir('cli1', 'sim', gerente)).rejects.toMatchObject({ code: 'VALIDATION_ERROR' });
  });

  // Quem troca de telefone volta para aprovação e pode já ter visita ou venda: apagar dava erro 500.
  test.each([
    ['venda', { vendas: 1, agendamentos: 0 }],
    ['visita', { vendas: 0, agendamentos: 2 }],
  ])('recusar cliente que já tem %s explica o motivo e não apaga; aprovar funciona', async (palavra, vinculos) => {
    const { service, clienteRepository, avisos } = preparar();
    clienteRepository.contarVinculos.mockResolvedValue(vinculos);
    await expect(service.decidir('cli1', false, gerente)).rejects.toMatchObject({ code: 'CONFLICT', message: expect.stringContaining(palavra) });
    expect(clienteRepository.recusar).not.toHaveBeenCalled();
    expect(avisos.avisarClienteDecidido).not.toHaveBeenCalled();
    await expect(service.decidir('cli1', true, gerente)).resolves.toEqual({ aprovado: true });
  });

  test('barra outra equipe, cliente que não existe e quem já foi decidido', async () => {
    await expect(preparar({ ...linha, corretor: { id: 'c9' } }).service.decidir('cli1', true, gerente)).rejects.toMatchObject({ code: 'FORBIDDEN' });
    await expect(preparar(null).service.decidir('cli1', true, gerente)).rejects.toMatchObject({ code: 'NOT_FOUND' });
    const decidido = preparar();
    decidido.clienteRepository.aprovar.mockResolvedValue(false);
    await expect(decidido.service.decidir('cli1', true, gerente)).rejects.toMatchObject({ code: 'CONFLICT' });
    expect(decidido.avisos.avisarClienteDecidido).not.toHaveBeenCalled();
  });
});
