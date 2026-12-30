'use strict';

const { RoletaService, relogioLocal, horario } = require('./roletaService');
const { LeadService } = require('./leadService');

// Recife é UTC-3 o ano todo.
const recife = (iso) => new Date(`${iso}-03:00`);
const C1 = '11111111-1111-4111-8111-111111111111';
const C2 = '22222222-2222-4222-8222-222222222222';
const E1 = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';

function setup({ agora = recife('2026-10-30T08:30:00'), repo = {}, equipes = {} } = {}) {
  const roletaRepository = {
    distribuir: jest.fn().mockResolvedValue(0),
    registrarChegada: jest.fn().mockResolvedValue({ ordem: 1, apto: true, chegou_em: agora.toISOString(), novo: true }),
    listarChegadas: jest.fn().mockResolvedValue([]),
    buscarChegada: jest.fn().mockResolvedValue(null),
    atualizarApto: jest.fn(),
    removerChegada: jest.fn().mockResolvedValue(true),
    feriado: jest.fn().mockResolvedValue(null),
    buscarDia: jest.fn().mockResolvedValue(null),
    iniciarDia: jest.fn().mockResolvedValue(),
    listarAguardando: jest.fn().mockResolvedValue([]),
    entreguesNoDia: jest.fn().mockResolvedValue([]),
    listarCorretoresAtivos: jest.fn().mockResolvedValue([]),
    listarFocos: jest.fn().mockResolvedValue([]),
    substituirFocos: jest.fn().mockResolvedValue(),
    listarEmpreendimentos: jest.fn().mockResolvedValue([{ id: E1, nome: 'Araçá Prime', publicado: true }]),
    ...repo,
  };
  const equipeRepository = {
    listarTimes: jest.fn().mockResolvedValue([]),
    listarTimesDoGerente: jest.fn().mockResolvedValue([{ id: 't1', nome: 'Time A' }]),
    listarMembrosPorEquipes: jest.fn().mockResolvedValue([
      { id: C1, nome: 'Bruno', cargo: 'corretor', status: 'aprovado', ativo: true, equipe_id: 't1' },
    ]),
    ...equipes,
  };
  return { roletaRepository, equipeRepository, service: new RoletaService({ roletaRepository, equipeRepository, relogio: () => agora }) };
}

describe('roleta: horário de Recife', () => {
  test('dia e hora locais', () => {
    expect(relogioLocal(new Date('2026-10-30T02:30:00Z'))).toEqual({ dia: '2026-10-29', minutos: 23 * 60 + 30, diaSemana: 4 });
  });

  test('lista principal até 09h15, distribuição até 18h, domingo fechado, sábado abre às 08h', () => {
    expect(horario(recife('2026-10-30T09:14:00')).situacao).toBe('chegada');
    expect(horario(recife('2026-10-30T09:15:00')).situacao).toBe('distribuindo');
    expect(horario(recife('2026-10-30T18:00:00')).situacao).toBe('fechada');
    expect(horario(recife('2026-10-30T06:59:00')).situacao).toBe('fechada');
    expect(horario(recife('2026-10-31T07:30:00')).situacao).toBe('fechada');
    expect(horario(recife('2026-10-31T08:00:00')).situacao).toBe('chegada');
    expect(horario(recife('2026-11-01T10:00:00')).situacao).toBe('fechada');
  });
});

describe('roleta: lista de reserva até as 10h05', () => {
  test('09h15 às 10h05 a reserva está aberta; depois, não', () => {
    expect(horario(recife('2026-10-30T09:14:00')).reservaAberta).toBeUndefined();
    expect(horario(recife('2026-10-30T09:16:00'))).toMatchObject({ situacao: 'distribuindo', reservaAberta: true });
    expect(horario(recife('2026-10-30T10:04:00')).reservaAberta).toBe(true);
    expect(horario(recife('2026-10-30T10:05:00'))).toMatchObject({ situacao: 'distribuindo', reservaAberta: false });
  });

  test('a chegada e o painel dizem se o corretor está na reserva', async () => {
    const { service } = setup({
      agora: recife('2026-10-30T09:30:00'),
      repo: {
        registrarChegada: jest.fn().mockResolvedValue({ ordem: 3, apto: true, reserva: true, chegou_em: 'x', novo: true }),
        listarChegadas: jest.fn().mockResolvedValue([
          { corretor_id: C1, ordem: 1, apto: true, reserva: false, chegou_em: 'a', corretor: { nome: 'Bruno' } },
          { corretor_id: C2, ordem: 2, apto: true, reserva: true, chegou_em: 'b', corretor: { nome: 'Carla' } },
        ]),
        buscarChegada: jest.fn().mockResolvedValue({ ordem: 2, apto: true, reserva: true, chegou_em: 'b' }),
      },
    });
    await expect(service.marcarChegada(C2)).resolves.toMatchObject({ ordem: 3, apto: true, reserva: true });
    const painel = await service.hoje();
    expect(painel.chegadas.map((c) => [c.nome, c.reserva])).toEqual([['Bruno', false], ['Carla', true]]);
    expect(painel.horario.reservaAberta).toBe(true);
    await expect(service.minha({ id: C2 })).resolves.toMatchObject({ chegada: { ordem: 2, apto: true, reserva: true } });
  });
});

