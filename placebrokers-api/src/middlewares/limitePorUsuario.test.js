'use strict';

jest.mock('./consultarSessao', () => ({ consultarSessao: jest.fn() }));

const { consultarSessao } = require('./consultarSessao');
const { authMiddleware } = require('./authMiddleware');
const { limitadores } = require('./seguranca');

const criarRes = () => ({ statusCode: 200, setHeader() {}, status(n) { this.statusCode = n; return this; }, json() { return this; } });

// Mesmo caminho da API: limite por conexão e depois a conferência do login. Devolve o status.
async function pedir({ ip, token }) {
  const req = { ip, method: 'GET', baseUrl: '/leads', path: '/meus', headers: token ? { authorization: `Bearer ${token}` } : {} };
  const res = criarRes();
  let passou = false;
  limitadores.global(req, res, () => { passou = true; });
  if (passou) await authMiddleware(req, res, () => {});
  return res.statusCode;
}

beforeEach(() => {
  consultarSessao.mockImplementation(async (token) => (token.startsWith('falso')
    ? { autenticado: false, profile: null }
    : { autenticado: true, profile: { id: token, cargo: 'corretor', status: 'aprovado', ativo: true } }));
});

test('200 corretores no mesmo Wi-Fi, com 4 pedidos por minuto cada: ninguém é bloqueado', async () => {
  const status = [];
  for (let volta = 0; volta < 4; volta++) {
    for (let c = 0; c < 200; c++) status.push(await pedir({ ip: 'place', token: `corretor-${c}` }));
  }
  expect(status.filter((s) => s !== 200)).toHaveLength(0);
});

test('sem login ou com token falso, a conexão continua limitada a 600 por minuto', async () => {
  const status = [];
  for (let i = 0; i < 601; i++) status.push(await pedir({ ip: 'robo', token: i % 2 ? `falso-${i}` : null }));
  expect(status.slice(0, 600).every((s) => s === 401)).toBe(true);
  expect(status[600]).toBe(429);
});

test('estreia: 200 corretores se cadastram na mesma hora, na mesma internet', () => {
  let passaram = 0;
  for (let c = 0; c < 200; c++) limitadores.cadastro({ ip: 'place' }, criarRes(), () => { passaram += 1; });
  expect(passaram).toBe(200);
});

test('manhã cheia: 60 senhas erradas de pessoas diferentes na mesma internet não travam o login de todos', () => {
  let passaram = 0;
  for (let i = 0; i < 60; i++) {
    let terminar = () => {};
    const res = { ...criarRes(), statusCode: 401, on: (_evento, fn) => { terminar = fn; } };
    limitadores.loginPorIp({ ip: 'place' }, res, () => { passaram += 1; });
    terminar();
  }
  expect(passaram).toBe(60);
});

test('200 senhas ao mesmo tempo no mesmo e-mail: só 5 chegam ao login', () => {
  let passaram = 0;
  // Nenhuma resposta voltou ainda: o limite não pode esperar por ela para contar.
  for (let i = 0; i < 200; i++) limitadores.loginPorEmail({ ip: 'robo', body: { email: 'vitima@exemplo.com' } }, { ...criarRes(), on() {} }, () => { passaram += 1; });
  expect(passaram).toBe(5);
});

test('quem acerta a senha não gasta tentativa', () => {
  let passaram = 0;
  for (let i = 0; i < 20; i++) {
    const res = { ...criarRes(), on: (_evento, fn) => { res.terminar = fn; } };
    limitadores.loginPorEmail({ ip: 'casa', body: { email: 'ana@exemplo.com' } }, res, () => { passaram += 1; });
    res.terminar();
  }
  expect(passaram).toBe(20);
});

test('troca de foto conta por pessoa, não pela internet da Place', () => {
  let passaram = 0;
  for (let c = 0; c < 50; c++) limitadores.fotoPerfil({ ip: 'place', userId: `foto-${c}` }, criarRes(), () => { passaram += 1; });
  expect(passaram).toBe(50);
});

test('um usuário sozinho passando de 300 por minuto é bloqueado, sem atrapalhar o colega', async () => {
  for (let i = 0; i < 300; i++) expect(await pedir({ ip: 'sala', token: 'apressado' })).toBe(200);
  expect(await pedir({ ip: 'sala', token: 'apressado' })).toBe(429);
  expect(await pedir({ ip: 'sala', token: 'colega' })).toBe(200);
});
