BEGIN;

-- The authorization check locks the actor row. PostgREST otherwise wraps
-- this RPC in a read-only transaction even when the server calls it via POST.
ALTER FUNCTION public.restaurant_graph_query(uuid,text,text) VOLATILE;
NOTIFY pgrst, 'reload schema';

COMMIT;