describe('roleta: recepção', () => {
  test('marca a chegada e devolve a posição', async () => {
    const { service, roletaRepository } = setup();
    await expect(service.marcarChegada(C1, { id: 'adm' })).resolves.toMatchObject({ ordem: 1, apto: true, novo: true });
    expect(roletaRepository.registrarChegada).toHaveBeenCalledWith(C1, 'adm');
  });

  test('corretor inválido ou inativo vira erro de validação', async () => {
    const { service } = setup({ repo: { registrarChegada: jest.fn().mockRejectedValue(new Error('CORRETOR_INVALIDO')) } });
    await expect(service.marcarChegada('nao-e-uuid')).rejects.toMatchObject({ code: 'VALIDATION_ERROR' });
    await expect(service.marcarChegada(C1)).rejects.toMatchObject({ code: 'VALIDATION_ERROR', message: 'Esse corretor não está ativo.' });
  });

  test('só inicia a roleta com alguém apto e dentro do horário', async () => {
    const semApto = setup({ repo: { listarChegadas: jest.fn().mockResolvedValue([{ corretor_id: C1, apto: false }]) } });
    await expect(semApto.service.iniciar({ id: 'adm' })).rejects.toMatchObject({ code: 'VALIDATION_ERROR' });
    expect(semApto.roletaRepository.iniciarDia).not.toHaveBeenCalled();

    const domingo = setup({ agora: recife('2026-11-01T08:00:00') });
    await expect(domingo.service.iniciar({ id: 'adm' })).rejects.toMatchObject({ code: 'VALIDATION_ERROR' });
    const natal = setup({ agora: recife('2026-12-25T08:30:00'), repo: { feriado: jest.fn().mockResolvedValue('Natal') } });
    await expect(natal.service.iniciar({ id: 'adm' })).rejects.toMatchObject({ code: 'VALIDATION_ERROR', message: expect.stringContaining('Feriado (Natal)') });
    expect((await natal.service.hoje()).horario.situacao).toBe('fechada');
    expect((await natal.service.minha({ id: C1 })).horario.situacao).toBe('fechada');

    const ok = setup({ repo: { listarChegadas: jest.fn().mockResolvedValue([{ corretor_id: C1, apto: true }]), distribuir: jest.fn().mockResolvedValue(3) } });
    await expect(ok.service.iniciar({ id: 'adm' })).resolves.toEqual({ distribuidos: 3 });
    expect(ok.roletaRepository.iniciarDia).toHaveBeenCalledWith('2026-10-30', 'adm');
  });

  test('painel de hoje: quem falta marcar e quantos leads cada um recebeu', async () => {
    const { service } = setup({
      repo: {
        listarChegadas: jest.fn().mockResolvedValue([{ corretor_id: C1, ordem: 1, apto: true, chegou_em: 'x', corretor: { nome: 'Bruno' } }]),
        listarCorretoresAtivos: jest.fn().mockResolvedValue([{ id: C1, nome: 'Bruno' }, { id: C2, nome: 'Carla' }]),
        entreguesNoDia: jest.fn().mockResolvedValue([{ corretor_id: C1 }, { corretor_id: C1 }]),
      },
    });
    const painel = await service.hoje();
    expect(painel.dia).toBe('2026-10-30');
    expect(painel.chegadas).toEqual([{ corretorId: C1, nome: 'Bruno', ordem: 1, chegouEm: 'x', apto: true, reserva: false, recebidos: 2 }]);
    expect(painel.faltam).toEqual([{ id: C2, nome: 'Carla' }]);
    expect(painel.entreguesHoje).toBe(2);
  });

  test('erro ao distribuir não derruba o painel', async () => {
    const espiao = jest.spyOn(console, 'error').mockImplementation(() => {});
    const { service } = setup({ repo: { distribuir: jest.fn().mockRejectedValue(new Error('falhou')) } });
    await expect(service.hoje()).resolves.toMatchObject({ dia: '2026-10-30' });
    espiao.mockRestore();
  });
});

