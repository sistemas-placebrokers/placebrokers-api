'use strict';

// Aceite do lead da roleta em 10 minutos. O prazo, o vencimento e a fila são do banco
// (migração 20261219_roleta_aceite_lead.sql, testada em src/db/tests); aqui fica a parte da API.
const { LeadService } = require('./leadService');
const { LeadAtividadeService } = require('./leadAtividadeService');
const { NotificacaoService } = require('./notificacaoService');

const corretor = { id: 'c1', cargo: 'corretor' };
const admin = { id: 'a1', cargo: 'admin' };
const row = (extra = {}) => ({
  id: 'l1', nome: 'Rita Alves', email: 'rita@email.com', telefone: '81988887777', mensagem: 'Quero visitar',
  origem: 'site', status: 'novo', criado_em: 'x', atribuido_em: '2026-12-18T13:00:00Z',
  aceite_ate: '2026-12-18T13:10:00Z', corretor: { id: 'c1', nome: 'Bruno' }, empreendimento: { id: 'e1', nome: 'Mar Azul' }, ...extra,
});

function servico(lead = row(), repo = {}) {
  const leadRepository = {
    listarPorCorretor: jest.fn().mockResolvedValue([lead]),
    buscarPorId: jest.fn().mockResolvedValue(lead),
    atualizarStatus: jest.fn(),
    atualizarDados: jest.fn(),
    aceitar: jest.fn().mockResolvedValue('aceito'),
    ...repo,
  };
  const clienteRepository = { buscarPorLeadId: jest.fn(), criar: jest.fn() };
  return { leadRepository, clienteRepository, service: new LeadService({ leadRepository, clienteRepository }) };
}

describe('contato escondido até o aceite', () => {
  test('em Meus leads o corretor vê só o empreendimento e o prazo', async () => {
    const [lead] = await servico().service.listarDoCorretor(corretor);
    expect(lead).toMatchObject({ id: 'l1', nome: null, telefone: null, email: null, mensagem: null, aceiteAte: '2026-12-18T13:10:00Z' });
    expect(lead.empreendimento).toMatchObject({ nome: 'Mar Azul' });
  });

  test('o detalhe do lead também vem escondido para o corretor, mas não para o admin', async () => {
    expect(await servico().service.buscarPorId('l1', corretor)).toMatchObject({ nome: null, telefone: null });
    expect(await servico().service.buscarPorId('l1', admin)).toMatchObject({ nome: 'Rita Alves', telefone: '81988887777' });
  });

  test('lead já aceito (ou passado na mão) vem completo', async () => {
    const [lead] = await servico(row({ aceite_ate: null })).service.listarDoCorretor(corretor);
    expect(lead).toMatchObject({ nome: 'Rita Alves', telefone: '81988887777', aceiteAte: null });
  });

  test('antes do aceite o corretor não muda status, dados nem leva para a carteira', async () => {
    const { service, leadRepository, clienteRepository } = servico();
    await expect(service.atualizarStatus('l1', 'em_atendimento', corretor)).rejects.toMatchObject({ statusCode: 409 });
    await expect(service.atualizarDados('l1', { nome: 'X' }, corretor)).rejects.toMatchObject({ statusCode: 409 });
    await expect(service.garantirCliente('l1', corretor)).rejects.toMatchObject({ statusCode: 409 });
    expect(leadRepository.atualizarStatus).not.toHaveBeenCalled();
    expect(clienteRepository.criar).not.toHaveBeenCalled();
  });

  test('o histórico também só abre depois do aceite', async () => {
    const atividadeRepository = { listar: jest.fn().mockResolvedValue([]) };
    const s = new LeadAtividadeService({ leadRepository: { buscarPorId: jest.fn().mockResolvedValue(row()) }, atividadeRepository });
    await expect(s.listar('l1', corretor)).rejects.toMatchObject({ code: 'CONFLICT' });
    await expect(s.listar('l1', admin)).resolves.toEqual([]);
  });

  test('lembretes de retorno ignoram lead esperando aceite', async () => {
    const linha = (leadId, aceite) => ({ id: `a-${leadId}`, lead_id: leadId, descricao: 'Retornar', proximo_contato_em: '2026-12-19T12:00:00Z', criado_em: '2026-12-18T12:00:00Z',
      lead: { id: leadId, nome: 'X', telefone: '1', status: 'novo', corretor_id: 'c1', aceite_ate: aceite, empreendimento: null } });
    const atividadeRepository = {
      proximosDoCorretor: jest.fn().mockResolvedValue([linha('l1', '2026-12-18T13:10:00Z'), linha('l2', null)]),
      ultimaAtividadePorLead: jest.fn().mockResolvedValue({}),
    };
    const s = new LeadAtividadeService({ leadRepository: {}, atividadeRepository });
    const lista = await s.retornos(corretor, new Date('2026-12-18T15:00:00Z'));
    expect(lista.map((r) => r.leadId)).toEqual(['l2']);
  });
});

