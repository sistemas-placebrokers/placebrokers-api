'use strict';

const { AppError } = require('../errors/AppError');

/** @param {{ painelLeadsService: import('../services/painelLeadsService').PainelLeadsService }} deps */
function criarPainelLeadsController({ painelLeadsService }) {
  const acao = (fn) => async (req, res) => {
    try {
      return res.status(200).json(await fn(req));
    } catch (e) {
      if (e instanceof AppError) {
        return res.status(e.statusCode).json({ code: e.code, message: e.message, fieldErrors: e.fieldErrors });
      }
      console.error(e);
      return res.status(500).json({ code: 'SERVER_ERROR', message: 'Erro interno no servidor.' });
    }
  };
  return {
    listar: acao((req) => painelLeadsService.listar(req.user)),
    pegar: acao(async (req) => ({ lead: await painelLeadsService.pegar(req.params.id, req.user) })),
    salvarLimites: acao(async (req) => ({ limites: await painelLeadsService.salvarLimites(req.body) })),
  };
}

module.exports = { criarPainelLeadsController };