describe('roleta: quem libera depois das 10h', () => {
  const agora = recife('2026-10-30T11:00:00');
  const cedo = { corretor_id: C1, ordem: 1, apto: false, reserva: false, chegou_em: recife('2026-10-30T10:04:59').toISOString() };
  const tarde = { corretor_id: C1, ordem: 5, apto: false, reserva: true, chegou_em: recife('2026-10-30T10:05:00').toISOString() };
  const gerente = { id: 'g1', cargo: 'gerente' };
  const diretor = { id: 'd1', cargo: 'diretor', diretoria_id: 'dir1' };
  const pessoa = (id, nome, extra) => ({ id, nome, ativo: true, status: 'aprovado', ...extra });

  function cenario({ chegada = tarde, time = { id: 't1', nome: 'Time A', gerente_id: 'g1', diretoria_id: 'dir1' }, gerentes = [pessoa('g1', 'Ana')], diretores = [pessoa('d1', 'Bia', { diretoria_id: 'dir1' })] } = {}) {
    return setup({
      agora,
      repo: {
        buscarChegada: jest.fn().mockResolvedValue(chegada),
        listarChegadas: jest.fn().mockResolvedValue([{ ...chegada, corretor: { nome: 'Bruno' } }]),
        atualizarApto: jest.fn((dia, id, apto) => Promise.resolve({ ...chegada, apto })),
        listarCorretoresAtivos: jest.fn().mockResolvedValue([{ id: C1, nome: 'Bruno', equipe_id: time ? 't1' : null }]),
      },
      equipes: {
        listarTimes: jest.fn().mockResolvedValue(time ? [time] : []),
        listarTimesPorDiretoria: jest.fn().mockResolvedValue([{ id: 't1', nome: 'Time A' }]),
        listar: jest.fn(({ cargo }) => Promise.resolve(cargo === 'gerente' ? gerentes : diretores)),
      },
    });
  }

  test('recepção não libera quem chegou às 10h em ponto ou depois, mas pode tirar', async () => {
    const { service, roletaRepository } = cenario();
    await expect(service.definirApto(C1, true, { id: 'r1', cargo: 'recepcao' })).rejects.toMatchObject({ code: 'FORBIDDEN', message: 'Chegou depois das 10h: quem libera é o gerente Ana ou o diretor Bia.' });
    expect(roletaRepository.atualizarApto).not.toHaveBeenCalled();
    await expect(service.definirApto(C1, false, { id: 'r1', cargo: 'recepcao' })).resolves.toMatchObject({ apto: false });
  });

  test('quem chegou até as 10h e foi tirado volta pela recepção, não pelo gerente', async () => {
    const { service } = cenario({ chegada: cedo });
    await expect(service.definirApto(C1, true, { id: 'r1', cargo: 'recepcao' })).resolves.toMatchObject({ apto: true });
    await expect(service.definirApto(C1, true, gerente)).rejects.toMatchObject({ code: 'FORBIDDEN' });
  });

  test('gerente e diretor liberam e a roleta distribui na hora', async () => {
    for (const usuario of [gerente, diretor]) {
      const { service, roletaRepository } = cenario();
      await expect(service.definirApto(C1, true, usuario)).resolves.toMatchObject({ apto: true, reserva: true });
      expect(roletaRepository.distribuir).toHaveBeenCalled();
    }
  });

  test('gerente e diretor não mexem em corretor de fora; diretor sem diretoria não libera ninguém', async () => {
    const { service, roletaRepository } = cenario();
    await expect(service.definirApto(C2, true, gerente)).rejects.toMatchObject({ code: 'FORBIDDEN' });
    await expect(service.definirApto(C2, true, diretor)).rejects.toMatchObject({ code: 'FORBIDDEN' });
    await expect(service.definirApto(C1, true, { id: 'd2', cargo: 'diretor', diretoria_id: null })).rejects.toMatchObject({ code: 'FORBIDDEN' });
    expect(roletaRepository.atualizarApto).not.toHaveBeenCalled();
  });

  test('admin só libera quem não tem gerente nem diretor ativo', async () => {
    const admin = { id: 'a1', cargo: 'admin' };
    await expect(cenario().service.definirApto(C1, true, admin)).rejects.toMatchObject({ code: 'FORBIDDEN' });
    await expect(cenario({ gerentes: [] }).service.definirApto(C1, true, admin)).rejects.toMatchObject({ message: 'Chegou depois das 10h: quem libera é o diretor Bia.' });
    await expect(cenario({ time: null }).service.definirApto(C1, true, admin)).resolves.toMatchObject({ apto: true });
    const inativos = { gerentes: [pessoa('g1', 'Ana', { ativo: false })], diretores: [pessoa('d1', 'Bia', { diretoria_id: 'dir1', status: 'recusado' })] };
    await expect(cenario(inativos).service.definirApto(C1, true, admin)).resolves.toMatchObject({ apto: true });
  });

  test('fora da lista de hoje: 404', async () => {
    await expect(cenario({ chegada: null }).service.definirApto(C1, true, gerente)).rejects.toMatchObject({ code: 'NOT_FOUND' });
  });

  test('o painel diz quem libera e se o usuário pode', async () => {
    const recepcao = await cenario().service.hoje({ cargo: 'recepcao' });
    expect(recepcao.chegadas[0]).toMatchObject({ depoisDas10: true, podeLiberar: false, quemLibera: 'o gerente Ana ou o diretor Bia' });
    const semEquipe = cenario({ time: null });
    expect((await semEquipe.service.hoje({ cargo: 'recepcao' })).chegadas[0]).toMatchObject({ podeLiberar: false, quemLibera: 'o admin' });
    expect((await semEquipe.service.hoje({ cargo: 'admin' })).chegadas[0].podeLiberar).toBe(true);
    expect((await cenario({ chegada: cedo }).service.hoje({ cargo: 'recepcao' })).chegadas[0]).not.toHaveProperty('depoisDas10');
  });

  test('atrasados: só os da própria equipe que chegaram depois das 10h, com a roleta aberta', async () => {
    const lista = [{ ...tarde, corretor: { nome: 'Bruno' } }, { ...tarde, corretor_id: C2, corretor: { nome: 'Carla' } }];
    const { service, roletaRepository } = cenario();
    roletaRepository.listarChegadas.mockResolvedValue(lista);
    const esperado = [{ corretorId: C1, nome: 'Bruno', equipe: 'Time A', chegouEm: tarde.chegou_em, apto: false }];
    await expect(service.atrasados(gerente)).resolves.toEqual({ atrasados: esperado });
    await expect(service.atrasados(diretor)).resolves.toEqual({ atrasados: esperado });
    await expect(cenario({ chegada: cedo }).service.atrasados(gerente)).resolves.toEqual({ atrasados: [] });
    roletaRepository.feriado.mockResolvedValue('Natal');
    await expect(service.atrasados(gerente)).resolves.toEqual({ atrasados: [] });
  });
});

