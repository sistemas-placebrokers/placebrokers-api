'use strict';

// Painel de leads parados. A contagem, os lotes e o "Peguei" são do banco
// (migração 20261222_lead_parado_painel.sql, testada em src/db/tests); aqui fica a parte da API.
const fs = require('fs');
const path = require('path');
const { PainelLeadsService } = require('./painelLeadsService');
const { LeadService, toPublicLead } = require('./leadService');
const { LeadAtividadeService, NOTA_PADRAO_RETORNO } = require('./leadAtividadeService');
const { NotificacaoService } = require('./notificacaoService');

const corretor = { id: 'c1', cargo: 'corretor' };
const diretor = { id: 'd1', cargo: 'diretor' };
const publicacao = (extra = {}) => ({ corretor_anterior_id: 'c9', parado_desde: '2026-12-18T13:00:00Z', publicado_em: '2026-12-22T11:00:00Z', ...extra });
const noPainel = (id, publicacoes) => ({ id, empreendimento: { id: 'e1', nome: 'Mar Azul', bairro: 'Boa Viagem', cidade: 'Recife', uf: 'PE' }, publicacoes });

function montar({ rows = [], resultado = 'pego' } = {}) {
  const painelRepository = {
    listar: jest.fn().mockResolvedValue(rows),
    limites: jest.fn().mockResolvedValue({ painel_limite_dia: 20, painel_limite_corretor: 2 }),
    proximosFeriados: jest.fn().mockResolvedValue(['2026-12-25']),
    pegosDesde: jest.fn().mockResolvedValue(1),
    pegar: jest.fn().mockResolvedValue(resultado),
    salvarLimites: jest.fn().mockImplementation(async ({ dia, corretor: c }) => ({ painel_limite_dia: dia, painel_limite_corretor: c })),
  };
  const leadRepository = { buscarPorId: jest.fn().mockResolvedValue({ id: 'l1', nome: 'Rita Alves', telefone: '81988887777', status: 'em_atendimento', criado_em: 'x', corretor: { id: 'c1', nome: 'Bruno' } }) };
  // 23h30 de segunda em Recife já é terça em UTC: o limite do dia é o de Recife.
  const service = new PainelLeadsService({ painelRepository, leadRepository, relogio: () => new Date('2026-12-22T02:30:00Z') });
  return { service, painelRepository, leadRepository };
}

describe('lista do painel', () => {
  test('a consulta e a resposta não têm nome, telefone, e-mail nem mensagem do cliente (LGPD)', async () => {
    const fonte = fs.readFileSync(path.join(__dirname, '../repositories/painelLeadsRepository.js'), 'utf8');
    const consulta = fonte.match(/\.select\('(id, [^']*empreendimento[^']+)'\)/)[1];
    expect(consulta.replace(/empreendimento:empreendimentos \([^)]*\)/, '')).not.toMatch(/nome|telefone|email|mensagem/);

    const { service } = montar({ rows: [{ ...noPainel('l1', [publicacao()]), nome: 'Rita Alves', telefone: '81988887777', email: 'rita@email.com', mensagem: 'Oi' }] });
    for (const usuario of [corretor, diretor]) {
      expect(JSON.stringify(await service.listar(usuario))).not.toMatch(/Rita|8198888|rita@|mensagem/);
    }
  });

  test('parados há mais tempo primeiro, com os limites e quantos o corretor já pegou hoje', async () => {
    const { service, painelRepository } = montar({ rows: [
      noPainel('novo', [publicacao({ parado_desde: '2026-12-18T20:00:00Z' })]),
      // Segunda vez no painel: vale a publicação mais recente.
      noPainel('antigo', [publicacao({ corretor_anterior_id: 'c8', parado_desde: '2026-12-01T10:00:00Z', publicado_em: '2026-12-05T11:00:00Z' }), publicacao()]),
    ] });
    const r = await service.listar(corretor);
    expect(r.leads.map((l) => [l.id, l.paradoDesde])).toEqual([['antigo', '2026-12-18T13:00:00Z'], ['novo', '2026-12-18T20:00:00Z']]);
    expect(r).toMatchObject({ limites: { dia: 20, corretor: 2 }, feriados: ['2026-12-25'], pegosHoje: 1 });
    expect(painelRepository.proximosFeriados).toHaveBeenCalledWith('2026-12-21');
    expect(painelRepository.pegosDesde).toHaveBeenCalledWith('c1', '2026-12-21T00:00:00-03:00');
  });
});

