-- Place Brokers PI4: tabela e sequência novas já nascem fechadas para a chave pública (auditoria de 26/12/2026).
-- O padrão do Supabase dá acesso a anon e authenticated em tudo o que é criado. Hoje nenhuma tabela está aberta,
-- mas bastaria esquecer o REVOKE em uma nova. A API usa a service_role e não muda.
-- Função nova continua precisando do REVOKE EXECUTE ... FROM PUBLIC, anon, authenticated.
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public REVOKE ALL ON TABLES FROM anon, authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public REVOKE ALL ON SEQUENCES FROM anon, authenticated;
