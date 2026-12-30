'use strict';

const { AppError } = require('../errors/AppError');

const TIPOS_DOCUMENTO = { book: 'book_url', tabela: 'tabela_url' };
// Data de envio de cada documento (gravada tanto pelo admin quanto pelo viabilizador).
const DATA_DO_DOCUMENTO = { book: 'book_atualizado_em', tabela: 'tabela_atualizado_em' };
const PERIODOS = [7, 30, 90];
const DIAS_PARA_DESATUALIZAR = 30;
const PESOS = { visualizacoes: 1, leads: 5, visitas: 8 };
const DRIVE_ID = /^[A-Za-z0-9_-]{10,}$/;
const LINK_DRIVE = /^https:\/\/drive\.google\.com\/file\/d\/[A-Za-z0-9_-]+\/view(?:\?.*)?$/;

function numeroOuNulo(valor) {
  if (valor === null || valor === '' || valor === undefined) return null;
  const n = Number(valor);
  return Number.isFinite(n) && n >= 0 ? n : NaN;
}

function maisRecente(datas) {
  const validas = datas.filter(Boolean).map((d) => new Date(d).getTime());
  return validas.length ? new Date(Math.max(...validas)).toISOString() : null;
}

/** Documentos aprovados e dentro da validade: os mesmos que o catálogo conta como book/tabela. */
function aprovadosDe(row, tipo) {
  const hoje = new Date().toISOString().slice(0, 10);
  return (Array.isArray(row.documentos) ? row.documentos : []).filter(
    (d) => d.tipo === tipo && d.status === 'aprovado' && (!d.validade_ate || d.validade_ate >= hoje),
  );
}

/** O PDF enviado (pelo viabilizador ou pelo admin) é mais novo que todos os aprovados do Drive? Sem data de envio, não. */
function pdfMaisNovo(row, tipo, aprovados = aprovadosDe(row, tipo)) {
  const enviado = row[TIPOS_DOCUMENTO[tipo]] && row[DATA_DO_DOCUMENTO[tipo]];
  return Boolean(enviado) && aprovados.every((d) => new Date(d.fonte_atualizada_em ?? 0) < new Date(enviado));
}

/** Existe pelo link antigo (PDF enviado) ou por um documento aprovado do Drive. */
function temDocumento(row, tipo) {
  return Boolean(row[TIPOS_DOCUMENTO[tipo]]) || aprovadosDe(row, tipo).length > 0;
}

/**
 * Data de cada documento que existe: a mais recente entre o PDF enviado (data própria; em registros
 * antigos, a data geral) e os documentos aprovados do Drive. Documento que não existe não tem data.
 */
function datasDosDocumentos(row) {
  const datas = {};
  for (const [tipo, coluna] of Object.entries(TIPOS_DOCUMENTO)) {
    if (!temDocumento(row, tipo)) continue;
    const doPdf = row[coluna] ? [row[DATA_DO_DOCUMENTO[tipo]] ?? row.documentos_atualizados_em ?? null] : [];
    datas[tipo] = maisRecente([...doPdf, ...aprovadosDe(row, tipo).map((d) => d.fonte_atualizada_em)]);
  }
  return datas;
}

function toPublicProduto(row) {
  const datas = datasDosDocumentos(row);
  return {
    id: row.id,
    nome: row.nome,
    slug: row.slug,
    status: row.status,
    cidade: row.cidade,
    uf: row.uf,
    bairro: row.bairro,
    construtora: row.construtora?.nome ?? null,
    capaUrl: row.capa_url ?? null,
    disponivel: Boolean(row.disponivel),
    publicado: Boolean(row.publicado),
    precoMin: row.preco_min ?? null,
    precoMax: row.preco_max ?? null,
    temBook: temDocumento(row, 'book'),
    temTabela: temDocumento(row, 'tabela'),
    temCoordenadas: row.latitude != null && row.longitude != null,
    segmento: row.segmento ?? null,
    parcelaMin: row.parcela_min ?? null,
    bookAtualizadoEm: datas.book ?? null,
    tabelaAtualizadoEm: datas.tabela ?? null,
    documentosAtualizadosEm: maisRecente(Object.values(datas)),
  };
}
function pendenciasDe(row, agora = new Date()) {
  const lista = [];
  if (!temDocumento(row, 'book')) lista.push('sem_book');
  if (!temDocumento(row, 'tabela')) lista.push('sem_tabela');
  if (row.preco_min == null) lista.push('sem_preco');
  if (row.latitude == null || row.longitude == null) lista.push('sem_coordenadas');
  const velho = (data) => !data || agora - new Date(data) > DIAS_PARA_DESATUALIZAR * 86400000;
  if (Object.values(datasDosDocumentos(row)).some(velho)) lista.push('documentos_desatualizados');
  return lista;
}