test('o corretor não vê o lead que já esteve com ele, nem o que ele encerrou; a gestão continua vendo', async () => {
  const rows = [
    noPainel('perdeu', [publicacao({ corretor_anterior_id: 'c1' })]),
    noPainel('perdeu-antes', [publicacao({ corretor_anterior_id: 'c1', publicado_em: '2026-12-01T11:00:00Z' }), publicacao()]),
    { ...noPainel('encerrou', [publicacao()]), nao_volta_para: ['c1'] },
    noPainel('livre', [publicacao()]),
  ];
  expect((await montar({ rows }).service.listar(corretor)).leads.map((l) => l.id)).toEqual(['livre']);
  expect((await montar({ rows }).service.listar(diretor)).leads).toHaveLength(4);
});

test('gerente acompanha a lista, com os leads que saíram da equipe dele marcados e sem os dados do cliente', async () => {
  const { painelRepository, leadRepository } = montar({ rows: [noPainel('meu', [publicacao()]), noPainel('outro', [publicacao({ corretor_anterior_id: 'c7' })])] });
  const equipeRepository = { listarTimesDoGerente: jest.fn().mockResolvedValue([{ id: 'eq1' }]), listarMembrosPorEquipes: jest.fn().mockResolvedValue([{ id: 'c9', nome: 'Rui' }]) };
  const r = await new PainelLeadsService({ painelRepository, leadRepository, equipeRepository }).listar({ id: 'g1', cargo: 'gerente' });
  expect(r.leads.map((l) => [l.id, l.daEquipe, l.estavaCom])).toEqual([['meu', true, 'Rui'], ['outro', false, null]]);
  expect(r).not.toHaveProperty('pegosHoje');
  expect(JSON.stringify(r)).not.toMatch(/corretor_anterior|c9/);
});

describe('Peguei', () => {
  test('devolve o lead com o contato', async () => {
    const { service, painelRepository } = montar();
    expect(await service.pegar('l1', corretor)).toMatchObject({ nome: 'Rita Alves', telefone: '81988887777' });
    expect(painelRepository.pegar).toHaveBeenCalledWith('l1', 'c1');
  });

  test.each([['ja_foi', 'já foi pego'], ['era_seu', 'já esteve com você'], ['limite', 'máximo']])('%s: 409, sem o contato', async (resultado, texto) => {
    const { service, leadRepository } = montar({ resultado });
    await expect(service.pegar('l1', corretor)).rejects.toMatchObject({ statusCode: 409, message: expect.stringContaining(texto) });
    expect(leadRepository.buscarPorId).not.toHaveBeenCalled();
  });
});

describe('limites', () => {
  test('salva números inteiros dentro da faixa', async () => {
    await expect(montar().service.salvarLimites({ dia: 30, corretor: 3 })).resolves.toEqual({ dia: 30, corretor: 3 });
  });
  test.each([[undefined], [{ dia: 0, corretor: 2 }], [{ dia: 20, corretor: 51 }], [{ dia: '20', corretor: 2 }], [{ dia: 2.5, corretor: 2 }]])('recusa %j', async (dados) => {
    const { service, painelRepository } = montar();
    await expect(service.salvarLimites(dados)).rejects.toMatchObject({ statusCode: 400 });
    expect(painelRepository.salvarLimites).not.toHaveBeenCalled();
  });
});

