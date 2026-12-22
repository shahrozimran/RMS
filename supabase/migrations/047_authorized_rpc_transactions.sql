BEGIN;

-- These PostgREST RPCs call assert_actor, which locks the active user row.
-- Keep that guard and allow PostgREST to run their POST requests in a
-- read-write transaction. The functions themselves do not write data.
ALTER FUNCTION public.inventory_workspace(uuid) VOLATILE;
ALTER FUNCTION public.inventory_question_facts(uuid,text) VOLATILE;
ALTER FUNCTION public.review_document_search(uuid,text,text) VOLATILE;
ALTER FUNCTION public.question_history_safe(uuid) VOLATILE;
ALTER FUNCTION public.agent_handoff_history(uuid,uuid) VOLATILE;
ALTER FUNCTION public.agent_action_workspace(uuid) VOLATILE;
ALTER FUNCTION public.operations_outcomes_report(uuid,integer) VOLATILE;
ALTER FUNCTION public.restaurant_graph_question_facts(uuid,text) VOLATILE;
ALTER FUNCTION public.recipe_options_workspace(uuid,uuid) VOLATILE;
ALTER FUNCTION public.inventory_costs(uuid) VOLATILE;
ALTER FUNCTION public.inventory_serving_cost(uuid,uuid,text,integer[]) VOLATILE;

NOTIFY pgrst,'reload schema';

COMMIT;
