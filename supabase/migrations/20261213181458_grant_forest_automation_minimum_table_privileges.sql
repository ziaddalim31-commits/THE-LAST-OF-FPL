-- Chapter III automation uses SECURITY INVOKER RPCs and a guarded gameweek PATCH.
-- Grant only the DML permissions required by the automation service role.
-- SELECT is already granted by the existing Forest baseline migrations.

GRANT UPDATE ON TABLE public.gameweeks TO service_role;
GRANT INSERT, UPDATE ON TABLE public.matches TO service_role;

DO $verification$
BEGIN
  IF NOT has_table_privilege('service_role', 'public.gameweeks', 'UPDATE') THEN
    RAISE EXCEPTION 'FOREST_AUTOMATION_GAMEWEEKS_UPDATE_GRANT_MISSING';
  END IF;
  IF NOT has_table_privilege('service_role', 'public.matches', 'INSERT')
     OR NOT has_table_privilege('service_role', 'public.matches', 'UPDATE') THEN
    RAISE EXCEPTION 'FOREST_AUTOMATION_MATCHES_WRITE_GRANTS_MISSING';
  END IF;
END;
$verification$;
