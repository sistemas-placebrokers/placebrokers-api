'use strict';

const { BaseService } = require('./baseService');

const gerente = { id: 'g1', cargo: 'gerente' };
const diretor = { id: 'd1', cargo: 'diretor', diretoria_id: 'dir1' };
const dados = { campanha: ' Feirão ', segmento: 'mcmv', de: '2026-01-01', ate: '2026-12-31' };

function preparar() {
  const baseRepository = {
    gerar: jest.fn().mockResolvedValue({ id: 'b1', leads: [{ nome: 'Maria' }] }),
    listarGeradasPor: jest.fn().mockResolvedValue([
      { id: 'b1', campanha: 'Feirão', segmento: 'mcmv', de: '2026-01-01', ate: '2026-12-31', total: 1, gerada_em: 'x', empreendimento: null, autor: { nome: 'Gil' } },
    ]),
  };
  const equipeRepository = {
    listarTimesDoGerente: jest.fn().mockResolvedValue([{ id: 't1', gerente_id: 'g1' }]),
    listarTimesPorDiretoria: jest.fn().mockResolvedValue([{ id: 't1', gerente_id: 'g1' }, { id: 't2', gerente_id: null }]),
    listarMembrosPorEquipes: jest.fn((ids) => Promise.resolve(ids.map((id) => ({ id: `c-${id}` })))),
  };
  return { baseRepository, equipeRepository, service: new BaseService({ baseRepository, equipeRepository }) };
}

test('gerente gera só com os corretores da equipe; diretor, com os da diretoria', async () => {
  const { service, baseRepository } = preparar();
  await expect(service.gerar(dados, gerente)).resolves.toEqual({ id: 'b1', leads: [{ nome: 'Maria' }] });
  expect(baseRepository.gerar).toHaveBeenLastCalledWith({
    usuarioId: 'g1', corretorIds: ['c-t1'], campanha: 'Feirão', empreendimentoId: null, segmento: 'mcmv', de: '2026-01-01', ate: '2026-12-31',
  });
  await service.gerar(dados, diretor);
  expect(baseRepository.gerar.mock.lastCall[0].corretorIds).toEqual(['c-t1', 'c-t2']);
});

test('diretor sem diretoria não alcança corretor nenhum', async () => {
  const { service, baseRepository, equipeRepository } = preparar();
  await service.gerar(dados, { id: 'd2', cargo: 'diretor', diretoria_id: null });
  expect(equipeRepository.listarTimesPorDiretoria).not.toHaveBeenCalled();
  expect(baseRepository.gerar.mock.lastCall[0].corretorIds).toEqual([]);
});

test('confere campanha, foco (um dos dois) e período', async () => {
  const { service, baseRepository } = preparar();
  const erro = await service.gerar({ campanha: ' ', de: '2026-02-30' }, gerente).catch((e) => e);
  expect(erro.statusCode).toBe(400);
  expect(Object.keys(erro.fieldErrors).sort()).toEqual(['ate', 'campanha', 'de', 'foco']);
  await expect(service.gerar({ ...dados, empreendimentoId: 'e1' }, gerente)).rejects.toMatchObject({ fieldErrors: { foco: expect.any(String) } });
  await expect(service.gerar({ ...dados, ate: '2025-01-01' }, gerente)).rejects.toMatchObject({ fieldErrors: { ate: expect.any(String) } });
  expect(baseRepository.gerar).not.toHaveBeenCalled();
});

test('lista: gerente vê as dele; diretor vê também as dos gerentes da diretoria', async () => {
  const { service, baseRepository } = preparar();
  await expect(service.listar(gerente)).resolves.toEqual([
    { id: 'b1', campanha: 'Feirão', empreendimento: null, segmento: 'mcmv', de: '2026-01-01', ate: '2026-12-31', total: 1, geradaEm: 'x', geradaPor: 'Gil' },
  ]);
  expect(baseRepository.listarGeradasPor).toHaveBeenLastCalledWith(['g1']);
  await service.listar(diretor);
  expect(baseRepository.listarGeradasPor).toHaveBeenLastCalledWith(['d1', 'g1']);
});
