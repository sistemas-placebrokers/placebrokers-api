'use strict';

jest.mock('../config/supabase', () => ({ supabaseAdmin: { from: jest.fn() } }));

const { supabaseAdmin } = require('../config/supabase');
const { CandidaturaRepository } = require('./candidaturaRepository');

// Com um dado só, qualquer pessoa trocaria a candidatura (e apagaria o currículo) de outra sabendo o e-mail dela.
test('só é a mesma pessoa se o e-mail e o telefone forem iguais', async () => {
  const consulta = {};
  for (const m of ['select', 'eq', 'is', 'limit']) consulta[m] = jest.fn(() => consulta);
  consulta.maybeSingle = jest.fn().mockResolvedValue({ data: null, error: null });
  supabaseAdmin.from.mockReturnValue(consulta);

  await new CandidaturaRepository().buscarMesmaPessoa({ email: 'a@exemplo.com', telefone: '81999990000', vagaId: null });

  expect(supabaseAdmin.from).toHaveBeenCalledTimes(1);
  expect(consulta.eq).toHaveBeenCalledWith('email', 'a@exemplo.com');
  expect(consulta.eq).toHaveBeenCalledWith('telefone', '81999990000');
});
