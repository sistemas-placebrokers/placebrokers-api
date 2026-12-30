'use strict';

// Cliente que volta e corretor desativado não prendem o lead. A troca de corretor é do banco
// (migração 20261218_lead_volta_corretor_desativado.sql, testada em src/db/tests); aqui fica a parte da API.
const { EquipeService } = require('./equipeservice');
const { NotificacaoService } = require('./notificacaoService');
const { LeadAtividadeService } = require('./leadAtividadeService');
const { RoletaService } = require('./roletaService');
const { toPublicLead } = require('./leadService');

const esperarSegundoPlano = () => new Promise((r) => setImmediate(r));

describe('desativar corretor avisa o gerente com os leads que voltaram para a roleta', () => {
  function montar({ membro = {}, abertos = [{ id: 'l1' }, { id: 'l2' }], devolvidos = [{ id: 'l1', nome: 'Ana' }], time = { id: 't1', gerente_id: 'g1' } } = {}) {
    const equipeRepository = {
      buscarPorId: jest.fn().mockResolvedValue({ id: 'c1', nome: 'Bruno', cargo: 'corretor', ativo: true, equipe_id: 't1', ...membro }),
      atualizar: jest.fn(async (id, d) => ({ id, ...d })),
      leadsAbertosDoCorretor: jest.fn().mockResolvedValue(abertos),
      leadsSemCorretor: jest.fn().mockResolvedValue(devolvidos),
      buscarTime: jest.fn().mockResolvedValue(time),
    };
    const avisos = { avisarLeadsDevolvidos: jest.fn().mockResolvedValue(true) };
    const service = new EquipeService({ equipeRepository, profileRepository: {}, authClient: {}, avisos });
    return { service, equipeRepository, avisos };
  }

  test('lista os leads abertos antes e avisa só os que saíram dele (venda pendente fica)', async () => {
    const { service, equipeRepository, avisos } = montar();
    await service.atualizar('c1', { ativo: false }, { id: 'admin' });
    await esperarSegundoPlano();
    expect(equipeRepository.leadsAbertosDoCorretor.mock.invocationCallOrder[0])
      .toBeLessThan(equipeRepository.atualizar.mock.invocationCallOrder[0]);
    expect(equipeRepository.leadsSemCorretor).toHaveBeenCalledWith(['l1', 'l2']);
    expect(avisos.avisarLeadsDevolvidos).toHaveBeenCalledWith('g1', 'Bruno', [{ id: 'l1', nome: 'Ana' }]);
  });

  test('reativar, mexer em outro campo ou desativar quem já estava inativo não avisa', async () => {
    for (const [membro, mudanca] of [[{ ativo: false }, { ativo: true }], [{}, { status: 'aprovado' }], [{ ativo: false }, { ativo: false }]]) {
      const { service, equipeRepository, avisos } = montar({ membro });
      await service.atualizar('c1', mudanca, { id: 'admin' });
      await esperarSegundoPlano();
      expect(equipeRepository.leadsAbertosDoCorretor).not.toHaveBeenCalled();
      expect(avisos.avisarLeadsDevolvidos).not.toHaveBeenCalled();
    }
  });

  test('sem leads abertos ou sem gerente na equipe não avisa', async () => {
    for (const opcoes of [{ abertos: [] }, { time: { id: 't1', gerente_id: null } }, { membro: { equipe_id: null } }]) {
      const { service, avisos } = montar(opcoes);
      await service.atualizar('c1', { ativo: false }, { id: 'admin' });
      await esperarSegundoPlano();
      expect(avisos.avisarLeadsDevolvidos).not.toHaveBeenCalled();
    }
  });

  test('falha no aviso não derruba a desativação', async () => {
    const { service, equipeRepository } = montar();
    equipeRepository.buscarTime.mockRejectedValue(new Error('fora'));
    const erro = jest.spyOn(console, 'error').mockImplementation(() => {});
    await expect(service.atualizar('c1', { ativo: false }, { id: 'admin' })).resolves.toMatchObject({ ativo: false });
    await esperarSegundoPlano();
    expect(erro).toHaveBeenCalledWith(expect.stringContaining('leads devolvidos'), 'fora');
    erro.mockRestore();
  });
});

