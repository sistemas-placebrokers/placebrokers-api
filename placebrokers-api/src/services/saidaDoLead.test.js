'use strict';

const { LeadService } = require('./leadService');
const { EmpreendimentoService } = require('./empreendimentoService');
const { LeadAtividadeService } = require('./leadAtividadeService');
const { ClienteService, toPublicCliente } = require('./clienteservice');
const { AgendamentoService } = require('./agendamentoService');
const { VendaService } = require('./vendaservice');
const { PainelLeadsService } = require('./painelLeadsService');

function preparar({ lead = {}, erro } = {}) {
  const leadRepository = {
    buscarPorId: jest.fn().mockResolvedValue({ id: 'l1', status: 'perdido', saida_motivo: 'sem_renda', corretor: { id: 'c1' }, ...lead }),
    marcarSaida: erro ? jest.fn().mockRejectedValue({ message: erro }) : jest.fn().mockResolvedValue(),
    atualizarStatus: jest.fn().mockResolvedValue({ id: 'l1', status: 'em_atendimento' }),
  };
  return { leadRepository, service: new LeadService({ leadRepository, clienteRepository: {} }) };
}

test('gerente marca a saída com um dos cinco motivos', async () => {
  const { service, leadRepository } = preparar();
  await expect(service.marcarSaida('l1', 'sem_renda', { id: 'g1' })).resolves.toMatchObject({ id: 'l1', saidaMotivo: 'sem_renda' });
  expect(leadRepository.marcarSaida).toHaveBeenCalledWith('l1', 'g1', 'sem_renda');
  await expect(service.marcarSaida('l1', 'outro', { id: 'g1' })).rejects.toMatchObject({ statusCode: 400 });
});

test('lead vendido ou com venda pendente não sai', async () => {
  for (const erro of ['PB_LEAD_CONVERTIDO', 'PB_VENDA_PENDENTE']) {
    await expect(preparar({ erro }).service.marcarSaida('l1', 'desistiu', { id: 'g1' })).rejects.toMatchObject({ statusCode: 409 });
  }
});

test('só o gerente reabre: nem o corretor, nem o admin, nem o diretor', async () => {
  const { service, leadRepository } = preparar();
  await expect(service.atualizarStatus('l1', 'em_atendimento', { id: 'c1', cargo: 'corretor' })).rejects.toMatchObject({ statusCode: 409 });
  expect(leadRepository.atualizarStatus).not.toHaveBeenCalled();
  const admin = { id: 'a1', nome: 'Admin', cargo: 'admin' };
  await expect(service.atualizarStatus('l1', 'em_atendimento', admin)).rejects.toMatchObject({ statusCode: 409 });
  await expect(service.atribuirCorretor('l1', 'c2', admin)).rejects.toMatchObject({ statusCode: 409 });
  await expect(service.atribuirCorretor('l1', 'c2', { id: 'd1', cargo: 'diretor' })).rejects.toMatchObject({ statusCode: 409 });
  await expect(service.converterEmCliente('l1')).rejects.toMatchObject({ statusCode: 409 });
  expect(leadRepository.atualizarStatus).not.toHaveBeenCalled();
});

