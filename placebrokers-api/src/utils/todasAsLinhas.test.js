'use strict';

const { todasAsLinhas } = require('./todasAsLinhas');

// Imita o Supabase: devolve no máximo 1000 linhas por consulta.
const banco = (total) => {
  const linhas = Array.from({ length: total }, (_, i) => i);
  return jest.fn(() => ({ range: async (de, ate) => ({ data: linhas.slice(de, Math.min(ate + 1, de + 1000)), error: null }) }));
};

test.each([[0, 1], [999, 1], [1000, 2], [2300, 3]])('%i linhas: traz todas, na ordem, em %i consulta(s)', async (total, consultas) => {
  const consulta = banco(total);
  const linhas = await todasAsLinhas(consulta);
  expect(linhas).toEqual(Array.from({ length: total }, (_, i) => i));
  expect(consulta).toHaveBeenCalledTimes(consultas);
});

test('erro do banco sobe para quem chamou', async () => {
  await expect(todasAsLinhas(() => ({ range: async () => ({ data: null, error: new Error('falha') }) }))).rejects.toThrow('falha');
});
