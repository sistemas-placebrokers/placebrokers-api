'use strict';

const { LeadService } = require('./leadService');

const contato = { nome: 'Ana', email: 'ana@x.com', telefone: '81999998888' };

test('lead do site sem empreendimento leva o segmento; segmento desconhecido é recusado', async () => {
  const leadRepository = { registrarDoSite: jest.fn().mockResolvedValue({ leadId: 'l1', repetido: false }) };
  const service = new LeadService({ leadRepository, clienteRepository: {} });
  await service.criar({ ...contato, segmento: 'mcmv' });
  expect(leadRepository.registrarDoSite).toHaveBeenLastCalledWith(expect.objectContaining({ empreendimentoId: null, segmento: 'mcmv' }));
  await service.criar(contato);
  expect(leadRepository.registrarDoSite).toHaveBeenLastCalledWith(expect.objectContaining({ segmento: null }));
  await expect(service.criar({ ...contato, segmento: 'luxo' })).rejects.toMatchObject({ fieldErrors: { segmento: expect.any(String) } });
});

describe('histórico do repasse', () => {
  const preparar = (row) => {
    const leadRepository = { buscarPorId: jest.fn().mockResolvedValue(row), atribuirCorretor: jest.fn().mockResolvedValue(row), anotarNoHistorico: jest.fn().mockResolvedValue() };
    const clienteRepository = { moverDoLeadParaCorretor: jest.fn() };
    return { leadRepository, service: new LeadService({ leadRepository, clienteRepository }) };
  };
  const dora = { id: 'd1', nome: 'Dora', cargo: 'diretor' };

  test('guarda para quem foi e quem passou', async () => {
    const { service, leadRepository } = preparar({ id: 'l1', corretor: { id: 'c1', nome: 'Bruno' } });
    await service.atribuirCorretor('l1', 'c1', dora);
    expect(leadRepository.anotarNoHistorico).toHaveBeenCalledWith('l1', 'd1', 'Lead passado para Bruno por Dora (diretor).');
  });

  test('admin que tira o corretor também fica registrado', async () => {
    const { service, leadRepository } = preparar({ id: 'l1', corretor: null });
    await service.atribuirCorretor('l1', null, { id: 'a1', nome: 'Adão', cargo: 'admin' });
    expect(leadRepository.anotarNoHistorico).toHaveBeenCalledWith('l1', 'a1', 'Lead retirado do corretor por Adão (admin).');
  });

  test('falha só na anotação não desfaz nem esconde o repasse', async () => {
    const { service, leadRepository } = preparar({ id: 'l1', corretor: { id: 'c1', nome: 'Bruno' } });
    const erro = jest.spyOn(console, 'error').mockImplementation(() => {});
    leadRepository.anotarNoHistorico.mockRejectedValue(new Error('fora'));
    await expect(service.atribuirCorretor('l1', 'c1', dora)).resolves.toMatchObject({ corretor: { nome: 'Bruno' } });
    expect(erro).toHaveBeenCalled();
    erro.mockRestore();
  });
});
