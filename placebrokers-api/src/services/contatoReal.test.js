'use strict';

// Só conversa recomeça as 72 horas do lead parado (o prazo em si é do banco: lead_parado_contato_real.test.sql).

const { LeadAtividadeService } = require('./leadAtividadeService');
const { LeadService, toPublicLead } = require('./leadService');
const { NotificacaoService } = require('./notificacaoService');

const corretor = { id: 'c1', nome: 'Caio', cargo: 'corretor', equipe_id: 'e1' };
const amanha = new Date(Date.now() + 86400000).toISOString();

describe('resultado do contato', () => {
  const registrar = async (dados) => {
    const atividadeRepository = { criar: jest.fn().mockImplementation(async (d) => ({ id: 't1', ...d })) };
    const s = new LeadAtividadeService({ leadRepository: { buscarPorId: jest.fn().mockResolvedValue({ id: 'l1', corretor: { id: 'c1' } }) }, atividadeRepository });
    return (await s.registrar('l1', corretor, dados)).resultado;
  };

  test.each([
    ['abrir o WhatsApp', { tipo: 'whatsapp', descricao: 'Abriu a conversa no WhatsApp pelo app.' }],
    ['tocar em ligar', { tipo: 'ligacao', descricao: 'Ligou para o cliente pelo app.' }],
    ['observação solta', { tipo: 'observacao', descricao: 'Cliente parece interessado.' }],
    ['texto de uma letra', { tipo: 'ligacao', descricao: 'a' }],
    ['lembrete sem nota', { tipo: 'observacao', proximoContatoEm: amanha }],
    ['e-mail enviado', { tipo: 'email', descricao: 'Mandei a tabela por e-mail.' }],
  ])('%s não conta como conversa', async (_, dados) => {
    await expect(registrar(dados)).resolves.toBeNull();
  });

  test.each([
    ['conversa informada', { tipo: 'whatsapp', resultado: 'conversou', descricao: 'Pediu simulação.' }],
    ['ligação descrita à mão', { tipo: 'ligacao', descricao: 'Quer 2 quartos em Boa Viagem.' }],
    ['retorno combinado com nota', { tipo: 'observacao', descricao: 'Pediu para ligar depois do almoço', proximoContatoEm: amanha }],
  ])('%s conta', async (_, dados) => {
    await expect(registrar(dados)).resolves.toBe('conversou');
  });

  test('não atendeu vira tentativa, com a frase pronta', async () => {
    await expect(registrar({ tipo: 'ligacao', resultado: 'nao_atendeu' })).resolves.toBe('nao_atendeu');
  });

  test('conversa sem dizer o que ficou combinado, ou resultado inventado, é recusada', async () => {
    await expect(registrar({ tipo: 'ligacao', resultado: 'conversou', descricao: 'ok' })).rejects.toMatchObject({ code: 'VALIDATION_ERROR' });
    await expect(registrar({ tipo: 'ligacao', resultado: 'conversou', descricao: 'Ligou para o cliente pelo app.' })).rejects.toMatchObject({ code: 'VALIDATION_ERROR' });
    await expect(registrar({ tipo: 'ligacao', resultado: 'vendeu', descricao: 'Vendeu na hora.' })).rejects.toMatchObject({ code: 'VALIDATION_ERROR' });
  });
});

describe('conversa repetida na mesma etapa', () => {
  // O banco decide (lead_precisa_avancar.test.sql); aqui, o que a API grava e conta para a tela.
  const montar = (lead) => {
    const atividadeRepository = { criar: jest.fn().mockImplementation(async (d) => ({ id: 't1', criado_em: '2026-12-24T12:00:00Z', ...d })) };
    const leadRepository = { buscarPorId: jest.fn().mockResolvedValue({ id: 'l1', corretor: { id: 'c1' }, criado_em: '2026-12-01T12:00:00Z', ...lead }) };
    return { atividadeRepository, s: new LeadAtividadeService({ leadRepository, atividadeRepository }) };
  };

  test('avanço do cliente vai junto com a conversa e o prazo recomeça', async () => {
    const { s, atividadeRepository } = montar({ movimentado_em: '2026-12-24T12:00:00Z', etapas: ['interesse'], etapa_conversas: 1 });
    await expect(s.registrar('l1', corretor, { tipo: 'whatsapp', resultado: 'conversou', descricao: 'Pediu simulação.', etapa: 'interesse' }))
      .resolves.toMatchObject({ renovou: true, precisaAvancar: false, etapas: ['interesse'] });
    expect(atividadeRepository.criar).toHaveBeenCalledWith(expect.objectContaining({ etapa: 'interesse' }));
  });

  test('depois do limite, a tela fica sabendo que o prazo não recomeçou', async () => {
    const { s } = montar({ movimentado_em: '2026-12-22T12:00:00Z', etapas: [], etapa_conversas: 2 });
    await expect(s.registrar('l1', corretor, { tipo: 'whatsapp', resultado: 'conversou', descricao: 'Vai pensar.' }))
      .resolves.toMatchObject({ renovou: false, precisaAvancar: true });
  });

  test('etapa inventada, de visita (quem marca é a agenda) ou sem conversa é recusada', async () => {
    const { s } = montar({});
    for (const dados of [{ etapa: 'venda' }, { etapa: 'visita_realizada' }, { etapa: 'documentos', resultado: 'nao_atendeu' }]) {
      await expect(s.registrar('l1', corretor, { tipo: 'ligacao', resultado: 'conversou', descricao: 'Falou comigo.', ...dados })).rejects.toMatchObject({ code: 'VALIDATION_ERROR' });
    }
  });

  test('lead que o próprio corretor trouxe não tem prazo, então não cobra avanço', () => {
    const criado = '2026-12-01T12:00:00Z';
    expect(toPublicLead({ origem: 'corretor', criado_em: criado, atribuido_em: criado, etapa_conversas: 2 }).precisaAvancar).toBe(false);
    expect(toPublicLead({ origem: 'site', criado_em: criado, atribuido_em: criado, etapa_conversas: 2 }).precisaAvancar).toBe(true);
  });
});

