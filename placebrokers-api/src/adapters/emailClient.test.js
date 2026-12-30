'use strict';

const { criarEmailClient } = require('./emailClient');

test('desiste se o Resend não responder', async () => {
  const fetchImpl = jest.fn().mockResolvedValue({ ok: true, json: async () => ({ id: 'e1' }) });
  await criarEmailClient({ env: { RESEND_API_KEY: 're_teste' }, fetchImpl }).enviar({ para: 'a@exemplo.com', assunto: 'x', html: 'x', texto: 'x' });
  expect(fetchImpl.mock.calls[0][1].signal).toBeInstanceOf(AbortSignal);
});
