'use strict';

const { AppError } = require('../errors/AppError');
const { horario, relogioLocal } = require('./roletaService');

// Aviso de lead novo no celular do corretor.
// - Site (Web Push): precisa de VAPID_PUBLIC_KEY, VAPID_PRIVATE_KEY e VAPID_CONTATO no servidor
//   (geradas com `npx web-push generate-vapid-keys`) e do pacote web-push instalado.
// - App React Native (Expo Notifications): o app manda o token do Expo para POST /notificacoes/inscricao
//   e o back entrega pelo serviço de push do Expo. Não precisa de chave; EXPO_ACCESS_TOKEN é opcional
//   (só se o projeto do Expo exigir). EXPO_PUSH=false desliga.
// - E-mail (opcional): o corretor que ligar "Receber lead novo por e-mail" no Perfil também recebe
//   o aviso pelo Resend (RESEND_API_KEY). O link do e-mail usa SITE_URL.
// Sem nada configurado o resto do sistema funciona normalmente; só não sai notificação.

const INTERVALO_MS = 30 * 1000;
const ESPERA_ROLETA_MS = 2 * 60 * 1000; // tempo para a roleta (1 em 1 min) tentar antes de avisar o admin
const JANELA_MIN = 30; // só avisa lead que chegou ao corretor nos últimos 30 min
// Aviso que não chegou por nenhum canal volta para a fila. Nova tentativa em 30 s, 1, 2, 4 e 8 min
// (cabe na janela de 30 min); depois da última o lead fica como avisado e o erro vai para o log.
const MAX_TENTATIVAS = 6;
const URL_EXPO = 'https://exp.host/--/api/v2/push/send';
const TEMPO_LIMITE_PUSH_MS = 10_000;
// Só os serviços de push dos navegadores: com endereço livre, o servidor mandaria pedidos para onde a pessoa quisesse.
const SERVICOS_DE_PUSH = ['.googleapis.com', '.push.services.mozilla.com', '.notify.windows.com', '.push.apple.com'];
const { emailLeadNovo, emailAceitePendente } = require('../emails/leadNovo');
const { emailCadastroAprovado } = require('../emails/cadastroAprovado');

const TOKEN_EXPO = /^Expo(?:nent)?PushToken\[[A-Za-z0-9_-]{10,200}\]$/;

function enderecoDePush(endpoint) {
  if (!URL.canParse(endpoint)) return false;
  const { protocol, hostname } = new URL(endpoint);
  return protocol === 'https:' && SERVICOS_DE_PUSH.some((s) => hostname.endsWith(s));
}

function carregarWebPush() {
  try {
    return require('web-push');
  } catch {
    return null;
  }
}

/** Minutos de prazo para aceitar (lead da roleta esperando aceite), ou null se o contato já está liberado. */
function prazoEmMinutos(lead) {
  if (!lead?.aceite_ate || (lead.status && lead.status !== 'novo')) return null;
  const inicio = lead.atribuido_em ? new Date(lead.atribuido_em).getTime() : Date.now();
  return Math.max(1, Math.round((new Date(lead.aceite_ate).getTime() - inicio) / 60000));
}

class NotificacaoService {
  /**
   * @param {{ repo: import('../repositories/notificacaoRepository').NotificacaoRepository,
   *   env?: NodeJS.ProcessEnv, webpush?: object|null, agora?: () => Date }} deps
   */
  constructor({ repo, env = process.env, webpush, agora = () => new Date(), fetchImpl = globalThis.fetch, emailClient, log = console }) {
    this.repo = repo;
    this.log = log;
    this.email = emailClient === undefined ? require('../adapters/emailClient').criarEmailClient({ env }) : emailClient;
    this.emailAtivo = Boolean(this.email?.configurado?.());
    this.siteUrl = String(env.SITE_URL || 'http://localhost:5173').replace(/\/+$/, '');
    this.agora = agora;
    this.fetchImpl = fetchImpl;
    this.chave = env.VAPID_PUBLIC_KEY || null;
    this.webpush = webpush === undefined ? carregarWebPush() : webpush;
    this.webAtivo = Boolean(this.webpush && env.VAPID_PUBLIC_KEY && env.VAPID_PRIVATE_KEY);
    this.expoAtivo = env.EXPO_PUSH !== 'false' && typeof fetchImpl === 'function';
    this.expoToken = env.EXPO_ACCESS_TOKEN || null;
    this.ativo = this.webAtivo || this.expoAtivo || this.emailAtivo;
    this.tentativas = new Map(); // lead|atribuição -> { feitas, proximaEm } dos avisos que não chegaram
    if (this.webAtivo) {
      this.webpush.setVapidDetails(env.VAPID_CONTATO || 'mailto:contato@placebrokers.com.br', env.VAPID_PUBLIC_KEY, env.VAPID_PRIVATE_KEY);
    }
  }