class ViabilizadorService {
  /** @param {{ viabilizadorRepository: object, uploadService: object }} deps */
  constructor({ viabilizadorRepository, uploadService }) {
    this.viabilizadorRepository = viabilizadorRepository;
    this.uploadService = uploadService;
  }

  async _produtoDele(id, usuario) {
    const produto = await this.viabilizadorRepository.buscarProduto(id);
    if (!produto) throw new AppError('NOT_FOUND', 'Produto não encontrado.', 404);
    if (!usuario.construtora_id || produto.construtora_id !== usuario.construtora_id) {
      throw new AppError('FORBIDDEN', 'Este produto não é da sua construtora.', 403);
    }
    return produto;
  }

  async _carteira(usuario) {
    if (!usuario.construtora_id) return { construtora: null, linhas: [] };
    const [construtora, linhas] = await Promise.all([
      this.viabilizadorRepository.buscarConstrutora(usuario.construtora_id),
      this.viabilizadorRepository.listarProdutosDaConstrutora(usuario.construtora_id),
    ]);
    return { construtora, linhas };
  }

  async listarProdutos(usuario) {
    const { construtora, linhas } = await this._carteira(usuario);
    return {
      construtora: construtora ? { id: construtora.id, nome: construtora.nome } : null,
      produtos: linhas.map((l) => ({ ...toPublicProduto(l), pendencias: pendenciasDe(l) })),
    };
  }

  async atualizarProduto(id, mudancas = {}, usuario) {
    const produto = await this._produtoDele(id, usuario);
    const dados = {};
    const erros = {};

    if (mudancas.disponivel !== undefined) {
      if (typeof mudancas.disponivel !== 'boolean') erros.disponivel = 'Informe verdadeiro ou falso.';
      else dados.disponivel = mudancas.disponivel;
    }
    for (const [campo, coluna] of [['precoMin', 'preco_min'], ['precoMax', 'preco_max'], ['parcelaMin', 'parcela_min']]) {
      if (mudancas[campo] === undefined) continue;
      const n = numeroOuNulo(mudancas[campo]);
      if (Number.isNaN(n)) erros[campo] = 'Informe um valor válido.';
      else dados[coluna] = n;
    }

    const min = 'preco_min' in dados ? dados.preco_min : produto.preco_min;
    const max = 'preco_max' in dados ? dados.preco_max : produto.preco_max;
    if (!erros.precoMax && min != null && max != null && min > max) erros.precoMax = 'O preço máximo não pode ser menor que o mínimo.';

    if (Object.keys(erros).length) throw new AppError('VALIDATION_ERROR', 'Verifique os campos destacados.', 400, erros);
    if (!Object.keys(dados).length) throw new AppError('VALIDATION_ERROR', 'Nada para atualizar.', 400);

    const atualizado = await this.viabilizadorRepository.atualizarProduto(id, dados);
    return { ...toPublicProduto(atualizado), pendencias: pendenciasDe(atualizado) };
  }

