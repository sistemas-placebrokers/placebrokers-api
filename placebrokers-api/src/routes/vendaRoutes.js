'use strict';

const { Router } = require('express');
const { criar, registrarDaBase, perdidas, listar, vgv, buscar, atualizar, excluir } = require('../controllers/vendacontroller');
const { authMiddleware } = require('../middlewares/authMiddleware');
const { requireRole } = require('../middlewares/requireRole');

const router = Router();

router.use(authMiddleware);

// Proteção por perfil no servidor, inclusive para chamadas diretas à API.
router.post('/', requireRole('corretor'), criar);
router.get('/', requireRole('admin', 'gerente', 'corretor', 'diretor'), listar);
router.get('/vgv', requireRole('admin', 'gerente', 'corretor', 'diretor'), vgv);
// Venda de cliente da base: só o gerente registra; o corretor anterior vê quem vendeu.
router.post('/base', requireRole('gerente'), registrarDaBase);
router.get('/perdidas', requireRole('corretor'), perdidas);
// Depois de /vgv e /perdidas para o :id não engolir esses caminhos.
router.get('/:id', requireRole('admin', 'gerente', 'corretor', 'diretor'), buscar);
// Gerente/admin: confirma ou recusa ({ status }). Corretor: corrige a própria venda pendente.
router.patch('/:id', requireRole('admin', 'gerente', 'corretor'), atualizar);
router.delete('/:id', requireRole('admin', 'corretor'), excluir);

module.exports = router;