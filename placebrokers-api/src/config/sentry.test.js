'use strict';

const enviados = [];
const transport = () => ({ send: async (envelope) => { enviados.push(envelope); return {}; }, flush: async () => true });

// Antes do Sentry, que embrulha o console ao ligar.
jest.spyOn(console, 'error').mockImplementation(() => {});
require('./sentry').iniciarSentry({ dsn: 'https://k@o.ingest.sentry.io/1', tracesSampleRate: 1, transport });
const Sentry = require('@sentry/node');
const express = require('express');
const { aplicarErros } = require('../middlewares/seguranca');

let servidor;
beforeAll(async () => {
  const app = express();
  app.use(express.json());
  app.post('/leads', (req, _res, next) => {
    const nomeDoCliente = req.body.nome;
    console.error('registro', nomeDoCliente);
    next(req.query.banco
      ? { code: '23514', message: 'violates check constraint', details: `Failing row contains (${nomeDoCliente})`, hint: null }
      : new Error('falhou'));
  });
  aplicarErros(app);
  servidor = await new Promise((ok) => { const s = app.listen(0, () => ok(s)); });
});

afterAll(async () => {
  jest.restoreAllMocks();
  await new Promise((ok) => servidor.close(ok));
  await Sentry.close();
});

test('o Sentry recebe o erro sem IP, cookie, cabeçalho, corpo, busca nem detalhe do banco', async () => {
  for (const busca of ['tel=VAZOU-busca', 'banco=1&tel=VAZOU-busca']) {
    const r = await fetch(`http://localhost:${servidor.address().port}/leads?${busca}`, {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', Cookie: 'c=VAZOU-cookie', 'X-Teste': 'VAZOU-cabecalho', 'X-Forwarded-For': '203.0.113.77' },
      body: JSON.stringify({ nome: 'VAZOU-corpo' }),
    });
    expect(r.status).toBe(500);
  }
  await Sentry.flush(2000);
  const eventos = enviados.flatMap(([, itens]) => itens).filter(([cabecalho]) => cabecalho.type === 'event').map(([, evento]) => evento);
  expect(eventos).toHaveLength(2);
  expect(eventos[1].extra.__serialized__).toMatchObject({ code: '23514', message: 'violates check constraint' });

  const semCodigoFonte = JSON.stringify(enviados, (chave, valor) => (['pre_context', 'context_line', 'post_context'].includes(chave) ? undefined : valor));
  expect(semCodigoFonte.match(/VAZOU-\w+|203\.0\.113\.77/g)).toBeNull();
});

test('variáveis e dados do banco também ficam desligados', () => {
  expect(Sentry.getClient().getDataCollectionOptions()).toMatchObject({
    userInfo: false, cookies: false, httpBodies: [], urlQueryParams: false, databaseQueryData: false, stackFrameVariables: false,
  });
});
