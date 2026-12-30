'use strict';

const { moldura, rodapeTexto, botao, paragrafo, escapar } = require('./layout');

/**
 * E-mail para o corretor quando o administrador aprova o cadastro dele.
 * @param {{ nome?: string, site: string }} dados
 * @returns {{ assunto: string, html: string, texto: string }}
 */
function emailCadastroAprovado({ nome, site }) {
  const primeiroNome = String(nome ?? '').trim().split(/\s+/)[0] || '';
  const saudacao = primeiroNome ? `Olá, ${primeiroNome}!` : 'Olá!';
  const link = `${site}/login`;
  const texto = [
    saudacao,
    '',
    'Seu cadastro na Place Brokers foi aprovado. Entre com o e-mail e a senha que você criou.',
    '',
    `Entrar: ${link}`,
    '',
    rodapeTexto(),
  ].join('\n');
  const conteudoHtml = `
          <h1 style="margin:0 0 14px;font-size:22px;color:#0b203b">${escapar(saudacao)}</h1>
          ${paragrafo('Seu cadastro na Place Brokers <b>foi aprovado</b>. Entre com o e-mail e a senha que você criou.')}
          ${botao(link, 'Entrar')}`;
  return { assunto: 'Seu cadastro na Place Brokers foi aprovado', html: moldura({ site, preheader: 'Você já pode entrar.', conteudoHtml }), texto };
}

module.exports = { emailCadastroAprovado };
