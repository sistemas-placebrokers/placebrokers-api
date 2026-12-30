'use strict';

process.env.SUPABASE_URL ??= 'https://exemplo.supabase.co';
process.env.SUPABASE_ANON_KEY ??= 'chave-falsa';
process.env.SUPABASE_SERVICE_ROLE_KEY ??= 'chave-falsa';

const { me } = require('./authController');

test('GET /auth/me manda o WhatsApp e o aviso de senha temporária', async () => {
  const res = { status: jest.fn().mockReturnThis(), json: jest.fn() };
  await me({ user: { id: 'u1', nome: 'Ana Teste', email: 'ana@exemplo.com', cargo: 'gerente', telefone: '81900000001', trocar_senha: true } }, res);
  expect(res.json).toHaveBeenCalledWith({ user: expect.objectContaining({ role: 'gerente', telefone: '81900000001', trocarSenha: true }) });
});
