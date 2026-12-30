'use strict';

const { Router } = require('express');
const { AprovacaoClienteService } = require('../services/aprovacaoClienteService');
const { ClienteRepository } = require('../repositories/clienteRepository');
const { EquipeRepository } = require('../repositories/equiperepository');
const { notificacoes } = require('../services/notificacaoService');
const { AppError } = require('../errors/AppError');
const { authMiddleware } = require('../middlewares/authMiddleware');
const { requireRole } = require('../middlewares/requireRole');

const service = new AprovacaoClienteService({
  clienteRepository: new ClienteRepository(),
  equipeRepository: new EquipeRepository(),
  avisos: { avisarClienteDecidido: (...args) => notificacoes().avisarClienteDecidido(...args) },
});
const router = Router();

const tratar = (acao) => async (req, res) => {
  try {
    return res.status(200).json(await acao(req));
  } catch (e) {
    if (e instanceof AppError) return res.status(e.statusCode).json({ code: e.code, message: e.message, fieldErrors: e.fieldErrors });
    console.error(e);
    return res.status(500).json({ code: 'SERVER_ERROR', message: 'Erro interno do servidor.' });
  }
};

router.use(authMiddleware);

// Clientes cadastrados pelo corretor: o gerente decide os da equipe dele; o admin, todos.
router.get('/clientes', requireRole('gerente', 'admin'), tratar(async (req) => ({ clientes: await service.listar(req.user) })));
router.patch('/clientes/:id', requireRole('gerente', 'admin'), tratar((req) => service.decidir(req.params.id, req.body?.aprovado, req.user)));

module.exports = router;