describe('avisos por push', () => {
  const ENV = { VAPID_PUBLIC_KEY: 'pub', VAPID_PRIVATE_KEY: 'priv', EXPO_PUSH: 'false' };
  function montar(lead = null) {
    const repo = {
      leadParaAviso: jest.fn().mockResolvedValue(lead),
      inscricoesDe: jest.fn().mockResolvedValue([{ endpoint: 'https://push.exemplo/g1', p256dh: 'k', auth: 'a', tipo: 'web' }]),
      marcarEnvio: jest.fn().mockResolvedValue(),
    };
    const wp = { setVapidDetails: jest.fn(), sendNotification: jest.fn().mockResolvedValue({}) };
    const service = new NotificacaoService({ repo, env: ENV, webpush: wp, emailClient: null, log: { error: jest.fn() } });
    return { service, repo, wp };
  }

  test('gerente recebe a lista dos leads devolvidos (até 5 nomes)', async () => {
    const { service, repo, wp } = montar();
    const leads = ['Ana', 'Bia', 'Caio', 'Davi', 'Eva', 'Fábio'].map((nome, i) => ({ id: `l${i}`, nome }));
    expect(await service.avisarLeadsDevolvidos('g1', 'Bruno', leads)).toBe(true);
    expect(repo.inscricoesDe).toHaveBeenCalledWith('g1');
    expect(JSON.parse(wp.sendNotification.mock.calls[0][1])).toMatchObject({
      titulo: 'Bruno foi desativado',
      corpo: '6 leads voltaram para a roleta: Ana, Bia, Caio, Davi, Eva e mais 1.',
    });
  });

  test('leads que ficaram com o gerente: o aviso pede para ele distribuir e abre Leads', async () => {
    const { service, wp } = montar();
    const leads = [{ id: 'l1', nome: 'Ana', aguardando_gerente_id: 'g1' }, { id: 'l2', nome: 'Bia', aguardando_gerente_id: null }];
    expect(await service.avisarLeadsDevolvidos('g1', 'Bruno', leads)).toBe(true);
    expect(JSON.parse(wp.sendNotification.mock.calls[0][1])).toMatchObject({
      corpo: '1 lead ficou com você para distribuir: Ana. 1 lead voltou para a roleta da equipe.',
      url: '/gerente/leads',
    });
  });

  test('sem leads ou sem gerente não manda nada', async () => {
    const { service, wp } = montar();
    expect(await service.avisarLeadsDevolvidos('g1', 'Bruno', [])).toBe(false);
    expect(await service.avisarLeadsDevolvidos(null, 'Bruno', [{ id: 'l1', nome: 'Ana' }])).toBe(false);
    expect(wp.sendNotification).not.toHaveBeenCalled();
  });

  test('cliente voltou, mas o corretor está desativado (venda pendente): ele não é avisado', async () => {
    const { service, wp } = montar({ id: 'l7', nome: 'Rita', status: 'em_atendimento', corretor_id: 'c1', corretor: { nome: 'Bruno', ativo: false } });
    expect(await service.avisarClienteVoltou('l7')).toBe(false);
    expect(wp.sendNotification).not.toHaveBeenCalled();
  });
});

describe('histórico do lead para o gerente (só leitura)', () => {
  function montar(lead) {
    const atividadeRepository = { listar: jest.fn().mockResolvedValue([{ id: 'a1', lead_id: 'l1', autor_id: null, tipo: 'observacao', descricao: 'Voltou para a roleta: Bruno foi desativado.', criado_em: 'x' }]) };
    const service = new LeadAtividadeService({ leadRepository: { buscarPorId: jest.fn().mockResolvedValue(lead) }, atividadeRepository });
    return { service, atividadeRepository };
  }

  test('lead com corretor da equipe: vê o histórico inteiro', async () => {
    const { service } = montar({ id: 'l1', corretor: { id: 'c2' } });
    const lista = await service.listarDaEquipe('l1', ['c1', 'c2']);
    expect(lista[0]).toMatchObject({ descricao: 'Voltou para a roleta: Bruno foi desativado.', autorId: null });
  });

  test('lead de fora da equipe, sem corretor ou inexistente: não vê', async () => {
    await expect(montar({ id: 'l1', corretor: { id: 'c9' } }).service.listarDaEquipe('l1', ['c1'])).rejects.toMatchObject({ code: 'FORBIDDEN' });
    await expect(montar({ id: 'l1', corretor: null }).service.listarDaEquipe('l1', ['c1'])).rejects.toMatchObject({ code: 'FORBIDDEN' });
    await expect(montar(null).service.listarDaEquipe('l1', ['c1'])).rejects.toMatchObject({ code: 'NOT_FOUND' });
    // Lead que ficou com o gerente (sem corretor): só ele vê o histórico.
    await expect(montar({ id: 'l1', corretor: null, aguardando_gerente_id: 'g1' }).service.listarDaEquipe('l1', ['c1'], 'g1')).resolves.toBeDefined();
    await expect(montar({ id: 'l1', corretor: null, aguardando_gerente_id: 'g1' }).service.listarDaEquipe('l1', ['c1'], 'g2')).rejects.toMatchObject({ code: 'FORBIDDEN' });
  });
});

describe('dados que as telas usam', () => {
  test('lead traz a marca "já foi atendido antes"', () => {
    expect(toPublicLead({ id: 'l1', atendido_antes: true }).atendidoAntes).toBe(true);
    expect(toPublicLead({ id: 'l1' }).atendidoAntes).toBe(false);
  });

  test('Roleta do dia: lead devolvido conta o tempo de quando voltou para a roleta', async () => {
    const roletaRepository = {
      distribuir: jest.fn().mockResolvedValue(0),
      listarChegadas: jest.fn().mockResolvedValue([]),
      feriado: jest.fn().mockResolvedValue(null),
      buscarDia: jest.fn().mockResolvedValue(null),
      listarCorretoresAtivos: jest.fn().mockResolvedValue([]),
      entreguesNoDia: jest.fn().mockResolvedValue([]),
      listarAguardando: jest.fn().mockResolvedValue([
        { id: 'l1', nome: 'Ana', origem: 'site', criado_em: '2026-11-01T12:00:00Z', roleta_desde: '2026-12-18T12:00:00Z', empreendimento: null },
      ]),
    };
    const service = new RoletaService({ roletaRepository, equipeRepository: { listarTimes: jest.fn().mockResolvedValue([]) }, relogio: () => new Date('2026-12-18T13:00:00Z') });
    const painel = await service.hoje();
    expect(painel.aguardando[0]).toMatchObject({ criadoEm: '2026-11-01T12:00:00Z', naRoletaDesde: '2026-12-18T12:00:00Z' });
  });
});
