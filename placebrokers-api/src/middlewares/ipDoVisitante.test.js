'use strict';

const http = require('node:http');
const express = require('express');
const { aplicarSeguranca } = require('./seguranca');

const antes = process.env.RENDER;
let servidor;

beforeAll(async () => {
  process.env.RENDER = 'true';
  jest.spyOn(console, 'log').mockImplementation(() => {});
  const app = express();
  aplicarSeguranca(app);
  app.get('/ip', (req, res) => res.json({ ip: req.ip }));
  servidor = await new Promise((ok) => { const s = app.listen(0, () => ok(s)); });
});

afterAll(async () => {
  if (antes === undefined) delete process.env.RENDER; else process.env.RENDER = antes;
  jest.restoreAllMocks();
  await new Promise((ok) => servidor.close(ok));
});

const ipVisto = (encaminhado) => new Promise((ok, falhou) => {
  http.get({ port: servidor.address().port, path: '/ip', headers: { 'X-Forwarded-For': encaminhado } }, (res) => {
    let corpo = '';
    res.on('data', (p) => { corpo += p; }).on('end', () => ok(JSON.parse(corpo).ip));
  }).on('error', falhou);
});

// No Render o pedido passa por três proxies. Lendo o errado, todos os visitantes dividem o mesmo limite.
test('no Render, o IP é o do visitante, e não o do proxy interno', async () => {
  expect(await ipVisto('198.51.100.7, 172.68.10.1, 10.198.3.4')).toBe('198.51.100.7');
});

test('IP inventado pelo visitante no cabeçalho não vale', async () => {
  expect(await ipVisto('1.2.3.4, 198.51.100.7, 172.68.10.1, 10.198.3.4')).toBe('198.51.100.7');
});
