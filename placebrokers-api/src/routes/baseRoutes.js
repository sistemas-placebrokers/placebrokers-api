'use strict';

const { Router } = require('express');
const { BaseService } = require('../services/baseService');
const { BaseRepository } = require('../repositories/baseRepository');
const { EquipeRepository } = require('../repositories/equiperepository');
const { AppError } = require('../errors/AppError');
const { authMiddleware } = require('../middlewares/authMiddleware');
const { requireRole } = require('../middlewares/requireRole');

const service = new BaseService({ baseRepository: new BaseRepository(), equipeRepository: new EquipeRepository() });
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

// Base para campanha: o gerente gera a da equipe dele; o diretor, a da diretoria dele.
router.get('/', requireRole('gerente', 'diretor'), tratar(async (req) => ({ bases: await service.listar(req.user) })));
router.post('/', requireRole('gerente', 'diretor'), tratar((req) => service.gerar(req.body ?? {}, req.user)));

module.exports = router;
