'use strict';

const Sentry = require('@sentry/node');

// O padrão do Sentry 11 é mandar IP, cookies, cabeçalhos, corpo, variáveis e dados do banco. Aqui vai só o erro e a rota (LGPD).
const SEM_DADOS_PESSOAIS = {
  userInfo: false,
  cookies: false,
  httpHeaders: false,
  httpBodies: [],
  urlQueryParams: false,
  databaseQueryData: false,
  stackFrameVariables: false,
};

// O erro do banco traz a linha inteira em "details" (nome, telefone). O dataCollection não cobre isso.
function semDetalheDoBanco(evento) {
  if (evento.extra?.__serialized__) delete evento.extra.__serialized__.details;
  return evento;
}

/** Chamar antes de carregar o app. Sem SENTRY_DSN_API, fica desligado. */
function iniciarSentry(opcoes = {}) {
  Sentry.init({
    dsn: process.env.SENTRY_DSN_API,
    environment: process.env.NODE_ENV,
    tracesSampleRate: 0.1,
    dataCollection: SEM_DADOS_PESSOAIS,
    beforeSend: semDetalheDoBanco,
    // O que a API escreve no console pode ter o mesmo detalhe do banco.
    beforeBreadcrumb: (registro) => (registro.category === 'console' ? null : registro),
    ...opcoes,
  });
}

module.exports = { iniciarSentry };