  async enviarDocumento(id, tipo, arquivo, usuario) {
    if (!TIPOS_DOCUMENTO[tipo]) throw new AppError('VALIDATION_ERROR', 'Tipo de documento inválido.', 400, { tipo: 'Use book ou tabela.' });
    if (!arquivo) throw new AppError('VALIDATION_ERROR', 'Envie o arquivo PDF.', 400, { arquivo: 'Selecione um PDF.' });
    if (arquivo.mimetype !== 'application/pdf') throw new AppError('VALIDATION_ERROR', 'O arquivo precisa ser um PDF.', 400, { arquivo: 'Só PDF é aceito.' });

    // Confere o conteúdo, não só a extensão: todo PDF começa com "%PDF-".
    if (arquivo.buffer?.subarray(0, 5).toString('latin1') !== '%PDF-') {
      throw new AppError('VALIDATION_ERROR', 'Esse arquivo não é um PDF de verdade. Exporte de novo e envie.', 400, { arquivo: 'Só PDF é aceito.' });
    }

    const produto = await this._produtoDele(id, usuario);
    const url = await this.uploadService.uploadDocumento(produto.slug, tipo, arquivo);
    const agora = new Date().toISOString();
    const atualizado = await this.viabilizadorRepository.atualizarProduto(id, {
      [TIPOS_DOCUMENTO[tipo]]: url,
      [DATA_DO_DOCUMENTO[tipo]]: agora,
      documentos_atualizados_em: agora,
    });
    return { ...toPublicProduto(atualizado), pendencias: pendenciasDe(atualizado) };
  }

  /** Endereço para abrir o book ou a tabela de um produto da construtora dele. Vale o mais novo entre o PDF enviado e o aprovado do Drive. */
  async urlDoDocumento(id, tipo, usuario) {
    if (!TIPOS_DOCUMENTO[tipo]) throw new AppError('VALIDATION_ERROR', 'Tipo de documento inválido.', 400, { tipo: 'Use book ou tabela.' });
    const produto = await this._produtoDele(id, usuario);

    const [aprovado] = aprovadosDe(produto, tipo)
      .filter((d) => DRIVE_ID.test(d.drive_file_id ?? ''))
      .sort((a, b) => new Date(b.fonte_atualizada_em ?? 0) - new Date(a.fonte_atualizada_em ?? 0));
    if (aprovado && !pdfMaisNovo(produto, tipo)) return { url: `https://drive.google.com/file/d/${aprovado.drive_file_id}/view`, expiraEmSegundos: null };

    const guardado = produto[TIPOS_DOCUMENTO[tipo]];
    if (!guardado) throw new AppError('NOT_FOUND', 'Documento não disponível.', 404);
    if (LINK_DRIVE.test(guardado)) return { url: guardado, expiraEmSegundos: null };
    return this.uploadService.assinarDocumento(guardado);
  }

  async oportunidades(usuario, dias = 30) {
    const periodo = Number(dias);
    if (!PERIODOS.includes(periodo)) throw new AppError('VALIDATION_ERROR', 'Período inválido.', 400, { dias: 'Use 7, 30 ou 90.' });

    const desde = new Date(Date.now() - periodo * 86400000).toISOString();
    const { construtora, linhas: produtos } = await this._carteira(usuario);

    const linhas = await Promise.all(
      produtos.map(async (p) => {
        const [visualizacoes, leads, visitas, vendas] = await Promise.all([
          this.viabilizadorRepository.visualizacoes(p.id, desde),
          this.viabilizadorRepository.leads(p.id, desde),
          this.viabilizadorRepository.visitas(p.id, desde),
          this.viabilizadorRepository.vendas(p.id, desde),
        ]);
        const confirmadas = vendas.filter((v) => v.status === 'confirmada');
        return {
          ...toPublicProduto(p),
          pendencias: pendenciasDe(p),
          visualizacoes,
          leads,
          visitas,
          vendas: {
            confirmadas: confirmadas.length,
            pendentes: vendas.filter((v) => v.status === 'pendente').length,
            vgv: confirmadas.reduce((t, v) => t + Number(v.valor), 0),
          },
          pontuacao: visualizacoes * PESOS.visualizacoes + leads * PESOS.leads + visitas * PESOS.visitas,
        };
      }),
    );
    linhas.sort((a, b) => b.pontuacao - a.pontuacao);

    const soma = (campo) => linhas.reduce((t, l) => t + l[campo], 0);
    return {
      periodoDias: periodo,
      construtora: construtora ? { id: construtora.id, nome: construtora.nome } : null,
      resumo: {
        produtos: linhas.length,
        visualizacoes: soma('visualizacoes'),
        leads: soma('leads'),
        visitas: soma('visitas'),
        vgv: linhas.reduce((t, l) => t + l.vendas.vgv, 0),
      },
      produtos: linhas,
    };
  }
}

module.exports = { ViabilizadorService, toPublicProduto, pendenciasDe, pdfMaisNovo };