describe('aceitar', () => {
  test('aceito: devolve o lead com o contato', async () => {
    const { service, leadRepository } = servico();
    leadRepository.buscarPorId.mockResolvedValue(row({ aceite_ate: null, status: 'em_atendimento' }));
    const lead = await service.aceitar('l1', corretor);
    expect(leadRepository.aceitar).toHaveBeenCalledWith('l1', 'c1');
    expect(lead).toMatchObject({ nome: 'Rita Alves', telefone: '81988887777', status: 'em_atendimento', aceiteAte: null });
  });

  test('prazo vencido e lead com outro corretor: 409 com explicação', async () => {
    const { service } = servico(row(), { aceitar: jest.fn().mockResolvedValue('nao_e_seu') });
    await expect(service.aceitar('l1', corretor)).rejects.toMatchObject({ statusCode: 409, message: expect.stringContaining('próximo corretor') });
  });
});

describe('avisos', () => {
  const ENV = { VAPID_PUBLIC_KEY: 'pub', VAPID_PRIVATE_KEY: 'priv', EXPO_PUSH: 'false', SITE_URL: 'https://site.teste' };
  function avisos(repo = {}) {
    const r = {
      inscricoesDe: jest.fn().mockResolvedValue([{ endpoint: 'https://push.exemplo/x', p256dh: 'k', auth: 'a', tipo: 'web' }]),
      marcarEnvio: jest.fn().mockResolvedValue(),
      leadsParaAvisar: jest.fn().mockResolvedValue([]),
      reservarAviso: jest.fn().mockResolvedValue('2026-12-18T13:00:05Z'),
      ...repo,
    };
    const wp = { setVapidDetails: jest.fn(), sendNotification: jest.fn().mockResolvedValue({}) };
    const enviar = jest.fn().mockResolvedValue({ enviado: true });
    const log = { error: jest.fn() };
    const service = new NotificacaoService({ repo: r, env: ENV, webpush: wp, emailClient: { configurado: () => true, enviar }, log, agora: () => new Date('2026-12-18T13:01:00Z') });
    return { service, repo: r, wp, enviar, log };
  }
  const leadAviso = (extra = {}) => ({
    id: 'l1', nome: 'Rita Alves', telefone: '81988887777', email: 'rita@email.com', status: 'novo', corretor_id: 'c1',
    atribuido_em: '2026-12-18T13:00:00Z', aceite_ate: '2026-12-18T13:10:00Z', empreendimento: { nome: 'Mar Azul' },
    corretor: { nome: 'Bruno', email: 'bruno@place.com', aviso_lead_email: true }, ...extra,
  });

  test('lead novo da roleta: push e e-mail "aceite em 10 minutos", sem nome nem telefone', async () => {
    const { service, wp, enviar } = avisos({ leadsParaAvisar: jest.fn().mockResolvedValue([leadAviso()]) });
    expect(await service.avisarLeadsNovos()).toBe(1);
    const corpo = wp.sendNotification.mock.calls[0][1];
    expect(JSON.parse(corpo)).toMatchObject({ titulo: 'Novo lead: aceite em 10 minutos', url: '/corretor/leads' });
    expect(corpo).not.toMatch(/Rita|8198888/);
    const email = enviar.mock.calls[0][0];
    expect(email.assunto).toBe('Novo lead: aceite em 10 minutos · Mar Azul');
    expect(`${email.texto}${email.html}`).not.toMatch(/Rita|8198888|rita@/);
  });

  test('lead passado na mão continua com o aviso completo', async () => {
    const { service, wp } = avisos({ leadsParaAvisar: jest.fn().mockResolvedValue([leadAviso({ aceite_ate: null })]) });
    await service.avisarLeadsNovos();
    expect(JSON.parse(wp.sendNotification.mock.calls[0][1])).toMatchObject({ titulo: 'Lead novo: Rita Alves' });
  });

  test('cliente voltou enquanto o lead espera aceite: sem aviso (mostraria o nome)', async () => {
    const { service, wp } = avisos({ leadParaAviso: jest.fn().mockResolvedValue(leadAviso()) });
    expect(await service.avisarClienteVoltou('l1')).toBe(false);
    expect(wp.sendNotification).not.toHaveBeenCalled();
  });

  test('prazo vencido: o gerente da equipe recebe o aviso, uma vez por entrega', async () => {
    const entregas = [
      { id: 7, lead_id: 'l1', corretor_id: 'c1', corretor: { nome: 'Bruno', equipe_id: 't1' }, lead: { empreendimento: { nome: 'Mar Azul' } } },
      { id: 8, lead_id: 'l2', corretor_id: 'c2', corretor: { nome: 'Ana', equipe_id: 't1' }, lead: null },
      { id: 9, lead_id: 'l3', corretor_id: 'c3', corretor: { nome: 'Sem Equipe', equipe_id: null }, lead: null },
    ];
    const { service, repo, wp } = avisos({
      entregasVencidasParaAvisar: jest.fn().mockResolvedValue(entregas),
      reservarAvisoVencido: jest.fn().mockImplementation(async (id) => id !== 8),
      gerenteDaEquipe: jest.fn().mockImplementation(async (eq) => (eq ? 'g1' : null)),
    });
    expect(await service.avisarVencidos()).toBe(1);
    expect(repo.inscricoesDe).toHaveBeenCalledWith('g1');
    expect(wp.sendNotification).toHaveBeenCalledTimes(1);
    expect(JSON.parse(wp.sendNotification.mock.calls[0][1])).toMatchObject({
      titulo: 'Bruno não aceitou um lead a tempo',
      corpo: 'Mar Azul · O lead passou para o próximo da fila e Bruno foi para o fim.',
    });
  });

  test('sem foco na diretoria: um aviso só por responsável, com o link da área dele', async () => {
    const { service, repo, wp } = avisos({
      leadsComResponsavelParaAvisar: jest.fn().mockResolvedValue([
        { id: 'l1', responsavel: { id: 'd1', cargo: 'diretor' } },
        { id: 'l2', responsavel: { id: 'd1', cargo: 'diretor' } },
        { id: 'l3', responsavel: { id: 'd1', cargo: 'diretor' } },
      ]),
      reservarAviso: jest.fn().mockImplementation(async (id) => (id === 'l3' ? null : '2026-12-22T13:00:00Z')),
    });
    expect(await service.avisarLeadsComResponsavel()).toBe(1);
    expect(repo.inscricoesDe).toHaveBeenCalledWith('d1');
    expect(wp.sendNotification).toHaveBeenCalledTimes(1);
    expect(JSON.parse(wp.sendNotification.mock.calls[0][1])).toMatchObject({ titulo: '2 leads para você distribuir', url: '/diretor/leads' });
  });

  test('falha ao consultar as entregas vencidas não derruba a verificação', async () => {
    const { service, log } = avisos({ entregasVencidasParaAvisar: jest.fn().mockRejectedValue(new Error('fora')) });
    expect(await service.avisarVencidos()).toBe(0);
    expect(log.error).toHaveBeenCalled();
  });
});

describe('lead que saiu de "novo" por outro caminho (ex.: convertido pelo admin)', () => {
  test('o prazo antigo não esconde mais o contato nem bloqueia o corretor', async () => {
    const { service } = servico(row({ status: 'convertido' }));
    const [lead] = await service.listarDoCorretor(corretor);
    expect(lead).toMatchObject({ nome: 'Rita Alves', aceiteAte: null });
  });
});
