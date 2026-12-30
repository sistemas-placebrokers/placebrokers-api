'use strict';

const sharp = require('sharp');
const { randomUUID } = require('node:crypto');
const { AppError } = require('../errors/AppError');
const { supabaseAdmin } = require('../config/supabase');

const BUCKET_IMAGENS = 'empreendimentos';
const BUCKET_DOCUMENTOS = 'documentos';
const LARGURA_MAXIMA = 1600;
const QUALIDADE_WEBP = 78;
// Miniatura da capa para os cards (home, catálogo): bem mais leve que a foto de 1600 px.
const LARGURA_MINIATURA = 640;
const QUALIDADE_MINIATURA = 72;
// Miniatura das fotos da galeria: fica ao lado da foto, com o mesmo nome e o final -256.
const LARGURA_MINIATURA_GALERIA = 256;
const caminhoDaMiniatura = (caminho) => caminho.replace(/\.webp$/, '-256.webp');

async function gerarMiniatura(buffer, largura = LARGURA_MINIATURA) {
  return sharp(buffer, { limitInputPixels: 40_000_000 })
    .rotate() // foto de celular: respeita se foi tirada em pé
    .resize({ width: largura, withoutEnlargement: true })
    .webp({ quality: QUALIDADE_MINIATURA })
    .toBuffer();
}

function gerarSlug(nome) {
  return nome
    .normalize('NFD')
    .replace(/[\u0300-\u036f]/g, '')
    .toLowerCase()
    .replace(/[^a-z0-9]+/g, '-')
    .replace(/(^-|-$)/g, '');
}

async function comprimir(buffer) {
  return sharp(buffer)
    .rotate()
    .resize({ width: LARGURA_MAXIMA, withoutEnlargement: true })
    .webp({ quality: QUALIDADE_WEBP })
    .toBuffer();
}

async function subir(bucket, path, buffer, contentType) {
  const { error } = await supabaseAdmin.storage.from(bucket).upload(path, buffer, { upsert: true, contentType, cacheControl: '3600' });
  if (error) throw error;
  const { data } = supabaseAdmin.storage.from(bucket).getPublicUrl(path);
  return data.publicUrl;
}

/** Se a miniatura falhar, a foto vale do mesmo jeito (o site usa a grande). */
async function subirMiniaturaDaGaleria(caminho, original) {
  try {
    const mini = await gerarMiniatura(original, LARGURA_MINIATURA_GALERIA);
    await subir(BUCKET_IMAGENS, caminhoDaMiniatura(caminho), mini, 'image/webp');
  } catch (err) {
    console.error('[upload] miniatura da galeria falhou', err?.message ?? err);
  }
}

class UploadService {
  gerarSlug(nome) {
    return gerarSlug(nome);
  }

  /** @param {string} slug @param {string} nomeArquivo @param {{buffer: Buffer}} arquivo */
  async uploadImagem(slug, nomeArquivo, arquivo) {
    const buffer = await comprimir(arquivo.buffer);
    return subir(BUCKET_IMAGENS, `${slug}/${nomeArquivo}.webp`, buffer, 'image/webp');
  }

  /** @param {string} slug @param {{buffer: Buffer}[]} arquivos */
  async uploadGaleria(slug, arquivos) {
    const urls = [];
    for (let i = 0; i < arquivos.length; i++) {
      const buffer = await comprimir(arquivos[i].buffer);
      const caminho = `${slug}/galeria/${String(i + 1).padStart(2, '0')}.webp`;
      urls.push(await subir(BUCKET_IMAGENS, caminho, buffer, 'image/webp'));
      await subirMiniaturaDaGaleria(caminho, buffer);
    }
    return urls;
  }

  async uploadImagemNova(empreendimentoId, grupo, arquivo) {
    // Não reutilizar os caminhos da criação antiga: cada upload deve ser imutável.
    const info = await sharp(arquivo.buffer, { limitInputPixels: 40_000_000 })
      .metadata().catch(() => null);
    if (!info || !['jpeg', 'png', 'webp'].includes(info.format)) {
      throw new AppError('VALIDATION_ERROR', 'Arquivo inválido. Use JPG, PNG ou WebP.');
    }
    const buffer = await sharp(arquivo.buffer, { limitInputPixels: 40_000_000 })
      .rotate()
      .resize({ width: LARGURA_MAXIMA, withoutEnlargement: true })
      .webp({ quality: QUALIDADE_WEBP }).toBuffer();
    const caminho = empreendimentoId + '/' + grupo + '/' + randomUUID() + '.webp';
    const { error } = await supabaseAdmin.storage.from(BUCKET_IMAGENS)
      .upload(caminho, buffer, { upsert: false, contentType: 'image/webp', cacheControl: '3600' });
    if (error) throw error;
    if (grupo === 'galeria') await subirMiniaturaDaGaleria(caminho, buffer);
    const { data } = supabaseAdmin.storage.from(BUCKET_IMAGENS).getPublicUrl(caminho);
    return { url: data.publicUrl, caminho };
  }

  /** Sobe a miniatura (640 px) da capa e devolve a URL pública. */
  async subirMiniatura(empreendimentoId, arquivo) {
    const buffer = await gerarMiniatura(arquivo.buffer);
    const caminho = empreendimentoId + '/miniaturas/' + randomUUID() + '.webp';
    return subir(BUCKET_IMAGENS, caminho, buffer, 'image/webp');
  }

  async limparImagensNovas(caminhos) {
    if (!caminhos.length) return;
    const { error } = await supabaseAdmin.storage.from(BUCKET_IMAGENS).remove(caminhos);
    if (error) throw error;
  }

  async uploadDocumento(slug, nomeArquivo, arquivo) {
    return subir(BUCKET_DOCUMENTOS, `${slug}/${nomeArquivo}.pdf`, arquivo.buffer, 'application/pdf');
  }

  /**
   */
  async assinarDocumento(urlOuCaminho, segundos = 600) {
    const marca = `/${BUCKET_DOCUMENTOS}/`;
    const i = urlOuCaminho.indexOf(marca);
    const caminho = (i >= 0 ? urlOuCaminho.slice(i + marca.length) : urlOuCaminho).split('?')[0];
    const { data, error } = await supabaseAdmin.storage.from(BUCKET_DOCUMENTOS).createSignedUrl(decodeURIComponent(caminho), segundos);
    if (error) throw error;
    return { url: data.signedUrl, expiraEmSegundos: segundos };
  }
}

module.exports = { UploadService, gerarMiniatura, caminhoDaMiniatura, LARGURA_MINIATURA, LARGURA_MINIATURA_GALERIA, BUCKET_IMAGENS };