describe('retorno com ou sem nota', () => {
  const amanha = new Date(Date.now() + 24 * 60 * 60 * 1000).toISOString();
  const registrar = async (dados) => {
    const criar = jest.fn().mockImplementation(async (d) => ({ id: 'a1', ...d }));
    const s = new LeadAtividadeService({ leadRepository: { buscarPorId: jest.fn().mockResolvedValue({ id: 'l1', corretor: { id: 'c1' } }) }, atividadeRepository: { criar } });
    await s.registrar('l1', corretor, { tipo: 'observacao', ...dados });
    return criar.mock.calls[0][0].descricao;
  };
  test('lembrete sem nota grava a frase padrão, a mesma que o banco procura', async () => {
    expect(await registrar({ descricao: '  ', proximoContatoEm: amanha })).toBe(NOTA_PADRAO_RETORNO);
    const sql = fs.readFileSync(path.join(__dirname, '../db/migrations/20261222_lead_parado_painel.sql'), 'utf8');
    expect(sql).toContain(`btrim(a.descricao) <> '${NOTA_PADRAO_RETORNO}'`);
  });
  test('com nota, grava a nota; sem data, a descrição continua obrigatória', async () => {
    expect(await registrar({ descricao: 'Volta de viagem dia 30', proximoContatoEm: amanha })).toBe('Volta de viagem dia 30');
    await expect(registrar({ descricao: '' })).rejects.toMatchObject({ code: 'VALIDATION_ERROR' });
  });
});

describe('situação do lead em Meus leads', () => {
  const row = (extra) => ({ id: 'l1', status: 'em_atendimento', corretor: { id: 'c1', nome: 'Bruno' }, movimentado_em: '2026-12-18T13:00:00Z', painel_a_partir_de: '2026-12-21T13:00:00Z', ...extra });
  test('avisado e sem movimentação depois: mostra a partir de quando ele vai ao painel', () => {
    expect(toPublicLead(row({ parado_avisado_em: '2026-12-20T13:00:00Z' })).vaiAoPainelEm).toBe('2026-12-21T13:00:00Z');
  });
  test('nunca avisado, ou movimentado depois do aviso: não mostra', () => {
    expect(toPublicLead(row({ parado_avisado_em: null })).vaiAoPainelEm).toBeNull();
    expect(toPublicLead(row({ parado_avisado_em: '2026-12-20T13:00:00Z', movimentado_em: '2026-12-20T14:00:00Z' })).vaiAoPainelEm).toBeNull();
  });

  // Mesma conta do banco (leads_em_contagem): visita marcada segura o lead até a hora dela.
  const agora = new Date('2026-12-21T12:00:00Z');
  const visita = (data_hora, extra = {}) => ({ data_hora, status: 'agendado', tipo: 'visita_imovel', ...extra });
  const avisado = { parado_avisado_em: '2026-12-20T13:00:00Z' };
  test('visita marcada: mostra a visita e não o prazo, mesmo que ela esteja só no cliente do lead', () => {
    for (const ligada of [{ visitas: [visita('2026-12-22T20:00:00Z')] }, { carteira: [{ visitas: [visita('2026-12-22T20:00:00Z', { status: 'confirmado' })] }] }]) {
      expect(toPublicLead(row({ ...avisado, ...ligada }), agora)).toMatchObject({ visitaEm: '2026-12-22T20:00:00Z', vaiAoPainelEm: null });
    }
  });
  test('visita cancelada, já feita ou passada antes do aviso não segura o prazo', () => {
    for (const v of [visita('2026-12-22T20:00:00Z', { status: 'cancelado' }), visita('2026-12-19T20:00:00Z', { status: 'realizado' }), visita('2026-12-19T20:00:00Z')]) {
      expect(toPublicLead(row({ ...avisado, visitas: [v] }), agora)).toMatchObject({ visitaEm: null, vaiAoPainelEm: '2026-12-21T13:00:00Z' });
    }
  });
  test('visita para daqui a mais de 30 dias segura só até o teto de 30 dias', () => {
    const longe = row({ visitas: [visita('2027-03-01T20:00:00Z')], parado_avisado_em: '2027-01-20T13:00:00Z', painel_a_partir_de: '2027-01-21T13:00:00Z' });
    expect(toPublicLead(longe, new Date('2027-01-20T14:00:00Z')).vaiAoPainelEm).toBe('2027-01-21T13:00:00Z');
  });
});