describe('regra final do lead encerrado (24/12/2026)', () => {
  const corretor = { id: 'c1', cargo: 'corretor' };
  const gerente = { id: 'g1', nome: 'Gil', cargo: 'gerente' };
  const encerrado = { id: 'l1', nome: 'Ana', telefone: '81999990000', email: 'ana@exemplo.invalid', status: 'perdido', saida_motivo: 'desistiu', corretor: { id: 'c1' } };

  test('o gerente reabre com outro corretor ou com o mesmo', async () => {
    for (const novo of ['c2', 'c1']) {
      const leadRepository = {
        buscarPorId: jest.fn().mockResolvedValue(encerrado),
        atribuirCorretor: jest.fn().mockResolvedValue({ ...encerrado, corretor: { id: novo, nome: 'Novo' } }),
        atualizarStatus: jest.fn().mockResolvedValue({ ...encerrado, status: 'novo', saida_motivo: null, corretor: { id: novo, nome: 'Novo' } }),
        anotarNoHistorico: jest.fn().mockResolvedValue(),
      };
      const service = new LeadService({ leadRepository, clienteRepository: { moverDoLeadParaCorretor: jest.fn() } });
      await expect(service.atribuirCorretor('l1', novo, gerente)).resolves.toMatchObject({ status: 'novo', saidaMotivo: null, corretor: { id: novo } });
      expect(leadRepository.atribuirCorretor).toHaveBeenCalledWith('l1', novo, undefined);
    }
  });

  test('lead do próprio corretor, reaberto com ele, continua fora do painel', async () => {
    const dele = { ...encerrado, origem: 'corretor', criado_em: '2026-12-01T12:00:00Z', atribuido_em: '2026-12-01T12:00:01Z' };
    const atribuirCorretor = jest.fn().mockResolvedValue({ ...dele, status: 'novo' });
    const leadRepository = { buscarPorId: jest.fn().mockResolvedValue(dele), atribuirCorretor, anotarNoHistorico: jest.fn().mockResolvedValue() };
    const service = new LeadService({ leadRepository, clienteRepository: { moverDoLeadParaCorretor: jest.fn() } });
    await service.atribuirCorretor('l1', 'c1', gerente);
    expect(atribuirCorretor).toHaveBeenLastCalledWith('l1', 'c1', dele.atribuido_em);
    await service.atribuirCorretor('l1', 'c2', gerente);
    expect(atribuirCorretor).toHaveBeenLastCalledWith('l1', 'c2', undefined);
  });

  test('some para o corretor: lead, histórico, cliente, agenda e venda', async () => {
    const leadRepository = { buscarPorId: jest.fn().mockResolvedValue(encerrado) };
    const cliente = (id, lead) => ({ id, nome: id, corretor: { id: 'c1' }, lead });
    const clienteRepository = {
      listarPorCorretor: jest.fn().mockResolvedValue([cliente('Some', encerrado), cliente('Fica', { id: 'l2', status: 'em_atendimento' }), cliente('Sem lead', null)]),
      buscarPorId: jest.fn().mockResolvedValue(cliente('Some', encerrado)),
    };
    const agendamentoRepository = {
      listarPorCorretor: jest.fn().mockResolvedValue([{ id: 'v1', cliente: { id: 'x', lead: { status: 'perdido' } } }, { id: 'v2', cliente: { id: 'y', lead: null } }]),
    };
    const leads = new LeadService({ leadRepository, clienteRepository: {} });
    await expect(leads.buscarPorId('l1', corretor)).rejects.toMatchObject({ statusCode: 409 });
    await expect(leads.atualizarDados('l1', { nome: 'Outra' }, corretor)).rejects.toMatchObject({ statusCode: 409 });
    await expect(leads.excluir('l1', corretor)).rejects.toMatchObject({ statusCode: 409 });
    await expect(new LeadAtividadeService({ leadRepository, atividadeRepository: {} }).listar('l1', corretor)).rejects.toMatchObject({ statusCode: 409 });
    const clientes = new ClienteService({ clienteRepository });
    expect((await clientes.listar(corretor)).map((c) => c.nome)).toEqual(['Fica', 'Sem lead']);
    await expect(clientes.buscarPorId('Some', corretor)).rejects.toMatchObject({ statusCode: 409 });
    expect((await new AgendamentoService({ agendamentoRepository }).listarPorCorretor('c1')).map((a) => a.id)).toEqual(['v2']);
    await expect(new VendaService({ clienteRepository }).criar({ valor: 200000, empreendimentoId: 'e1', clienteId: 'Some' }, corretor)).rejects.toMatchObject({ statusCode: 409 });
  });

  test('o histórico do gerente mostra o encerrado; em "não quer contato", sem telefone nem e-mail', async () => {
    const pediu = { ...encerrado, id: 'l3', saida_motivo: 'nao_quer_contato' };
    const leadRepository = { listarPorCorretores: jest.fn().mockResolvedValue([encerrado, pediu]), listar: jest.fn().mockResolvedValue([pediu]) };
    const service = new LeadService({ leadRepository, clienteRepository: {} });
    const [a, b] = await service.listarPorCorretores(['c1']);
    expect(a).toMatchObject({ status: 'perdido', telefone: '81999990000' });
    expect(b).toMatchObject({ nome: 'Ana', saidaMotivo: 'nao_quer_contato', telefone: null, email: null });
    expect((await service.listar())[0]).toMatchObject({ telefone: null, email: null });
    expect(toPublicCliente({ id: 'x', nome: 'Ana', telefone: '1', email: 'a', lead: pediu })).toMatchObject({ telefone: null, email: null });
    const agendamentoRepository = { listar: jest.fn().mockResolvedValue([{ id: 'v1', cliente: { id: 'x', telefone: '1', lead: pediu } }]) };
    expect((await new AgendamentoService({ agendamentoRepository }).listar())[0].cliente.telefone).toBeNull();
  });

  test('o corretor encerra com "não quer contato"', async () => {
    const aberto = { ...encerrado, status: 'em_atendimento', saida_motivo: null };
    const leadRepository = {
      buscarPorId: jest.fn().mockResolvedValueOnce(aberto).mockResolvedValue({ ...encerrado, saida_motivo: 'nao_quer_contato', saida_por: 'c1' }),
      marcarSaida: jest.fn().mockResolvedValue(),
    };
    const avisos = { avisarLeadEncerrado: jest.fn() };
    const service = new LeadService({ leadRepository, clienteRepository: {}, avisos });
    await service.encerrar('l1', 'nao_quer_contato', corretor);
    expect(leadRepository.marcarSaida).toHaveBeenCalledWith('l1', 'c1', 'nao_quer_contato');
    expect(avisos.avisarLeadEncerrado).toHaveBeenCalledWith(corretor, 'Ana', 'não quer contato');
  });

  test('quem encerrou não vê mais o lead no painel; os outros veem', async () => {
    const painelRepository = {
      listar: jest.fn().mockResolvedValue([{ id: 'l1', nao_volta_para: ['c1'], publicacoes: [{ corretor_anterior_id: 'c2', parado_desde: '2026-12-01', publicado_em: '2026-12-04' }] }]),
      limites: jest.fn().mockResolvedValue({}), proximosFeriados: jest.fn().mockResolvedValue([]), pegosDesde: jest.fn().mockResolvedValue(0),
    };
    const painel = new PainelLeadsService({ painelRepository, leadRepository: {} });
    expect((await painel.listar(corretor)).leads).toEqual([]);
    expect((await painel.listar({ id: 'c3', cargo: 'corretor' })).leads.map((l) => l.id)).toEqual(['l1']);
  });
});

