-- Zera a operação de teste antes da Place entrar no ar.
-- APAGA: leads, clientes, vendas, agendamentos, roleta do dia, histórico de acessos do site,
--        avisos/tentativas de login, bases de campanha e focos dos corretores.
-- MANTÉM: empreendimentos (fotos, plantas, preços, books e tabelas), construtoras,
--         diretorias, equipes, contas de acesso, a regra da roleta (prazo de aceite) e os aparelhos
--         com avisos ligados (sem a inscrição, o site ainda mostraria os avisos como ativos).
--
-- Como usar (no SQL Editor do Supabase):
--   1. Rode como está. Ele termina em ROLLBACK: mostra o "antes" e o "depois" e não apaga nada.
--   2. Conferiu os números? Troque o ROLLBACK do fim por COMMIT e rode de novo.
--   3. Contas de teste não saem por aqui (cada uma tem login no Auth): veja o fim do arquivo.

begin;

select 'antes' as momento, json_build_object(
  'leads', (select count(*) from leads), 'clientes', (select count(*) from clientes),
  'vendas', (select count(*) from vendas), 'agendamentos', (select count(*) from agendamentos),
  'lead_distribuicoes', (select count(*) from lead_distribuicoes), 'bases', (select count(*) from bases), 'eventos_acesso', (select count(*) from eventos_acesso),
  'empreendimentos', (select count(*) from empreendimentos), 'construtoras', (select count(*) from construtoras),
  'contas', (select count(*) from profiles)
) as contagem;

-- Ordem: quem aponta para lead/cliente sai antes. lead_atividades, roleta_entregas
-- e painel_publicacoes saem junto com o lead (cascade).
delete from vendas;
delete from agendamentos;
delete from clientes;
-- O histórico de distribuição tem uma trava que impede apagar. Ela sai só para esta limpeza e volta logo em seguida;
-- se algo falhar no meio, o banco desfaz tudo e a trava continua ligada.
alter table lead_distribuicoes disable trigger trg_lead_distribuicoes_imutavel;
delete from lead_distribuicoes;
alter table lead_distribuicoes enable trigger trg_lead_distribuicoes_imutavel;
delete from leads;
delete from bases;

delete from roleta_chegadas;
delete from roleta_dias;

-- Indicadores do site começam do zero (os acessos de hoje são de teste).
delete from eventos_acesso;

-- Segurança e avisos de teste.
delete from avisos_seguranca;
delete from tentativas_login_falhas;

-- Focos eram dos corretores de teste; o gerente define de novo com a equipe real.
delete from corretor_focos;

select 'depois' as momento, json_build_object(
  'leads', (select count(*) from leads), 'clientes', (select count(*) from clientes),
  'vendas', (select count(*) from vendas), 'agendamentos', (select count(*) from agendamentos),
  'lead_distribuicoes', (select count(*) from lead_distribuicoes), 'bases', (select count(*) from bases), 'eventos_acesso', (select count(*) from eventos_acesso),
  'empreendimentos', (select count(*) from empreendimentos), 'construtoras', (select count(*) from construtoras),
  'contas', (select count(*) from profiles)
) as contagem;

rollback;  -- troque por COMMIT para apagar de verdade

-- Depois do COMMIT, pelo painel (não por SQL):
--   * Equipe › Aprovações: recusar os cadastros de teste ("Corretor Video AOS", "Corretor Auditoria AOS").
--   * Equipe › Acessos internos: desativar as contas de teste de cada cargo e criar as da Place.
--   * Equipe › Equipes da Place: apagar ou renomear a "Equipe Demonstração"; conferir a diretoria Neves.
--   * Gerentes: refazer os focos da equipe em "Focos da equipe".