test('lead do painel atribuído na mão leva junto o cliente que estava sem corretor', async () => {
  const mover = jest.fn();
  const leadRepository = { buscarPorId: jest.fn().mockResolvedValue({ id: 'l1', status: 'novo' }), atribuirCorretor: jest.fn().mockResolvedValue({ id: 'l1', status: 'novo', corretor: { id: 'c2', nome: 'Ana' } }) };
  await new LeadService({ leadRepository, clienteRepository: { moverDoLeadParaCorretor: mover } }).atribuirCorretor('l1', 'c2');
  expect(mover).toHaveBeenCalledWith('l1', 'c2');
});

describe('avisos', () => {
  function avisos(repo) {
    const r = { inscricoesDe: jest.fn().mockResolvedValue([{ endpoint: 'https://push.exemplo/x', p256dh: 'k', auth: 'a', tipo: 'web' }]), marcarEnvio: jest.fn().mockResolvedValue(), ...repo };
    const wp = { setVapidDetails: jest.fn(), sendNotification: jest.fn().mockResolvedValue({}) };
    const log = { error: jest.fn() };
    const service = new NotificacaoService({ repo: r, env: { VAPID_PUBLIC_KEY: 'pub', VAPID_PRIVATE_KEY: 'priv', EXPO_PUSH: 'false' }, webpush: wp, emailClient: null, log, agora: () => new Date('2026-12-22T11:00:20Z') });
    return { service, repo: r, wp, log, corpo: () => wp.sendNotification.mock.calls.map((c) => c[1]) };
  }

  test('48 horas parado: avisa o corretor do lead', async () => {
    const { service, repo, corpo } = avisos({ leadsParadosParaAvisar: jest.fn().mockResolvedValue([{ lead_id: 'l1', corretor_id: 'c1', nome: 'Rita Alves', empreendimento: 'Mar Azul' }]) });
    expect(await service.avisarParados()).toBe(1);
    expect(repo.inscricoesDe).toHaveBeenCalledWith('c1');
    expect(JSON.parse(corpo()[0])).toMatchObject({ titulo: 'Seu lead vai para o painel em 24 horas', url: '/corretor/leads' });
  });

  test('vários leads parados de uma vez: um aviso só para cada corretor', async () => {
    const lead = (n, corretor) => ({ lead_id: `l${n}`, corretor_id: corretor, nome: `Cliente ${n}`, empreendimento: null });
    const { service, repo, corpo } = avisos({ leadsParadosParaAvisar: jest.fn().mockResolvedValue([lead(1, 'c1'), lead(2, 'c2'), lead(3, 'c1'), lead(4, 'c1')]) });
    expect(await service.avisarParados()).toBe(2);
    expect(repo.inscricoesDe.mock.calls).toEqual([['c1'], ['c2']]);
    expect(corpo().map((c) => JSON.parse(c).titulo)).toEqual(['3 leads vão para o painel em 24 horas', 'Seu lead vai para o painel em 24 horas']);
  });

  test('lote novo: avisa todos os corretores ativos, sem dado de cliente', async () => {
    const { service, repo, corpo } = avisos({ reservarAvisoPainel: jest.fn().mockResolvedValue(7), corretoresAtivos: jest.fn().mockResolvedValue(['c1', 'c2']) });
    expect(await service.avisarPainel()).toBe(2);
    expect(repo.reservarAvisoPainel).toHaveBeenCalledWith('2026-12-22T10:00:20.000Z');
    expect(JSON.parse(corpo()[0])).toMatchObject({ titulo: '7 leads novos no painel', url: '/corretor/painel' });
  });

  test('nada publicado: ninguém é avisado; erro no banco vai para o log', async () => {
    const corretoresAtivos = jest.fn();
    expect(await avisos({ reservarAvisoPainel: jest.fn().mockResolvedValue(0), corretoresAtivos }).service.avisarPainel()).toBe(0);
    expect(corretoresAtivos).not.toHaveBeenCalled();
    const { service, log } = avisos({ leadsParadosParaAvisar: jest.fn().mockRejectedValue(new Error('fora')), reservarAvisoPainel: jest.fn().mockRejectedValue(new Error('fora')) });
    expect(await service.avisarParados()).toBe(0);
    expect(await service.avisarPainel()).toBe(0);
    expect(log.error).toHaveBeenCalledTimes(2);
  });
});
