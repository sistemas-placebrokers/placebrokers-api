'use strict';

const { EquipeService } = require('./equipeservice');
const { NotificacaoService } = require('./notificacaoService');

const corretor = { id: 'c1', nome: 'Ana Teste', email: 'ana@exemplo.com', cargo: 'corretor', status: 'pendente', ativo: true };

describe('e-mail de cadastro aprovado', () => {
  const montar = (membro) => {
    const avisos = { avisarCadastroAprovado: jest.fn() };
    const equipeRepository = { buscarPorId: async () => membro, atualizar: async (id, dados) => ({ ...membro, ...dados }) };
    return { avisos, service: new EquipeService({ equipeRepository, profileRepository: {}, authClient: {}, avisos }) };
  };

  test('avisa só na hora em que o cadastro passa a aprovado', async () => {
    const pendente = montar(corretor);
    await pendente.service.atualizar('c1', { status: 'aprovado' }, { id: 'adm' });
    expect(pendente.avisos.avisarCadastroAprovado).toHaveBeenCalledWith(corretor);

    const recusado = montar(corretor);
    await recusado.service.atualizar('c1', { status: 'recusado' }, { id: 'adm' });
    expect(recusado.avisos.avisarCadastroAprovado).not.toHaveBeenCalled();

    const jaAprovado = montar({ ...corretor, status: 'aprovado' });
    await jaAprovado.service.atualizar('c1', { status: 'aprovado' }, { id: 'adm' });
    expect(jaAprovado.avisos.avisarCadastroAprovado).not.toHaveBeenCalled();
  });

  test('manda o link do login, e falha no envio não derruba a aprovação', async () => {
    const enviar = jest.fn().mockResolvedValue({ enviado: true });
    const log = { error: jest.fn() };
    const service = new NotificacaoService({ repo: {}, env: { SITE_URL: 'https://site.teste/' }, webpush: null, emailClient: { configurado: () => true, enviar }, log });
    expect(await service.avisarCadastroAprovado(corretor)).toBe(true);
    expect(enviar.mock.calls[0][0]).toMatchObject({ para: 'ana@exemplo.com', texto: expect.stringContaining('https://site.teste/login') });

    enviar.mockRejectedValue(new Error('fora do ar'));
    expect(await service.avisarCadastroAprovado(corretor)).toBe(false);
    expect(log.error).toHaveBeenCalled();
  });
});
