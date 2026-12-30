'use strict';

const { Router } = require('express');
const { AgendamentoService } = require('../services/agendamentoService');
const { AgendamentoRepository } = require('../repositories/agendamentoRepository');
const { LeadService } = require('../services/leadService');
const { LeadRepository } = require('../repositories/leadRepository');
const { ClienteRepository } = require('../repositories/clienteRepository');
const { EquipeRepository } = require('../repositories/equiperepository');
const { LeadAtividadeService } = require('../services/leadAtividadeService');
const { LeadAtividadeRepository } = require('../repositories/leadAtividadeRepository');
const { authMiddleware } = require('../middlewares/authMiddleware');
const { requireRole } = require('../middlewares/requireRole');

const equipeRepository = new EquipeRepository();
const leadRepository = new LeadRepository();
const leadService = new LeadService({ leadRepository, clienteRepository: new ClienteRepository() });
const agendamentoService = new AgendamentoService({ agendamentoRepository: new AgendamentoRepository() });
const atividadeService = new LeadAtividadeService({ leadRepository, atividadeRepository: new LeadAtividadeRepository() });

const router = Router();

router.use(authMiddleware, requireRole('gerente'));

async function contexto(usuario) {
  // Seleciona apenas perfis das equipes administradas por este gerente.
  const equipes = await equipeRepository.listarTimesDoGerente(usuario.id);
  const [todos, diretorias] = await Promise.all([
    equipeRepository.listarMembrosPorEquipes(equipes.map((e) => e.id)),
    equipeRepository.listarDiretorias(),
  ]);
  const membros = todos.filter((m) => m.cargo === 'corretor' && m.status === 'aprovado' && equipes.some((e) => e.id === m.equipe_id));
  return {
    equipes: equipes.map((e) => ({
      id: e.id,
      nome: e.nome,
      sede: e.sede ?? null,
      diretoria: diretorias.find((d) => d.id === e.diretoria_id)?.nome ?? null,
    })),
    membros: membros.map((m) => ({ id: m.id, nome: m.nome, email: m.email, telefone: m.telefone ?? null, ativo: m.ativo, equipeId: m.equipe_id })),
  };
}

function tratar(acao) {
  return async (req, res) => {
    try {
      return res.status(200).json(await acao(req));
    } catch (error) {
      console.error(error);
      return res.status(500).json({ code: 'SERVER_ERROR', message: 'Erro interno do servidor.' });
    }
  };
}

router.get('/equipe', tratar((req) => contexto(req.user)));

router.get('/leads', tratar(async (req) => {
  const { membros } = await contexto(req.user);
  const ids = membros.map((m) => m.id);
  // Leads de corretor desativado que ficaram com o gerente vêm junto, para ele distribuir.
  const comGerente = await leadService.listarAguardandoGerente(req.user.id);
  if (!ids.length) return { leads: comGerente };
  // O filtro de carteira agora e realizado diretamente no banco.
  return { leads: [...comGerente, ...(await leadService.listarPorCorretores(ids))] };
}));

// Histórico do lead (só leitura), inclusive o de quando ele passou por outro corretor.
router.get('/leads/:id/atividades', async (req, res) => {
  try {
    const { membros } = await contexto(req.user);
    return res.status(200).json({ atividades: await atividadeService.listarDaEquipe(req.params.id, membros.map((m) => m.id), req.user.id) });
  } catch (error) {
    if (error?.statusCode) return res.status(error.statusCode).json({ code: error.code, message: error.message, fieldErrors: error.fieldErrors });
    console.error(error);
    return res.status(500).json({ code: 'SERVER_ERROR', message: 'Erro interno do servidor.' });
  }
});

router.get('/agendamentos', tratar(async (req) => {
  const { membros } = await contexto(req.user);
  const ids = membros.map((m) => m.id);
  if (!ids.length) return { agendamentos: [] };
  return { agendamentos: await agendamentoService.listarPorCorretores(ids) };
}));

// Lead parado (sem ligação/WhatsApp há 15 min ou mais) e números de atendimento dos últimos 30 dias.
router.get('/desempenho', tratar(async (req) => {
  const { membros } = await contexto(req.user);
  const { DesempenhoRepository } = require('../repositories/desempenhoRepository');
  const { calcularDesempenho } = require('../services/desempenhoEquipe');
  const agora = new Date();
  const dias = 30;
  const dados = await new DesempenhoRepository().carregar(
    membros.map((m) => m.id),
    new Date(agora.getTime() - dias * 24 * 60 * 60 * 1000).toISOString(),
  );
  return calcularDesempenho({ membros, ...dados, agora, dias });
}));

/**
 */
router.patch('/leads/:id/corretor', async (req, res) => {
  try {
    const { membros } = await contexto(req.user);
    const ids = new Set(membros.filter((m) => m.ativo).map((m) => m.id));
    const { corretorId } = req.body ?? {};

    if (!corretorId || !ids.has(corretorId)) {
      return res.status(400).json({ code: 'VALIDATION_ERROR', message: 'Escolha um corretor da sua equipe.', fieldErrors: { corretorId: 'Corretor fora da sua equipe.' } });
    }
    const lead = await leadRepository.buscarPorId(req.params.id);
    if (!lead) return res.status(404).json({ code: 'NOT_FOUND', message: 'Lead não encontrado.' });
    const comEle = !lead.corretor?.id && lead.aguardando_gerente_id === req.user.id;
    if (!comEle && (!lead.corretor?.id || !new Set(membros.map((m) => m.id)).has(lead.corretor.id))) {
      return res.status(403).json({ code: 'FORBIDDEN', message: 'Esse lead não está com um corretor da sua equipe.' });
    }
    if (lead.status === 'convertido') {
      return res.status(409).json({ code: 'CONFLICT', message: 'Este lead já virou cliente: o cliente e as vendas ficam com o corretor que atendeu.' });
    }
    return res.status(200).json({ lead: await leadService.atribuirCorretor(req.params.id, corretorId, req.user) });
  } catch (error) {
    if (error?.statusCode) return res.status(error.statusCode).json({ code: error.code, message: error.message, fieldErrors: error.fieldErrors });
    console.error(error);
    return res.status(500).json({ code: 'SERVER_ERROR', message: 'Erro interno do servidor.' });
  }
});

// Saída do lead marcada pelo gerente (os motivos estão em leadService).
router.patch('/leads/:id/saida', async (req, res) => {
  try {
    const { membros } = await contexto(req.user);
    const lead = await leadRepository.buscarPorId(req.params.id);
    if (!lead) return res.status(404).json({ code: 'NOT_FOUND', message: 'Lead não encontrado.' });
    const comEle = !lead.corretor?.id && lead.aguardando_gerente_id === req.user.id;
    if (!comEle && !membros.some((m) => m.id === lead.corretor?.id)) {
      return res.status(403).json({ code: 'FORBIDDEN', message: 'Esse lead não está com um corretor da sua equipe.' });
    }
    return res.status(200).json({ lead: await leadService.marcarSaida(req.params.id, req.body?.motivo, req.user) });
  } catch (error) {
    if (error?.statusCode) return res.status(error.statusCode).json({ code: error.code, message: error.message, fieldErrors: error.fieldErrors });
    console.error(error);
    return res.status(500).json({ code: 'SERVER_ERROR', message: 'Erro interno do servidor.' });
  }
});

module.exports = router;