describe('o corretor encerra o lead', () => {
  const lead = { id: 'l1', nome: 'Ana', status: 'em_atendimento', corretor: { id: 'c1' } };
  const encerrado = { ...lead, status: 'perdido', saida_motivo: 'desistiu', saida_por: 'c1', saida_em: '2026-12-23T12:00:00Z' };
  const montar = (atual = lead, depois = encerrado) => {
    const leadRepository = {
      buscarPorId: jest.fn().mockResolvedValueOnce(atual).mockResolvedValue(depois),
      atualizarStatus: jest.fn().mockResolvedValue({ ...lead, status: 'novo' }),
      marcarSaida: jest.fn().mockResolvedValue(),
      atribuirCorretor: jest.fn().mockResolvedValue(encerrado),
      anotarNoHistorico: jest.fn().mockResolvedValue(),
    };
    const avisos = { avisarLeadEncerrado: jest.fn() };
    const clienteRepository = { moverDoLeadParaCorretor: jest.fn(), buscarPorLeadId: jest.fn() };
    return { leadRepository, avisos, clienteRepository, s: new LeadService({ leadRepository, clienteRepository, avisos }) };
  };

  test('encerra com motivo, avisa o gerente e fica marcado como encerrado por ele', async () => {
    const { s, leadRepository, avisos } = montar();
    await expect(s.encerrar('l1', 'desistiu', corretor)).resolves.toMatchObject({ status: 'perdido', saidaMotivo: 'desistiu', encerradoPeloCorretor: true });
    expect(leadRepository.marcarSaida).toHaveBeenCalledWith('l1', 'c1', 'desistiu');
    expect(avisos.avisarLeadEncerrado).toHaveBeenCalledWith(corretor, 'Ana', 'desistiu');
  });

  test('sem motivo não encerra: o "perdido" solto escondia o lead do painel', async () => {
    const { s, leadRepository } = montar();
    await expect(s.atualizarStatus('l1', 'perdido', corretor)).rejects.toMatchObject({ statusCode: 403 });
    await expect(s.encerrar('l1', 'qualquer', corretor)).rejects.toMatchObject({ statusCode: 400 });
    expect(leadRepository.atualizarStatus).not.toHaveBeenCalled();
    expect(leadRepository.marcarSaida).not.toHaveBeenCalled();
  });

  test('não reabre sozinho nem agenda visita por ele; lead de outro é recusado', async () => {
    await expect(montar(encerrado).s.atualizarStatus('l1', 'em_atendimento', corretor)).rejects.toMatchObject({ statusCode: 409 });
    await expect(montar(encerrado).s.garantirCliente('l1', corretor)).rejects.toMatchObject({ statusCode: 409 });
    await expect(montar(encerrado).s.encerrar('l1', 'desistiu', corretor)).rejects.toMatchObject({ statusCode: 409 });
    await expect(montar().s.encerrar('l1', 'desistiu', { id: 'c2', cargo: 'corretor' })).rejects.toMatchObject({ statusCode: 403 });
  });

  test('o gerente reabre ao passar o lead, para o mesmo corretor ou para outro', async () => {
    const { s, leadRepository } = montar();
    await expect(s.atribuirCorretor('l1', 'c1', { id: 'g1', nome: 'Gil', cargo: 'gerente' })).resolves.toMatchObject({ status: 'novo', saidaMotivo: null });
    expect(leadRepository.atualizarStatus).toHaveBeenCalledWith('l1', 'novo');
  });

  test('o aviso vai para o gerente da equipe', async () => {
    const entregarParaUsuario = jest.fn().mockResolvedValue({ enviados: 1 });
    await NotificacaoService.prototype.avisarLeadEncerrado.call(
      { ativo: true, repo: { gerenteDaEquipe: async () => 'g1' }, entregarParaUsuario, log: console }, corretor, 'Ana', 'desistiu',
    );
    expect(entregarParaUsuario).toHaveBeenCalledWith('g1', expect.objectContaining({ url: '/gerente/leads', corpo: expect.stringContaining('Ana: desistiu') }));
  });
});