  chavePublica() {
    return this.webAtivo ? this.chave : null;
  }

  async inscrever(usuario, corpo = {}) {
    // App React Native: { expoToken: 'ExponentPushToken[...]' }
    if (corpo.expoToken !== undefined) {
      if (typeof corpo.expoToken !== 'string' || !TOKEN_EXPO.test(corpo.expoToken)) {
        throw new AppError('VALIDATION_ERROR', 'Token do Expo inválido.', 400);
      }
      await this.repo.salvarInscricao(usuario.id, { endpoint: corpo.expoToken, tipo: 'expo' });
      return { ok: true };
    }
    const endpoint = corpo.endpoint;
    const p256dh = corpo.keys?.p256dh;
    const auth = corpo.keys?.auth;
    const textoCurto = (v, max) => typeof v === 'string' && v.length > 0 && v.length <= max;
    if (!textoCurto(endpoint, 1000) || !enderecoDePush(endpoint) || !textoCurto(p256dh, 200) || !textoCurto(auth, 100)) {
      throw new AppError('VALIDATION_ERROR', 'Inscrição de notificação inválida.', 400);
    }
    await this.repo.salvarInscricao(usuario.id, { endpoint, p256dh, auth });
    return { ok: true };
  }

  async cancelar(usuario, endpoint) {
    if (typeof endpoint !== 'string' || !endpoint) throw new AppError('VALIDATION_ERROR', 'Informe a inscrição.', 400);
    await this.repo.removerInscricao(usuario.id, endpoint);
    return { ok: true };
  }

  /** Manda a notificação para todos os aparelhos do usuário. Devolve quantos receberam. */
  async enviarParaUsuario(usuarioId, mensagem) {
    return (await this.entregarParaUsuario(usuarioId, mensagem)).enviados;
  }

  /** Igual a enviarParaUsuario, mas diz também para quantos aparelhos tentou mandar. */
  async entregarParaUsuario(usuarioId, mensagem) {
    if (!this.ativo) return { aparelhos: 0, enviados: 0 };
    const inscricoes = await this.repo.inscricoesDe(usuarioId);
    const doApp = this.expoAtivo ? inscricoes.filter((i) => i.tipo === 'expo') : [];
    const doSite = this.webAtivo ? inscricoes.filter((i) => i.tipo !== 'expo') : [];
    const aparelhos = doApp.length + doSite.length;
    let enviados = doApp.length ? await this.enviarExpo(doApp, mensagem) : 0;
    for (const i of doSite) {
      try {
        await this.webpush.sendNotification(
          { endpoint: i.endpoint, keys: { p256dh: i.p256dh, auth: i.auth } },
          JSON.stringify(mensagem),
          { TTL: 15 * 60, urgency: 'high', timeout: TEMPO_LIMITE_PUSH_MS },
        );
        enviados += 1;
        this.repo.marcarEnvio(i.endpoint).catch(() => {});
      } catch (err) {
        // 404/410: o aparelho cancelou a inscrição; tira da lista.
        if (err?.statusCode === 404 || err?.statusCode === 410) await this.repo.removerPorEndpoint(i.endpoint).catch(() => {});
        else console.error('[push] falha ao enviar', err?.statusCode ?? err?.message);
      }
    }
    return { aparelhos, enviados };
  }

