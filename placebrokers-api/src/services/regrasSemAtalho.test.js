'use strict';

// Atalhos que davam para burlar uma regra (varredura de 23/12/2026). Cada teste tenta um deles.

const { AgendamentoService } = require('./agendamentoService');
const { ClienteService } = require('./clienteservice');
const { LeadAtividadeService } = require('./leadAtividadeService');
const { LeadService } = require('./leadService');
const { VendaService } = require('./vendaservice');

const corretor = { id: 'c1', cargo: 'corretor' };
const admin = { id: 'a1', cargo: 'admin' };
const emHoras = (h) => new Date(Date.now() + h * 3600000).toISOString();

describe('visita que não aconteceu não entra no desempenho', () => {
  const visita = { id: 'v1', tipo: 'visita_imovel', status: 'agendado', data_hora: emHoras(24), corretor: { id: 'c1' }, cliente: { id: 'k1' }, empreendimento: { id: 'e1' } };
  const nova = { tipo: 'visita_imovel', clienteId: 'k1', corretorId: 'c1', empreendimentoId: 'e1' };
  const montar = (atual = visita) => {
    const r = {
      buscarPorId: jest.fn().mockResolvedValue(atual),
      listarPorCorretorEData: jest.fn().mockResolvedValue([]),
      criar: jest.fn().mockResolvedValue(atual),
      remarcar: jest.fn().mockResolvedValue(atual),
      atualizarStatus: jest.fn().mockResolvedValue(atual),
      excluir: jest.fn().mockResolvedValue(true),
    };
    return { r, s: new AgendamentoService({ agendamentoRepository: r }) };
  };

  test('o corretor não cria nem remarca para um horário que já passou', async () => {
    const { r, s } = montar();
    await expect(s.criar({ ...nova, dataHora: emHoras(-24) }, corretor)).rejects.toMatchObject({ statusCode: 400 });
    await expect(s.remarcar('v1', emHoras(-24), corretor)).rejects.toMatchObject({ statusCode: 400 });
    await expect(s.atualizar('v1', { dataHora: emHoras(-24), status: 'realizado' }, corretor)).rejects.toMatchObject({ statusCode: 400 });
    expect(r.criar).not.toHaveBeenCalled();
    expect(r.remarcar).not.toHaveBeenCalled();
  });

  test('horário futuro continua valendo, e o admin pode lançar o que já passou', async () => {
    const { r, s } = montar();
    await s.criar({ ...nova, dataHora: emHoras(2) }, corretor);
    await s.criar({ ...nova, dataHora: emHoras(-24) }, admin);
    expect(r.criar).toHaveBeenCalledTimes(2);
  });

  test('visita realizada não muda de data nem de situação pelo corretor', async () => {
    const { s } = montar({ ...visita, status: 'realizado', data_hora: emHoras(-3) });
    await expect(s.remarcar('v1', emHoras(5), corretor)).rejects.toMatchObject({ statusCode: 409 });
    await expect(s.atualizarStatus('v1', 'cancelado', { motivoCancelamento: 'x' }, corretor)).rejects.toMatchObject({ statusCode: 409 });
    await expect(s.atualizarStatus('v1', 'agendado', {}, admin)).resolves.toBeDefined();
  });

  test('compromisso que passou, foi cancelado ou teve falta fica no histórico', async () => {
    for (const atual of [{ ...visita, data_hora: emHoras(-2) }, { ...visita, status: 'cancelado' }, { ...visita, status: 'nao_compareceu' }]) {
      const { r, s } = montar(atual);
      await expect(s.excluir('v1', corretor)).rejects.toMatchObject({ statusCode: 409 });
      expect(r.excluir).not.toHaveBeenCalled();
    }
    const { r, s } = montar();
    await s.excluir('v1', corretor);
    expect(r.excluir).toHaveBeenCalled();
  });
});

