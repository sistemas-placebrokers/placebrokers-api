# Place Brokers: API

Express 4 + Supabase, código em `placebrokers-api/`. Stack, variáveis e rotas estão no `README.md`.

## Antes de mexer

- Confira `git log -5` e o código atual: há mais de uma pessoa mexendo.
- Regra da roleta ou do lead: vale o código e a migração mais nova que trata dela. Mudou a regra? Atualize também a parte "Fluxos principais" do README.
- Se o pedido tiver mais de uma interpretação, pergunte antes de implementar.

## Código

- O mínimo que resolve, no estilo do arquivo. Não refatore o que não faz parte do pedido.
- Ordem das camadas: `routes` → `controllers` → `services` (regras) → `repositories` (Supabase).
- Rota nova ou alterada: atualize `src/docs/rotas.js` e rode `node scripts/gerar-colecao-postman.cjs`.
- Lista que pode passar de 1.000 linhas: use `src/utils/todasAsLinhas.js`, com `.order('id')` no fim. O Supabase corta em 1.000 sem avisar.
- Limite de pedidos (`src/middlewares/seguranca.js`): sem login conta por conexão; logado conta por usuário.
- Correção de bug vem com um teste que reproduz o bug. Os testes ficam ao lado do arquivo.
- `npm test` precisa passar antes do commit.

## Banco

- Mudança só por migração nova em `src/db/migrations/`. Não edite uma que já rodou. `schema.sql` é só referência.
- Só a API acessa o banco. Tabela nova: RLS ligado e `REVOKE ALL ... FROM anon, authenticated`.

## Nunca no repositório

Chaves, `.env`, dados reais de clientes ou corretores, valores e condições comerciais.

## Git

- Quem commita é a pessoa: entregue os comandos prontos, com mensagem curta em português.
- Push na `main` pode publicar no Render.

## Este arquivo

Mudou uma regra daqui? Troque a linha velha no mesmo commit. Não acumule histórico.
