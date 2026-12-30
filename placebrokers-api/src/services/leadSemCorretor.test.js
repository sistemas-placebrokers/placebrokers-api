'use strict';

// Lead que a roleta não conseguiu entregar: depois das 10h, os admins são avisados num push só.
const { NotificacaoService } = require('./notificacaoService');

const env = { VAPID_PUBLIC_KEY: 'pub', VAPID_PRIVATE_KEY: 'priv' };
// 22/12/2026 é terça-feira. Recife é UTC-3.
const as = (hora, dia = '2026-12-22') => new Date(`${dia}T${hora}:00-03:00`);

function avisos(agora, repo = {}) {
  const wp = { setVapidDetails: jest.fn(), sendNotification: jest.fn().mockResolvedValue({}) };
  const log = { error: jest.fn() };
  const r = {
    feriado: jest.fn().mockResolvedValue(null),
    reservarLeadsSemCorretor: jest.fn().mockResolvedValue(2),
    adminsAtivos: jest.fn().mockResolvedValue(['a1', 'a2']),
    inscricoesDe: jest.fn().mockImplementation(async (id) => [{ endpoint: `https://push/${id}`, p256dh: 'p', auth: 'a', tipo: 'web' }]),
    marcarEnvio: jest.fn().mockResolvedValue(),
    ...repo,
  };
  return { repo: r, wp, log, service: new NotificacaoService({ repo: r, env, webpush: wp, agora: () => agora, emailClient: null, log }) };
}

describe('aviso de lead sem corretor', () => {
  test('um aviso só para cada admin, com o total e sem dado de cliente', async () => {
    const { service, repo, wp } = avisos(as('13:15'));
    expect(await service.avisarLeadsSemCorretor()).toBe(2);
    expect(wp.sendNotification).toHaveBeenCalledTimes(2);
    expect(JSON.parse(wp.sendNotification.mock.calls[0][1])).toMatchObject({ titulo: '2 leads sem corretor', url: '/admin/leads' });
    // Só entra lead que já esperou 2 minutos: antes disso a roleta ainda está tentando.
    expect(repo.reservarLeadsSemCorretor).toHaveBeenCalledWith(as('13:13'));
  });

  test('sem lead esperando, ninguém é avisado', async () => {
    const { service, wp } = avisos(as('13:15'), { reservarLeadsSemCorretor: jest.fn().mockResolvedValue(0) });
    expect(await service.avisarLeadsSemCorretor()).toBe(0);
    expect(wp.sendNotification).not.toHaveBeenCalled();
  });

  test.each([
    ['antes das 10h05, a recepção ainda lança a reserva', as('10:04')],
    ['às 10h06, a roleta das 10h05 ainda está rodando', as('10:06')],
    ['à noite', as('18:02')],
    ['domingo', as('13:00', '2026-12-20')],
  ])('não avisa: %s', async (_, agora) => {
    const { service, repo } = avisos(agora);
    expect(await service.avisarLeadsSemCorretor()).toBe(0);
    expect(repo.reservarLeadsSemCorretor).not.toHaveBeenCalled();
  });

  test('às 10h07 avisa os que ficaram da noite e da manhã; no feriado, não', async () => {
    expect(await avisos(as('10:07')).service.avisarLeadsSemCorretor()).toBe(2);
    const feriado = avisos(as('13:00', '2026-12-25'), { feriado: jest.fn().mockResolvedValue('Natal') });
    expect(await feriado.service.avisarLeadsSemCorretor()).toBe(0);
    expect(feriado.repo.feriado).toHaveBeenCalledWith('2026-12-25');
    expect(feriado.repo.reservarLeadsSemCorretor).not.toHaveBeenCalled();
  });

  test('nenhum admin com avisos ligados: registra no log; falha no banco não derruba a verificação', async () => {
    const semAparelho = avisos(as('13:15'), { inscricoesDe: jest.fn().mockResolvedValue([]) });
    expect(await semAparelho.service.avisarLeadsSemCorretor()).toBe(0);
    expect(semAparelho.log.error).toHaveBeenCalled();
    const falha = avisos(as('13:15'), { reservarLeadsSemCorretor: jest.fn().mockRejectedValue(new Error('fora')) });
    expect(await falha.service.avisarLeadsSemCorretor()).toBe(0);
  });
});