describe('roleta: focos', () => {
  test('gerente só define foco de corretor da própria equipe', async () => {
    const { service, roletaRepository } = setup();
    await expect(service.definirFocos({ id: 'g1', cargo: 'gerente' }, C2, [E1])).rejects.toMatchObject({ code: 'FORBIDDEN' });
    expect(roletaRepository.substituirFocos).not.toHaveBeenCalled();
  });

  test('salva sem repetir e recusa empreendimento que não existe', async () => {
    const { service, roletaRepository } = setup();
    await expect(service.definirFocos({ id: 'g1', cargo: 'gerente' }, C1, [E1, E1])).resolves.toEqual({ corretorId: C1, focos: [E1] });
    expect(roletaRepository.substituirFocos).toHaveBeenCalledWith(C1, [E1], 'g1');
    await expect(service.definirFocos({ id: 'g1', cargo: 'gerente' }, C1, ['bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb'])).rejects.toMatchObject({ code: 'VALIDATION_ERROR' });
    await expect(service.definirFocos({ id: 'g1', cargo: 'gerente' }, C1, 'x')).rejects.toMatchObject({ code: 'VALIDATION_ERROR' });
  });

  test('lista os focos dos corretores da equipe', async () => {
    const { service } = setup({ repo: { listarFocos: jest.fn().mockResolvedValue([{ corretor_id: C1, empreendimento_id: E1 }]) } });
    const r = await service.listarFocos({ id: 'g1', cargo: 'gerente' });
    expect(r.corretores).toEqual([{ id: C1, nome: 'Bruno', equipe: 'Time A', focos: [E1] }]);
    expect(r.empreendimentos[0]).toMatchObject({ id: E1, nome: 'Araçá Prime' });
  });
});

describe('lead do site entra na roleta', () => {
  test('depois de registrar, pede a distribuição sem esperar', async () => {
    const roleta = { distribuirEmSegundoPlano: jest.fn() };
    const leadRepository = { registrarDoSite: jest.fn().mockResolvedValue({ leadId: 'l1', repetido: false }) };
    const service = new LeadService({ leadRepository, clienteRepository: {}, roleta });
    await expect(service.criar({ nome: 'Ana', email: 'ana@email.com', telefone: '81988765432' })).resolves.toEqual({ leadId: 'l1', repetido: false });
    expect(roleta.distribuirEmSegundoPlano).toHaveBeenCalledTimes(1);
  });
});
