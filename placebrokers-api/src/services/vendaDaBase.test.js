'use strict';

const { VendaService } = require('./vendaservice');

const gerente = { id: 'g1', cargo: 'gerente' };
const hoje = new Date(Date.now() - 3 * 60 * 60 * 1000).toISOString().slice(0, 10);
const dados = { nome: ' Maria Souza ', telefone: '(81) 99999-8888', empreendimentoId: 'e1', valor: 210000, corretorId: 'c1', dataVenda: hoje };

function preparar({ erro } = {}) {
  const vendaRepository = {
    registrarDaBase: erro ? jest.fn().mockRejectedValue(erro) : jest.fn().mockResolvedValue('v1'),
    buscarPorId: jest.fn().mockResolvedValue({ id: 'v1', corretor_anterior: { nome: 'Ana' } }),
    listarPerdidas: jest.fn().mockResolvedValue([
      { id: 'v1', valor: 210000, data_venda: hoje, criado_em: 'x', cliente: { nome: 'Maria' }, empreendimento: { nome: 'Emp' }, corretor: { nome: 'Bruno' }, gerente: { nome: 'Gil' } },
    ]),
  };
  const equipeRepository = {
    listarTimesDoGerente: jest.fn().mockResolvedValue([{ id: 't1' }]),
    listarMembrosPorEquipes: jest.fn().mockResolvedValue([{ id: 'c1', ativo: true }, { id: 'c2', ativo: false }]),
  };
  return { vendaRepository, service: new VendaService({ vendaRepository, equipeRepository, clienteRepository: {} }) };
}

test('gerente registra: telefone normalizado, unidade opcional e devolve com quem o cliente estava', async () => {
  const { service, vendaRepository } = preparar();
  await expect(service.registrarDaBase(dados, gerente)).resolves.toMatchObject({ id: 'v1', corretor_anterior: { nome: 'Ana' } });
  expect(vendaRepository.registrarDaBase).toHaveBeenCalledWith({
    gerenteId: 'g1', corretorId: 'c1', nome: 'Maria Souza', telefone: '81999998888', empreendimentoId: 'e1', valor: 210000, unidade: null, dataVenda: hoje,
  });
});

test('confere os campos e só aceita corretor ativo da equipe', async () => {
  const { service, vendaRepository } = preparar();
  const erro = await service.registrarDaBase({ dataVenda: '2999-01-01' }, gerente).catch((e) => e);
  expect(Object.keys(erro.fieldErrors).sort()).toEqual(['corretorId', 'dataVenda', 'empreendimentoId', 'nome', 'telefone', 'valor']);
  await expect(service.registrarDaBase({ ...dados, corretorId: 'c2' }, gerente)).rejects.toMatchObject({ fieldErrors: { corretorId: expect.any(String) } });
  await expect(service.registrarDaBase({ ...dados, corretorId: 'c9' }, gerente)).rejects.toMatchObject({ fieldErrors: { corretorId: expect.any(String) } });
  expect(vendaRepository.registrarDaBase).not.toHaveBeenCalled();
});

test('venda pendente e venda repetida viram 409; imóvel que não existe, 400', async () => {
  for (const [message, texto] of [['PB_VENDA_PENDENTE', 'venda pendente'], ['PB_VENDA_REPETIDA', 'já foi registrada']]) {
    await expect(preparar({ erro: { code: 'P0001', message } }).service.registrarDaBase(dados, gerente)).rejects.toMatchObject({ code: 'CONFLICT', statusCode: 409, message: expect.stringContaining(texto) });
  }
  await expect(preparar({ erro: { code: '23503' } }).service.registrarDaBase(dados, gerente)).rejects.toMatchObject({ code: 'VALIDATION_ERROR' });
});

test('corretor anterior vê quem vendeu, sem o valor', async () => {
  const { service, vendaRepository } = preparar();
  await expect(service.perdidas({ id: 'c1' })).resolves.toEqual([
    { id: 'v1', cliente: 'Maria', empreendimento: 'Emp', dataVenda: hoje, vendidoPor: 'Bruno', gerente: 'Gil' },
  ]);
  expect(vendaRepository.listarPerdidas).toHaveBeenCalledWith('c1');
});