  /** Entrega pelo serviço do Expo (app React Native). Devolve quantos aparelhos aceitaram. */
  async enviarExpo(inscricoes, mensagem) {
    const corpo = inscricoes.map((i) => ({
      to: i.endpoint,
      title: mensagem.titulo,
      body: mensagem.corpo,
      data: { url: mensagem.url, tag: mensagem.tag },
      sound: 'default',
      priority: mensagem.urgente ? 'high' : 'default',
      channelId: 'leads',
      ttl: 15 * 60,
    }));
    try {
      const resposta = await this.fetchImpl(URL_EXPO, {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json',
          Accept: 'application/json',
          ...(this.expoToken ? { Authorization: `Bearer ${this.expoToken}` } : {}),
        },
        body: JSON.stringify(corpo),
        signal: AbortSignal.timeout(TEMPO_LIMITE_PUSH_MS),
      });
      const retorno = await resposta.json().catch(() => ({}));
      if (!resposta.ok) {
        console.error('[push] Expo recusou o envio', resposta.status, retorno?.errors?.[0]?.message ?? '');
        return 0;
      }
      let enviados = 0;
      (retorno.data ?? []).forEach((ticket, n) => {
        if (ticket?.status === 'ok') {
          enviados += 1;
          this.repo.marcarEnvio(inscricoes[n].endpoint).catch(() => {});
        } else if (ticket?.details?.error === 'DeviceNotRegistered') {
          // App desinstalado ou notificação desligada: tira da lista.
          this.repo.removerPorEndpoint(inscricoes[n].endpoint).catch(() => {});
        }
      });
      return enviados;
    } catch (err) {
      console.error('[push] falha ao falar com o Expo', err?.message ?? err);
      return 0;
    }
  }

  /**
   * Procura leads recém-entregues e avisa o corretor de cada um (uma vez por lead).
   * O lead é reservado antes do envio (dois processos não avisam em dobro), mas a reserva só fica
   * se algum canal aceitou: push num aparelho ou e-mail. Se nada chegou, ela é desfeita e o lead
   * volta na próxima verificação, até MAX_TENTATIVAS. Devolve quantos leads foram avisados.
   */
  async avisarLeadsNovos() {
    if (!this.ativo) return 0;
    const agora = this.agora().getTime();
    const desde = new Date(agora - JANELA_MIN * 60 * 1000).toISOString();
    const leads = await this.repo.leadsParaAvisar(desde);
    const { tentativas } = this;
    const vistos = new Set();
    let avisados = 0;
    for (const lead of leads) {
      // A chave inclui a atribuição: um repasse para outro corretor começa a contagem do zero.
      const chave = `${lead.id}|${lead.atribuido_em ?? ''}`;
      vistos.add(chave);
      const anterior = tentativas.get(chave);
      if (anterior && anterior.proximaEm > agora) continue;

      const reserva = await this.repo.reservarAviso(lead.id);
      if (!reserva) continue;
      const email = await this.enviarEmailDoLead(lead);
      // Lead da roleta esperando aceite: o aviso não leva nome nem telefone do cliente.
      const prazo = prazoEmMinutos(lead);
      const push = await this.entregarParaUsuario(lead.corretor_id, prazo ? {
        titulo: `Novo lead: aceite em ${prazo} minutos`,
        corpo: `${lead.empreendimento?.nome ? `${lead.empreendimento.nome} · ` : ''}Toque para aceitar. Os dados do cliente aparecem depois do aceite.`,
        url: '/corretor/leads',
        tag: `lead-${lead.id}`,
        urgente: true,
      } : {
        titulo: `Lead novo: ${lead.nome}`,
        corpo: `${lead.empreendimento?.nome ? `${lead.empreendimento.nome} · ` : ''}Ligue agora: quem retorna primeiro leva o cliente.`,
        url: '/corretor',
        tag: `lead-${lead.id}`,
        urgente: true,
      });

      if (email || push.enviados > 0) {
        tentativas.delete(chave);
        avisados += 1;
        continue;
      }

      const feitas = (anterior?.feitas ?? 0) + 1;
      const motivo = push.aparelhos === 0 && !this.emailDisponivel(lead) ? 'corretor sem aparelho inscrito nem e-mail ligado' : 'nenhum canal aceitou o envio';
      if (feitas >= MAX_TENTATIVAS) {
        tentativas.delete(chave);
        this.log.error(`[aviso] lead ${lead.id} sem aviso após ${feitas} tentativas: ${motivo}`);
        continue;
      }
      // typeof: a reserva antiga (true) não tem o horário; sem ele não dá para desfazer com segurança.
      if (typeof reserva === 'string') await this.repo.liberarAviso(lead.id, reserva);
      tentativas.set(chave, { feitas, proximaEm: agora + INTERVALO_MS * 2 ** (feitas - 1) });
    }
    // Tira da memória quem saiu da janela, foi avisado em outro processo ou mudou de corretor.
    for (const chave of tentativas.keys()) if (!vistos.has(chave)) tentativas.delete(chave);
    return avisados;
  }

  /**
   * Cliente que já tinha corretor voltou pelo site (lead em atendimento; o encerrado ou fora das 72 horas sai dele e vai para a roleta):
   * avisa o corretor dono do lead por push e e-mail. O relógio do atendimento (atribuido_em) não muda.
   * Lead sem corretor ou convertido não gera aviso aqui (o convertido vira lead novo e vai para a roleta).
   * Nunca lança erro: quem chama é o formulário do site, que não pode falhar por causa do aviso.
   */
  async avisarClienteVoltou(leadId) {
    if (!this.ativo || !leadId) return false;
    try {
      const lead = await this.repo.leadParaAviso(leadId);
      if (!lead?.corretor_id || lead.status === 'convertido') return false;
      // Lead esperando aceite: avisar "cliente voltou" mostraria o nome antes do aceite.
      if (lead.aceite_ate && lead.status === 'novo') return false;
      // Corretor desativado não recebe aviso (o lead dele com venda pendente continua com ele).
      if (lead.corretor?.ativo === false) return false;
      const email = await this.enviarEmailDoLead(lead, { voltou: true });
      const push = await this.entregarParaUsuario(lead.corretor_id, {
        titulo: `Cliente voltou pelo site: ${lead.nome}`,
        corpo: `${lead.empreendimento?.nome ? `${lead.empreendimento.nome} · ` : ''}Ele está procurando de novo. Ligue agora.`,
        url: '/corretor',
        tag: `lead-${lead.id}-voltou`,
        urgente: true,
      });
      const chegou = email || push.enviados > 0;
      if (!chegou) this.log.error(`[aviso] lead ${lead.id} voltou pelo site, mas o aviso ao corretor não chegou por nenhum canal`);
      return chegou;
    } catch (err) {
      this.log.error('[aviso] cliente voltou pelo site: falha ao avisar', err?.message ?? err);
      return false;
    }
  }

  /**
   * Corretor desativado: os leads abertos dele voltaram para a roleta (gatilho no banco).
   * Avisa o gerente da equipe por push com a lista (até 5 nomes). Nunca lança erro.
   * @param {string} gerenteId @param {string} corretorNome @param {{ nome: string }[]} leads
   */
  async avisarLeadsDevolvidos(gerenteId, corretorNome, leads) {
    if (!this.ativo || !gerenteId || !leads?.length) return false;
    try {
      const nomes = (ls) => ls.slice(0, 5).map((l) => l.nome).join(', ') + (ls.length > 5 ? ` e mais ${ls.length - 5}` : '');
      // Sem ninguém da equipe com foco, o lead fica com o gerente: o aviso pede para ele distribuir.
      const comEle = leads.filter((l) => l.aguardando_gerente_id);
      const naRoleta = leads.filter((l) => !l.aguardando_gerente_id);
      const roleta = naRoleta.length ? `${naRoleta.length === 1 ? '1 lead voltou' : `${naRoleta.length} leads voltaram`} para a roleta` : '';
      const corpo = comEle.length
        ? `${comEle.length === 1 ? '1 lead ficou' : `${comEle.length} leads ficaram`} com você para distribuir: ${nomes(comEle)}.${roleta ? ` ${roleta} da equipe.` : ''}`
        : `${roleta}: ${nomes(naRoleta)}.`;
      const push = await this.entregarParaUsuario(gerenteId, {
        titulo: `${corretorNome} foi desativado`,
        corpo,
        url: comEle.length ? '/gerente/leads' : '/gerente',
        tag: `desativado-${leads[0].id}`,
      });
      if (!push.enviados) this.log.error(`[aviso] leads devolvidos de ${corretorNome}: o aviso ao gerente não chegou`);
      return push.enviados > 0;
    } catch (err) {
      this.log.error('[aviso] leads devolvidos: falha ao avisar o gerente', err?.message ?? err);
      return false;
    }
  }

  /**
   * Entregas da roleta que venceram sem aceite: avisa o gerente da equipe do corretor (uma vez por entrega).
   * A reserva fica mesmo se o push não chegar (sem nova tentativa); a falha vai para o log. Nunca lança erro.
   */
  async avisarVencidos() {
    if (!this.ativo || !this.repo.entregasVencidasParaAvisar) return 0;
    const desde = new Date(this.agora().getTime() - 24 * 60 * 60 * 1000).toISOString();
    let avisados = 0;
    try {
      const entregas = await this.repo.entregasVencidasParaAvisar(desde);
      for (const e of entregas) {
        if (!(await this.repo.reservarAvisoVencido(e.id))) continue;
        const gerenteId = await this.repo.gerenteDaEquipe(e.corretor?.equipe_id);
        if (!gerenteId) continue;
        const nome = e.corretor?.nome ?? 'Um corretor';
        const emp = e.lead?.empreendimento?.nome;
        const push = await this.entregarParaUsuario(gerenteId, {
          titulo: `${nome} não aceitou um lead a tempo`,
          corpo: `${emp ? `${emp} · ` : ''}O lead passou para o próximo da fila e ${nome} foi para o fim.`,
          url: '/gerente',
          tag: `vencido-${e.id}`,
        });
        if (push.enviados > 0) avisados += 1;
        else this.log.error(`[aviso] lead não aceito por ${nome}: o aviso ao gerente não chegou`);
      }
    } catch (err) {
      this.log.error('[aviso] leads não aceitos: falha ao avisar o gerente', err?.message ?? err);
    }
    return avisados;
  }

  /**
   * Leads sem corretor da diretoria com foco no dia: avisa quem vai distribuir (hoje, o diretor), num aviso só.
   * Sem nova tentativa se o push não chegar: o lead continua na tela de leads dele. Nunca lança erro.
   */
  async avisarLeadsComResponsavel() {
    if (!this.ativo) return 0;
    try {
      const porPessoa = new Map();
      for (const { id, responsavel } of await this.repo.leadsComResponsavelParaAvisar()) {
        if (!(await this.repo.reservarAviso(id))) continue;
        const atual = porPessoa.get(responsavel.id) ?? { cargo: responsavel.cargo, leads: [] };
        atual.leads.push(id);
        porPessoa.set(responsavel.id, atual);
      }
      let avisados = 0;
      for (const [pessoaId, { cargo, leads }] of porPessoa) {
        const push = await this.entregarParaUsuario(pessoaId, {
          titulo: leads.length === 1 ? '1 lead para você distribuir' : `${leads.length} leads para você distribuir`,
          corpo: 'Nenhum corretor da diretoria com foco no empreendimento está na roleta de hoje.',
          url: `/${cargo}/leads`,
          tag: `distribuir-${leads[0]}`,
          urgente: true,
        });
        if (push.enviados > 0) avisados += 1;
        else this.log.error(`[aviso] ${leads.length} lead(s) para distribuir: o aviso ao responsável não chegou`);
      }
      return avisados;
    } catch (err) {
      this.log.error('[aviso] leads para distribuir: falha ao avisar o responsável', err?.message ?? err);
      return 0;
    }
  }

  /**
   * Leads que a roleta não conseguiu entregar: avisa os admins, num aviso só e uma vez por lead.
   * Só com a lista fechada (das 10h05 às 18h, em dia de roleta): antes disso ainda pode chegar corretor.
   * Sem nova tentativa se o push não chegar: o lead continua nas telas do admin. Nunca lança erro.
   */
  async avisarLeadsSemCorretor() {
    if (!this.ativo) return 0;
    try {
      const limite = new Date(this.agora().getTime() - ESPERA_ROLETA_MS);
      const listaFechada = (feriado) => {
        const h = horario(limite, feriado);
        return h.situacao === 'distribuindo' && !h.reservaAberta;
      };
      if (!listaFechada(null) || !listaFechada(await this.repo.feriado(relogioLocal(limite).dia))) return 0;
      const n = await this.repo.reservarLeadsSemCorretor(limite);
      if (!n) return 0;
      let avisados = 0;
      for (const id of await this.repo.adminsAtivos()) {
        const push = await this.entregarParaUsuario(id, {
          titulo: n === 1 ? '1 lead sem corretor' : `${n} leads sem corretor`,
          corpo: 'Ninguém na roleta de hoje pode receber. Escolha o corretor em Leads.',
          url: '/admin/leads',
          tag: 'leads-sem-corretor',
          urgente: true,
        });
        if (push.enviados > 0) avisados += 1;
      }
      if (!avisados) this.log.error(`[aviso] ${n} lead(s) sem corretor: o aviso não chegou a nenhum admin`);
      return avisados;
    } catch (err) {
      this.log.error('[aviso] leads sem corretor: falha ao avisar o admin', err?.message ?? err);
      return 0;
    }
  }

  /** Corretor cadastrou um cliente: o gerente dele precisa aprovar. Nunca lança erro. */
  async avisarClienteParaAprovar(corretor, clienteNome) {
    if (!this.ativo) return;
    try {
      const gerenteId = await this.repo.gerenteDaEquipe(corretor.equipe_id);
      if (!gerenteId) return;
      await this.entregarParaUsuario(gerenteId, {
        titulo: `${corretor.nome} cadastrou um cliente`, corpo: `${clienteNome}. Aprove ou recuse no início do sistema.`, url: '/gerente', tag: 'cliente-para-aprovar',
      });
    } catch (err) {
      this.log.error('[aviso] cliente para aprovar', err?.message ?? err);
    }
  }

  /** Corretor encerrou um lead: o gerente dele confere. Nunca lança erro. */
  async avisarLeadEncerrado(corretor, leadNome, motivo) {
    if (!this.ativo) return;
    try {
      const gerenteId = await this.repo.gerenteDaEquipe(corretor.equipe_id);
      if (!gerenteId) return;
      await this.entregarParaUsuario(gerenteId, {
        titulo: `${corretor.nome} encerrou um lead`, corpo: `${leadNome}: ${motivo}. Se não foi isso, reabra ou passe para outro corretor.`, url: '/gerente/leads', tag: 'lead-encerrado',
      });
    } catch (err) {
      this.log.error('[aviso] lead encerrado', err?.message ?? err);
    }
  }

  /** O gerente aprovou ou recusou o cliente que o corretor cadastrou. Nunca lança erro. */
  async avisarClienteDecidido(corretorId, clienteNome, aprovado) {
    if (!this.ativo || !corretorId) return;
    try {
      await this.entregarParaUsuario(corretorId, {
        titulo: aprovado ? 'Cliente aprovado' : 'Cadastro não aprovado',
        corpo: aprovado ? `${clienteNome} já pode receber visita e venda.` : `${clienteNome} não entrou na sua carteira. Fale com o seu gerente.`,
        url: '/corretor/leads', tag: 'cliente-decidido',
      });
    } catch (err) {
      this.log.error('[aviso] cliente decidido', err?.message ?? err);
    }
  }

  /**
   * Leads parados há 48 horas: avisa o corretor de que vão para o painel em 24 horas, num aviso só por corretor
   * (quem volta de uns dias parado não recebe um push por lead). Nunca lança erro.
   */
  async avisarParados() {
    let avisados = 0;
    try {
      const porCorretor = new Map();
      for (const lead of await this.repo.leadsParadosParaAvisar()) {
        porCorretor.set(lead.corretor_id, [...(porCorretor.get(lead.corretor_id) ?? []), lead]);
      }
      for (const [corretorId, leads] of porCorretor) {
        const [lead] = leads;
        const push = await this.entregarParaUsuario(corretorId, leads.length === 1 ? {
          titulo: 'Seu lead vai para o painel em 24 horas',
          corpo: `${lead.nome}${lead.empreendimento ? ` · ${lead.empreendimento}` : ''}. Está parado há 48 horas: fale com o cliente e combine o próximo passo para ficar com ele.`,
          url: '/corretor/leads',
          tag: `parado-${lead.lead_id}`,
        } : {
          titulo: `${leads.length} leads vão para o painel em 24 horas`,
          corpo: 'Estão parados há 48 horas. Fale com os clientes e combine o próximo passo para ficar com eles.',
          url: '/corretor/leads',
          tag: `parado-${lead.lead_id}`,
        });
        if (push.enviados > 0) avisados += 1;
        else this.log.error(`[aviso] ${leads.length} lead(s) parado(s) há 48 horas (${leads.map((l) => l.lead_id).join(', ')}): o push não chegou (o aviso aparece em Meus leads)`);
      }
    } catch (err) {
      this.log.error('[aviso] leads parados: falha ao avisar', err?.message ?? err);
    }
    return avisados;
  }

  /** Lote novo no painel de leads: avisa os corretores ativos, sem dado de cliente. Nunca lança erro. */
  async avisarPainel() {
    try {
      const n = await this.repo.reservarAvisoPainel(new Date(this.agora().getTime() - 60 * 60 * 1000).toISOString());
      if (!n) return 0;
      const mensagem = {
        titulo: n === 1 ? '1 lead novo no painel' : `${n} leads novos no painel`,
        corpo: 'Quem pegar primeiro fica com o lead.',
        url: '/corretor/painel',
        tag: 'painel-leads',
      };
      let avisados = 0;
      for (const id of await this.repo.corretoresAtivos()) {
        if ((await this.entregarParaUsuario(id, mensagem)).enviados > 0) avisados += 1;
      }
      return avisados;
    } catch (err) {
      this.log.error('[aviso] painel de leads: falha ao avisar os corretores', err?.message ?? err);
      return 0;
    }
  }

  emailDisponivel(lead) {
    return Boolean(this.emailAtivo && lead.corretor?.aviso_lead_email && lead.corretor?.email);
  }

  /** E-mail para o corretor que pediu esse aviso no Perfil. Falha no e-mail nunca trava o push. */
  async enviarEmailDoLead(lead, { voltou = false } = {}) {
    const corretor = lead.corretor;
    if (!this.emailDisponivel(lead)) return false;
    try {
      const prazo = voltou ? null : prazoEmMinutos(lead);
      const mensagem = prazo ? emailAceitePendente({
        corretor: corretor.nome,
        empreendimento: lead.empreendimento?.nome ?? null,
        prazoMin: prazo,
        site: this.siteUrl,
        link: `${this.siteUrl}/corretor/leads`,
      }) : emailLeadNovo({
        corretor: corretor.nome,
        cliente: lead.nome,
        empreendimento: lead.empreendimento?.nome ?? null,
        telefone: lead.telefone,
        email: lead.email,
        mensagem: lead.mensagem,
        origem: lead.origem,
        chegouEm: lead.atribuido_em,
        site: this.siteUrl,
        link: `${this.siteUrl}/corretor/leads`,
        voltou,
      });
      const r = await this.email.enviar({ para: corretor.email, ...mensagem });
      return Boolean(r?.enviado);
    } catch (err) {
      this.log.error('[e-mail] aviso de lead não enviado', err?.message ?? err);
      return false;
    }
  }

  /** Diz ao corretor que ele já pode entrar. Falha no e-mail não desfaz a aprovação. */
  async avisarCadastroAprovado(membro) {
    if (!this.emailAtivo || !membro?.email) return false;
    try {
      const r = await this.email.enviar({ para: membro.email, ...emailCadastroAprovado({ nome: membro.nome, site: this.siteUrl }) });
      return Boolean(r?.enviado);
    } catch (err) {
      this.log.error('[e-mail] aviso de cadastro aprovado não enviado', err?.message ?? err);
      return false;
    }
  }

  /** Liga a verificação periódica (chamado ao subir o servidor). */
  iniciar() {
    if (!this.ativo) {
      console.log('[push] avisos de lead desligados (sem chaves VAPID e com EXPO_PUSH=false).');
      return null;
    }
    if (!this.webAtivo) console.log('[push] avisos pelo site desligados (faltam as chaves VAPID); avisos pelo app (Expo) ligados.');
    const rodar = () => {
      this.avisarLeadsNovos().catch((err) => console.error('[push] verificação falhou', err?.message ?? err));
      this.avisarVencidos();
      this.avisarLeadsComResponsavel();
      this.avisarLeadsSemCorretor();
      this.avisarParados();
      this.avisarPainel();
    };
    rodar();
    const t = setInterval(rodar, INTERVALO_MS);
    t.unref?.();
    return t;
  }
}

let instancia = null;
function notificacoes() {
  if (!instancia) {
    const { NotificacaoRepository } = require('../repositories/notificacaoRepository');
    instancia = new NotificacaoService({ repo: new NotificacaoRepository() });
  }
  return instancia;
}

module.exports = { NotificacaoService, notificacoes };
