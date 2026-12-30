'use strict';

const mockEnviados = [];
let mockFalharMiniatura = false;
jest.mock('../config/supabase', () => ({
  supabaseAdmin: { storage: { from: () => ({
    upload: async (caminho, buffer) => {
      if (mockFalharMiniatura && caminho.endsWith('-256.webp')) return { error: new Error('storage fora do ar') };
      mockEnviados.push({ caminho, buffer });
      return { error: null };
    },
    getPublicUrl: (caminho) => ({ data: { publicUrl: `https://storage.exemplo/${caminho}` } }),
  }) } },
}));

const sharp = require('sharp');
const { UploadService } = require('./uploadService');

let foto;
beforeAll(async () => {
  foto = { buffer: await sharp({ create: { width: 1200, height: 800, channels: 3, background: '#c9a54c' } }).png().toBuffer() };
});
beforeEach(() => { mockEnviados.length = 0; mockFalharMiniatura = false; });

test('foto nova da galeria ganha uma miniatura de 256 px ao lado, com o mesmo nome', async () => {
  const { caminho } = await new UploadService().uploadImagemNova('imovel1', 'galeria', foto);
  const mini = mockEnviados.find((e) => e.caminho === caminho.replace('.webp', '-256.webp'));
  expect((await sharp(mini.buffer).metadata()).width).toBe(256);
});

test('galeria enviada na criação do imóvel também ganha miniatura', async () => {
  const urls = await new UploadService().uploadGaleria('vila', [foto]);
  expect(urls).toEqual(['https://storage.exemplo/vila/galeria/01.webp']);
  expect(mockEnviados.map((e) => e.caminho)).toEqual(['vila/galeria/01.webp', 'vila/galeria/01-256.webp']);
});

test('se a miniatura falhar, a foto vale do mesmo jeito', async () => {
  mockFalharMiniatura = true;
  await expect(new UploadService().uploadImagemNova('imovel1', 'galeria', foto)).resolves.toHaveProperty('url');
});

test('foto tirada em pé no celular continua em pé na foto, na miniatura e na capa', async () => {
  // O celular grava a foto deitada e avisa no EXIF que ela deve ser girada.
  const buffer = await sharp({ create: { width: 1200, height: 800, channels: 3, background: '#c9a54c' } }).withMetadata({ orientation: 6 }).jpeg().toBuffer();
  await new UploadService().uploadImagemNova('imovel1', 'galeria', { buffer });
  await new UploadService().uploadImagem('vila', 'capa', { buffer });
  await new UploadService().subirMiniatura('imovel1', { buffer });
  expect(mockEnviados).toHaveLength(4);
  for (const { buffer: salvo } of mockEnviados) {
    const { width, height } = await sharp(salvo).metadata();
    expect(height).toBeGreaterThan(width);
  }
});