describe('contato do lead da Place', () => {
  const lead = { id: 'l1', nome: 'Ana', telefone: '81911110001', email: null, origem: 'site', status: 'em_atendimento', corretor: { id: 'c1' }, criado_em: emHoras(-90), atribuido_em: emHoras(-90) };
  const montar = (atual = lead, extra = {}) => {
    const r = {
      buscarPorId: jest.fn().mockResolvedValue(atual),
      buscarPorContato: jest.fn().mockResolvedValue(null),
      atualizarDados: jest.fn().mockImplementation(async (id, d) => ({ ...atual, ...d })),
      atualizarStatus: jest.fn().mockResolvedValue(atual),
      criarDoCorretor: jest.fn(),
      ...extra,
    };
    return { r, s: new LeadService({ leadRepository: r, clienteRepository: { buscarPorContato: jest.fn().mockResolvedValue(null) } }) };
  };

  test('o corretor não troca o telefone (o próximo corretor ficaria sem o cliente)', async () => {
    const { r, s } = montar();
    await expect(s.atualizarDados('l1', { telefone: '81922220002' }, corretor)).rejects.toMatchObject({ statusCode: 403 });
    expect(r.atualizarDados).not.toHaveBeenCalled();
  });

  test('completa o e-mail que faltava e mantém o mesmo telefone; o admin troca', async () => {
    const { r, s } = montar();
    await s.atualizarDados('l1', { email: 'ana@exemplo.invalid', telefone: '(81) 91111-0001' }, corretor);
    await s.atualizarDados('l1', { telefone: '81922220002' }, admin);
    expect(r.atualizarDados).toHaveBeenCalledTimes(2);
  });

  test('no lead que ele mesmo captou, o corretor corrige o telefone', async () => {
    const { r, s } = montar({ ...lead, origem: 'corretor' });
    await s.atualizarDados('l1', { telefone: '81922220002' }, corretor);
    expect(r.atualizarDados).toHaveBeenCalled();
  });

  test('lead convertido não volta para a fila pelo corretor', async () => {
    const { r, s } = montar({ ...lead, status: 'convertido' });
    await expect(s.atualizarStatus('l1', 'em_atendimento', corretor)).rejects.toMatchObject({ statusCode: 409 });
    expect(r.atualizarStatus).not.toHaveBeenCalled();
  });

  test('número marcado como errado não volta como lead nem como cliente próprio', async () => {
    const foiNumeroErrado = jest.fn().mockResolvedValue(true);
    const { r, s } = montar(null, { foiNumeroErrado });
    const dados = { nome: 'Ana', telefone: '81911110001' };
    await expect(s.criarDoCorretor(dados, corretor)).rejects.toMatchObject({ statusCode: 409 });
    expect(r.criarDoCorretor).not.toHaveBeenCalled();

    const clienteRepository = { buscarPorContato: jest.fn().mockResolvedValue(null), criar: jest.fn().mockResolvedValue({ id: 'k1', nome: 'Ana' }) };
    const clientes = new ClienteService({ clienteRepository, leadRepository: { foiNumeroErrado, buscarPorContato: jest.fn().mockResolvedValue(null) } });
    await expect(clientes.criar(dados, corretor)).rejects.toMatchObject({ statusCode: 409 });
    await clientes.criar({ ...dados, corretorId: 'c1' }, admin);
    expect(clienteRepository.criar).toHaveBeenCalledTimes(1);
  });
});

test('retorno marcado para o passado é recusado', async () => {
  const atividadeRepository = { criar: jest.fn() };
  const s = new LeadAtividadeService({ leadRepository: { buscarPorId: jest.fn().mockResolvedValue({ id: 'l1', corretor: { id: 'c1' } }) }, atividadeRepository });
  await expect(s.registrar('l1', corretor, { tipo: 'observacao', proximoContatoEm: emHoras(-1) })).rejects.toMatchObject({ code: 'VALIDATION_ERROR' });
  expect(atividadeRepository.criar).not.toHaveBeenCalled();
});

test('o gerente confirma o valor que viu: se o corretor mudou a venda, ele confere de novo', async () => {
  const vendaRepository = {
    buscarPorId: jest.fn().mockResolvedValue({ id: 'v1', corretor_id: 'c1', status: 'pendente', valor: '900000.00' }),
    atualizar: jest.fn().mockResolvedValue({ id: 'v1' }),
    converterLeadDoCliente: jest.fn(),
  };
  const s = new VendaService({ vendaRepository, equipeRepository: {}, clienteRepository: {} });
  await expect(s.decidir('v1', 'confirmada', admin, 200000)).rejects.toMatchObject({ statusCode: 409 });
  expect(vendaRepository.atualizar).not.toHaveBeenCalled();
  await s.decidir('v1', 'confirmada', admin, 900000);
  expect(vendaRepository.atualizar).toHaveBeenCalled();
});
