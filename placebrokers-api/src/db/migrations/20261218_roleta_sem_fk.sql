-- 18/12/2026: remove a ligação (FK) de leads.roleta_corretor_id com profiles.
-- Com duas ligações de leads para profiles (corretor_id e roleta_corretor_id), a consulta
-- corretor:profiles(...) da API ficou ambígua e a listagem de leads parou.
-- A coluna continua; a roleta usa a coluna, não a ligação. A API passou a indicar
-- profiles!leads_corretor_id_fkey (commit 8abef8c), então funciona com ou sem esta ligação.

ALTER TABLE public.leads DROP CONSTRAINT IF EXISTS leads_roleta_corretor_id_fkey;
NOTIFY pgrst, 'reload schema';