describe('diretoria do empreendimento', () => {
  const linha = { id: 'e1', nome: 'Emp', publicado: true, diretoria_id: 'd1' };
  const criar = () => {
    const empreendimentoRepository = {
      listar: jest.fn().mockResolvedValue([linha]),
      buscarPorId: jest.fn().mockResolvedValue(linha),
      atualizar: jest.fn((id, dados) => Promise.resolve({ ...linha, ...dados })),
    };
    return { empreendimentoRepository, service: new EmpreendimentoService({ empreendimentoRepository, uploadService: {} }) };
  };

  test('só o admin recebe qual diretoria anuncia', async () => {
    const { service } = criar();
    expect((await service.listar({ cargo: 'admin' }))[0].diretoria_id).toBe('d1');
    expect((await service.listar({ cargo: 'corretor' }))[0]).not.toHaveProperty('diretoria_id');
    expect((await service.listar(null))[0]).not.toHaveProperty('diretoria_id');
    expect(await service.buscarPorId('e1', null)).not.toHaveProperty('diretoria_id');
  });

  test('só o admin altera; vazio volta a valer para todas; diretoria que não existe é 400', async () => {
    const { service, empreendimentoRepository } = criar();
    await expect(service.atualizar('e1', { diretoriaId: 'd2' }, { cargo: 'cadastro' })).rejects.toMatchObject({ statusCode: 403 });
    await expect(service.atualizar('e1', { diretoriaId: '' }, { cargo: 'admin' })).resolves.toMatchObject({ diretoria_id: null });
    empreendimentoRepository.atualizar.mockRejectedValue({ code: '23503' });
    await expect(service.atualizar('e1', { diretoriaId: 'd9' }, { cargo: 'admin' })).rejects.toMatchObject({ statusCode: 400 });
  });
});
