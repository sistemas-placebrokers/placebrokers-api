'use strict';

const { Router } = require('express');
const { registrarEvento, dashboard, meusAcessos, procura, desempenho } = require('../controllers/metricascontroller');
const { authMiddleware } = require('../middlewares/authMiddleware');
const { optionalAuthMiddleware } = require('../middlewares/optionalAuthMiddleware');
const { requireRole } = require('../middlewares/requireRole');
const { limitadores } = require('../middlewares/seguranca');

const router = Router();

router.post('/eventos', limitadores.eventos, optionalAuthMiddleware, registrarEvento);

// Público: quantas pessoas viram o empreendimento (agregado, com mínimo; nada de dado pessoal).
router.get('/procura/:empreendimentoId', limitadores.eventos, procura);

router.get('/meus-acessos', authMiddleware, meusAcessos);

// Diretor: o controller força a diretoria dele.
router.get('/dashboard', authMiddleware, requireRole('admin', 'diretor'), dashboard);

// Painel de desempenho (UC11): o service limita o que cada cargo vê.
router.get('/desempenho', authMiddleware, requireRole('admin', 'diretor', 'gerente', 'corretor'), desempenho);

module.exports = router;
