'use strict';

/** Lê todas as páginas (o Supabase devolve no máximo 1000 linhas por consulta). A consulta precisa de uma ordem sem empate. */
async function todasAsLinhas(consulta, pagina = 1000) {
  let linhas = [];
  for (let de = 0; ; de += pagina) {
    const { data, error } = await consulta().range(de, de + pagina - 1);
    if (error) throw error;
    linhas = linhas.concat(data ?? []);
    if (!data || data.length < pagina) return linhas;
  }
}

module.exports = { todasAsLinhas };
