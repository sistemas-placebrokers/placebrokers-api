'use strict';

const { PainelDesempenhoService, calcularPainel, resolverPeriodo } = require('./painelDesempenho');

const EQ_A = '11111111-1111-4111-8111-111111111111';
const EQ_B = '22222222-2222-4222-8222-222222222222';
const C1 = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
const C2 = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
const C3 = 'cccccccc-cccc-4ccc-8ccc-cccccccccccc';
// 21/12/2026 às 15h de Recife.
const AGORA = new Date('2026-12-21T18:00:00Z');

const membros = [
  { id: C1, nome: 'Ana', cargo: 'corretor', status: 'aprovado', ativo: true, equipe_id: EQ_A },
  { id: C2, nome: 'Bruno', cargo: 'corretor', status: 'aprovado', ativo: true, equipe_id: EQ_A },
  { id: C3, nome: 'Carla', cargo: 'corretor', status: 'aprovado', ativo: false, equipe_id: EQ_B },
];
const equipes = [{ id: EQ_A, nome: 'Power House', gerente_id: 'g-a' }, { id: EQ_B, nome: 'Águia', gerente_id: 'g-b' }];

describe('resolverPeriodo', () => {
  test('sem filtro: últimos 30 dias de Recife e os 30 anteriores', () => {
    const p = resolverPeriodo({}, AGORA);
    expect(p.atual).toMatchObject({ de: '2026-11-22', ate: '2026-12-21' });
    expect(p.anterior).toMatchObject({ de: '2026-10-23', ate: '2026-11-21' });
    expect(p.atual.desde.toISOString()).toBe('2026-11-22T03:00:00.000Z');
    expect(p.atual.antes.toISOString()).toBe('2026-12-22T03:00:00.000Z');
  });

  test('mês fechado: o anterior tem o mesmo número de dias', () => {
    const p = resolverPeriodo({ de: '2026-11-01', ate: '2026-11-30' }, AGORA);
    expect(p.dias).toBe(30);
    expect(p.anterior).toMatchObject({ de: '2026-10-02', ate: '2026-10-31' });
  });

  test.each([
    [{ de: '2026-13-01', ate: '2026-12-01' }, 'de'],
    [{ de: '2026-12-10', ate: '2026-12-01' }, 'de'],
    [{ de: '2025-01-01', ate: '2026-12-01' }, 'de'],
    [{ ate: '21/12/2026' }, 'ate'],
  ])('período inválido %o', (filtro, campo) => {
    expect(() => resolverPeriodo(filtro, AGORA)).toThrow(expect.objectContaining({ statusCode: 400, fieldErrors: expect.objectContaining({ [campo]: expect.any(String) }) }));
  });
});

