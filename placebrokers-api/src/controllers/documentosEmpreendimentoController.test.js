'use strict';

jest.mock('../config/supabase', () => ({ supabaseAdmin: {} }));
jest.mock('../repositories/empreendimentoRepository', () => ({ EmpreendimentoRepository: class {} }));
jest.mock('../services/empreendimentoService', () => ({ EmpreendimentoService: class {} }));
jest.mock('../services/uploadService', () => ({ UploadService: class {} }));

const { legados } = require('./documentosEmpreendimentoController');
const { requireRole } = require('../middlewares/requireRole');

function response() {
  return { code: 200, body: null,
    status(n) {this.code = n;return this;},
    json(data) {this.body = data;return this;},
  };
}

describe('Documentos comerciais por empreendimento', () => {
  test('preserva os dois links legados na ausência de novos documentos', () => {
    expect(legados({book_url:'abc',tabela_url:'def'},new Set()).map(d=>d.tipo)).toEqual(['book','tabela']);
  });
  test('não duplica tabela legada quando há tabela por fase aprovada', () => {
    expect(legados({book_url:'abc',tabela_url:'def'},new Set(['tabela'])).map(d=>d.tipo)).toEqual(['book']);
  });
  test('tabela enviada depois da aprovada do Drive aparece primeiro, com a data', () => {
    const doDrive = [{ tipo: 'tabela', atualizadoEm: '2026-12-01T10:00:00Z' }];
    const emp = { tabela_url: 'def', tabela_atualizado_em: '2026-12-26T15:00:00Z' };
    expect(legados(emp, new Set(['tabela']), doDrive).map((d) => d.titulo)).toEqual(['Tabela de 26/12 (mais nova)']);
    expect(legados({ ...emp, tabela_atualizado_em: '2026-11-01T10:00:00Z' }, new Set(['tabela']), doDrive)).toEqual([]);
  });
  test('ignora links ausentes', () => {
    expect(legados({book_url:null,tabela_url:null},new Set())).toEqual([]);
  });
  test('bloqueia documento comercial a usuário não permitido', () => {
    const req={user:{cargo:'investidor'}};
    const res=response(); const next=jest.fn();
    requireRole('admin','corretor','gerente')(req,res,next);
    expect(res.code).toBe(403);
    expect(next).not.toHaveBeenCalled();
  });
  test('permite corretor e administrador', () => {
    for(const cargo of ['corretor','admin']){
      const next=jest.fn();
      requireRole('admin','corretor','gerente')({user:{cargo}},response(),next);
      expect(next).toHaveBeenCalledTimes(1);
    }
  });
});
