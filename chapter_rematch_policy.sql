-- THE LAST OF FPL — Chapter-scoped rematch policy
-- Run this migration manually in Supabase SQL Editor.
-- Existing match and player data is not modified.
--
-- New rule: rematches are blocked only when the previous match belongs
-- to the same chapter as the target gameweek. Matches from earlier
-- chapters are allowed.
--
-- SAFETY (AUTONOMOUS MODE V2):
--   The chapter-scoped rematch rule is now enforced inside the atomic
--   apply_gameweek workflow (see player_gameweek_history.migration.v4).
--   This file MUST NOT recreate the legacy save_gameweek_fixtures RPC,
--   because doing so would restore an unsafe fixture-writing path that
--   bypasses the 24-hour hold and the atomic apply_gameweek transaction.
--   The legacy RPC body is intentionally NOT redefined here. Only the
--   EXECUTE revocation is (re)asserted so no role can call it directly.
--   The rematch validation lives in apply_gameweek / save_gameweek_fixtures
--   as defined by the v4 migration, which is the single source of truth.

do $$
declare v_sig text;
begin
    for v_sig in
        select p.oid::regprocedure::text
          from pg_proc p join pg_namespace n on n.oid=p.pronamespace
         where n.nspname='public' and p.proname='save_gameweek_fixtures' and p.prokind='f'
    loop
        execute format('revoke all on function %s from public, anon, authenticated, service_role',v_sig);
        if exists (
            select 1 from pg_proc p
            cross join lateral aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
            where p.oid=v_sig::regprocedure and a.grantee=0 and a.privilege_type='EXECUTE'
        ) then raise exception 'PUBLIC_CAN_EXECUTE_SAVE_GAMEWEEK_FIXTURES: %',v_sig; end if;
        if has_function_privilege('anon',v_sig,'EXECUTE')
           or has_function_privilege('authenticated',v_sig,'EXECUTE')
           or has_function_privilege('service_role',v_sig,'EXECUTE') then
            raise exception 'ROLE_CAN_EXECUTE_SAVE_GAMEWEEK_FIXTURES: %',v_sig;
        end if;
    end loop;
end
$$;