describe('calcularPainel', () => {
  const periodo = resolverPeriodo({ de: '2026-12-01', ate: '2026-12-10' }, AGORA); // anterior: 21 a 30/11
  const dados = {
    leads: [
      // Ana: 4 no período (um repassado, pela data do repasse), 1 no anterior
      { corretor_id: C1, criado_em: '2026-12-02T12:00:00Z', atribuido_em: null },
      { corretor_id: C1, criado_em: '2026-12-03T12:00:00Z', atribuido_em: null },
      { corretor_id: C1, criado_em: '2026-12-04T12:00:00Z', atribuido_em: null },
      { corretor_id: C1, criado_em: '2026-11-15T12:00:00Z', atribuido_em: '2026-12-05T12:00:00Z' },
      { corretor_id: C1, criado_em: '2026-11-25T12:00:00Z', atribuido_em: null },
      // Bruno: 2 no período; um às 23h30 de 10/12 em Recife ainda conta
      { corretor_id: C2, criado_em: '2026-12-06T12:00:00Z', atribuido_em: null },
      { corretor_id: C2, criado_em: '2026-12-11T02:30:00Z', atribuido_em: null },
      // 00h30 de 11/12 em Recife: fora
      { corretor_id: C2, criado_em: '2026-12-11T03:30:00Z', atribuido_em: null },
    ],
    entregas: [
      { corretor_id: C1, entregue_em: '2026-12-02T12:00:00Z', aceito_em: '2026-12-02T12:02:00Z' },
      { corretor_id: C1, entregue_em: '2026-12-03T12:00:00Z', aceito_em: '2026-12-03T12:06:00Z' },
      { corretor_id: C1, entregue_em: '2026-12-04T12:00:00Z', aceito_em: '2026-12-04T12:09:00Z' },
      { corretor_id: C2, entregue_em: '2026-11-25T12:00:00Z', aceito_em: '2026-11-25T12:04:00Z' },
    ],
    visitas: [
      { corretor_id: C1, cliente_id: 'cli-1', data_hora: '2026-12-05T15:00:00Z' },
      { corretor_id: C1, cliente_id: 'cli-2', data_hora: '2026-12-06T15:00:00Z' },
      { corretor_id: C2, cliente_id: 'cli-3', data_hora: '2026-12-07T15:00:00Z' },
    ],
    vendas: [
      { corretor_id: C2, cliente_id: 'cli-3', valor: 250000, criado_em: '2026-11-20T12:00:00Z', confirmado_em: '2026-12-08T12:00:00Z' },
      { corretor_id: C1, cliente_id: 'cli-1', valor: 180000, criado_em: '2026-12-09T12:00:00Z', confirmado_em: null },
      { corretor_id: C1, cliente_id: 'cli-0', valor: 200000, criado_em: '2026-11-22T12:00:00Z', confirmado_em: '2026-11-23T12:00:00Z' },
    ],
  };
  const r = calcularPainel({ membros, equipes, dados, periodo });
  const ana = r.corretores.find((c) => c.id === C1);
  const bruno = r.corretores.find((c) => c.id === C2);

  test('indicadores do corretor no período', () => {
    expect(ana.atual).toEqual({
      leadsRecebidos: 4, aceites: 3, tempoAceiteMin: 6, visitas: 2, vendas: 1, vgv: 180000,
      conversaoLeadVisita: 50, conversaoVisitaVenda: 50, conversaoLeadVenda: 0,
    });
    expect(bruno.atual).toMatchObject({ leadsRecebidos: 2, aceites: 0, tempoAceiteMin: null, visitas: 1, vendas: 1, vgv: 250000, conversaoVisitaVenda: 100 });
  });

  test('venda sem visita não infla a conversão: ela nunca passa de 100%', () => {
    const venda = (cliente_id) => ({ corretor_id: C1, cliente_id, valor: 100000, criado_em: '2026-12-05T12:00:00Z', confirmado_em: '2026-12-08T12:00:00Z' });
    const visita = (cliente_id) => ({ corretor_id: C1, cliente_id, data_hora: '2026-12-05T15:00:00Z' });
    const painel = calcularPainel({ membros, equipes, periodo, dados: { leads: [], entregas: [], visitas: [visita('a'), visita('a'), visita('b')], vendas: [venda('a'), venda('da-base'), venda('da-base-2')] } });
    expect(painel.total.atual).toMatchObject({ visitas: 3, vendas: 3, conversaoVisitaVenda: 50 });
  });

  test('lead → venda: dos leads recebidos no período, quantos compraram, com ou sem visita', () => {
    const lead = (dia, comprou) => ({ corretor_id: C1, criado_em: `2026-12-0${dia}T12:00:00Z`, atribuido_em: null, comprou });
    const painel = calcularPainel({ membros, equipes, periodo, dados: { leads: [lead(1, true), lead(2, false), lead(3, false), lead(4, false)], entregas: [], visitas: [], vendas: [] } });
    expect(painel.total.atual).toMatchObject({ conversaoLeadVenda: 25, conversaoVisitaVenda: null });
    expect(painel.total.anterior.conversaoLeadVenda).toBeNull();
  });

  test('comparação com o período anterior', () => {
    expect(ana.anterior).toMatchObject({ leadsRecebidos: 1, vendas: 1, vgv: 200000, visitas: 0, conversaoVisitaVenda: null });
    expect(bruno.anterior).toMatchObject({ aceites: 1, tempoAceiteMin: 4 });
  });

  test('ranking por VGV, com posição', () => {
    expect(r.corretores.map((c) => [c.nome, c.posicao])).toEqual([['Bruno', 1], ['Ana', 2], ['Carla', 3]]);
    expect(r.corretores[2]).toMatchObject({ ativo: false, equipe: { id: EQ_B, nome: 'Águia' } });
  });

  test('equipes somam os corretores e também têm ranking', () => {
    expect(r.equipes[0]).toMatchObject({ id: EQ_A, posicao: 1, corretores: 2, atual: { leadsRecebidos: 6, vendas: 2, vgv: 430000, visitas: 3 } });
    expect(r.equipes[1]).toMatchObject({ id: EQ_B, posicao: 2, atual: { vgv: 0, conversaoLeadVisita: null } });
    expect(r.total.atual.vgv).toBe(430000);
    expect(r.periodo).toEqual({ de: '2026-12-01', ate: '2026-12-10', dias: 10 });
    expect(r.anterior).toEqual({ de: '2026-11-21', ate: '2026-11-30' });
  });
});

