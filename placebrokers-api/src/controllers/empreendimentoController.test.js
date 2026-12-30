'use strict';

const mockBuscarPorId = jest.fn();
jest.mock('../config/supabase', () => ({ supabaseAdmin: {} }));
jest.mock('../repositories/empreendimentoRepository', () => ({ EmpreendimentoRepository: class {} }));
jest.mock('../repositories/painelAdmRepository', () => ({ PainelAdmRepository: class {} }));
jest.mock('../services/uploadService', () => ({ UploadService: class {} }));
jest.mock('../services/empreendimentoImagensService', () => ({ EmpreendimentoImagensService: class {} }));
jest.mock('../services/empreendimentoService', () => ({
  EmpreendimentoService: class { buscarPorId(...a) { return mockBuscarPorId(...a); } },
}));

const { buscarPorId } = require('./empreendimentoController');

function response() {
  return { code: 200, body: null,
    status(n) { this.code = n; return this; },
    json(data) { this.body = data; return this; },
  };
}

test('id em formato inválido (/empreendimentos/abc) responde 404, não 500', async () => {
  mockBuscarPorId.mockRejectedValue({ code: '22P02', message: 'invalid input syntax for type uuid: "abc"' });
  const res = response();

  await buscarPorId({ params: { id: 'abc' }, user: null }, res);

  expect(res.code).toBe(404);
  expect(res.body).toMatchObject({ code: 'NOT_FOUND' });
});