describe('PainelDesempenhoService: quem vê o quê', () => {
  let equipeRepository;
  let desempenhoRepository;
  let service;
  beforeEach(() => {
    equipeRepository = {
      listar: jest.fn().mockResolvedValue([...membros, { id: 'x', nome: 'Pendente', cargo: 'corretor', status: 'pendente', equipe_id: EQ_A }]),
      listarTimes: jest.fn().mockResolvedValue(equipes),
      listarTimesDoGerente: jest.fn().mockResolvedValue([equipes[0]]),
      listarTimesPorDiretoria: jest.fn().mockResolvedValue([equipes[1]]),
      listarMembrosPorEquipes: jest.fn(async (ids) => membros.filter((m) => ids.includes(m.equipe_id))),
      buscarPorId: jest.fn(async (id) => membros.find((m) => m.id === id) ?? null),
    };
    desempenhoRepository = { carregarPainel: jest.fn().mockResolvedValue({ leads: [], entregas: [], visitas: [], vendas: [] }) };
    service = new PainelDesempenhoService({ equipeRepository, desempenhoRepository, relogio: () => AGORA });
  });

  test('admin vê todas as equipes e todos os corretores aprovados', async () => {
    const r = await service.painel({ id: 'adm', cargo: 'admin' });
    expect(r.equipes.map((e) => e.id).sort()).toEqual([EQ_A, EQ_B].sort());
    expect(r.corretores).toHaveLength(3);
    expect(desempenhoRepository.carregarPainel).toHaveBeenCalledWith(
      expect.arrayContaining([C1, C2, C3]), '2026-10-23T03:00:00.000Z', '2026-12-22T03:00:00.000Z',
    );
  });

  test('gerente vê só a própria equipe', async () => {
    const r = await service.painel({ id: 'g-a', cargo: 'gerente' });
    expect(r.equipes.map((e) => e.id)).toEqual([EQ_A]);
    expect(r.corretores.map((c) => c.id).sort()).toEqual([C1, C2].sort());
  });

  test('gerente pedindo outra equipe ou corretor de outra equipe recebe 403', async () => {
    await expect(service.painel({ id: 'g-a', cargo: 'gerente' }, { equipeId: EQ_B })).rejects.toMatchObject({ statusCode: 403 });
    await expect(service.painel({ id: 'g-a', cargo: 'gerente' }, { corretorId: C3 })).rejects.toMatchObject({ statusCode: 403 });
    expect(desempenhoRepository.carregarPainel).not.toHaveBeenCalled();
  });

  test('gerente filtrando um corretor da equipe', async () => {
    const r = await service.painel({ id: 'g-a', cargo: 'gerente' }, { corretorId: C2 });
    expect(r.corretores.map((c) => c.id)).toEqual([C2]);
    expect(desempenhoRepository.carregarPainel.mock.calls[0][0]).toEqual([C2]);
  });

  test('diretor vê só as equipes da diretoria dele; sem diretoria, 403', async () => {
    const r = await service.painel({ id: 'd', cargo: 'diretor', diretoria_id: 'dir-1' });
    expect(equipeRepository.listarTimesPorDiretoria).toHaveBeenCalledWith('dir-1');
    expect(r.equipes.map((e) => e.id)).toEqual([EQ_B]);
    await expect(service.painel({ id: 'd', cargo: 'diretor' })).rejects.toMatchObject({ statusCode: 403 });
  });

  test('corretor vê só os próprios números, sem equipe nem colegas', async () => {
    const r = await service.painel({ id: C1, cargo: 'corretor' });
    expect(r.corretores.map((c) => c.id)).toEqual([C1]);
    expect(r.equipes).toEqual([]);
    expect(desempenhoRepository.carregarPainel.mock.calls[0][0]).toEqual([C1]);
    await expect(service.painel({ id: C1, cargo: 'corretor' }, { corretorId: C2 })).rejects.toMatchObject({ statusCode: 403 });
    await expect(service.painel({ id: C1, cargo: 'corretor' }, { equipeId: EQ_A })).rejects.toMatchObject({ statusCode: 403 });
  });

  test('outros cargos e filtros mal formados', async () => {
    await expect(service.painel({ id: 'r', cargo: 'recepcao' })).rejects.toMatchObject({ statusCode: 403 });
    await expect(service.painel({ id: 'adm', cargo: 'admin' }, { equipeId: 'abc' })).rejects.toMatchObject({ statusCode: 400 });
  });
});
