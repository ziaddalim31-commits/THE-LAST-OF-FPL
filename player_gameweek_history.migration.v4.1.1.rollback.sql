-- =============================================================================
-- THE LAST OF FPL — v4.1.1 ROLLBACK (PRODUCTION CANDIDATE)
-- File: player_gameweek_history.migration.v4.1.1.rollback.sql
-- -----------------------------------------------------------------------------
-- STATUS: PREPARATORY. Do NOT execute without explicit operator approval.
--
-- WHAT THIS ROLLBACK CAN DO:
--   * Drop the v4.1.1 SECURITY DEFINER helpers and apply_gameweek overloads.
--   * Drop gameweeks.finalized_at and gameweeks.applied_preview_token.
--   * Optionally restore service_role EXECUTE on the legacy RPCs.
--
-- WHAT IT CANNOT DO:
--   * Restore the pre-v4.1.1 legacy function BODIES. The candidate replaces
--     confirm_gameweek_results / save_gameweek_fixtures definitions. This
--     rollback only changes their EXECUTE grants; it does not recover the old
--     source text. Restore the old bodies from the verified database dump if
--     that exact text is required.
--   * Undo applied gameweek results, history rows, hearts, or fixtures. This is
--     a schema/ACL rollback only.
--   * Restore table/column/sequence ACLs. v4.1.1 does not change them; use the
--     v4.1.2 ACL snapshot rollback for that.
--
-- ENVIRONMENT GATE (fail closed):
--   app.acl_expected_env must be 'production'.
--   app.acl_expected_db must equal current_database().
-- OPTIONAL FLAGS (default false):
--   app.allow_v411_rollback_data_loss = true  -> allow dropping populated columns
--   app.restore_v411_legacy_execute = true    -> re-grant service_role legacy EXECUTE
-- =============================================================================

\set ON_ERROR_STOP on
begin;

do $$
declare
    v_env text := current_setting('app.acl_expected_env', true);
    v_db  text := current_setting('app.acl_expected_db', true);
begin
    if v_env is null or v_env = '' then
        raise exception 'ROLLBACK_REFUSE: app.acl_expected_env is not set (fail closed).';
    end if;
    if v_env <> 'production' then
        raise exception 'ROLLBACK_REFUSE: environment "%" is not supported.', v_env;
    end if;
    if v_db is null or v_db = '' or v_db is distinct from current_database() then
        raise exception 'ROLLBACK_REFUSE: production db mismatch (expected "%", found "%").',
            v_db, current_database();
    end if;
end
$$;

-- Drop every overload of the v4.1.1 helpers.
do $$
declare
    v_sig text;
begin
    for v_sig in
        select p.oid::regprocedure::text
          from pg_proc p
          join pg_namespace n on n.oid = p.pronamespace
         where n.nspname = 'public'
           and p.proname in ('apply_gameweek','create_gameweek_preview_token','assert_gameweek_hold_passed')
           and p.prokind = 'f'
    loop
        execute format('drop function if exists %s', v_sig);
    end loop;
end
$$;

-- Drop added columns only when they are empty, unless explicit data-loss flag.
do $$
declare
    v_data bigint;
    v_allow text := coalesce(current_setting('app.allow_v411_rollback_data_loss', true), 'false');
begin
    select count(*)
      into v_data
      from public.gameweeks
     where finalized_at is not null
        or applied_preview_token is not null;

    if v_data > 0 and v_allow <> 'true' then
        raise exception 'ROLLBACK_REFUSE: % gameweek row(s) contain v4.1.1 data; set app.allow_v411_rollback_data_loss=true to drop columns',
            v_data;
    end if;

    alter table public.gameweeks drop column if exists applied_preview_token;
    alter table public.gameweeks drop column if exists finalized_at;
end
$$;

-- Legacy EXECUTE is restored only on explicit request. Default is fail-safe:
-- the legacy bypass stays closed after rollback.
do $$
declare
    v_restore text := coalesce(current_setting('app.restore_v411_legacy_execute', true), 'false');
    v_sig text;
begin
    if v_restore = 'true' then
        for v_sig in
            select p.oid::regprocedure::text
              from pg_proc p
              join pg_namespace n on n.oid = p.pronamespace
             where n.nspname = 'public'
               and p.proname in ('save_gameweek_fixtures','confirm_gameweek_results')
               and p.prokind = 'f'
        loop
            execute format('grant execute on function %s to service_role', v_sig);
        end loop;
    end if;
end
$$;

-- Verify the v4.1.1 objects are gone.
do $$
declare
    v_cnt integer;
begin
    select count(*) into v_cnt
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and p.proname in ('apply_gameweek','create_gameweek_preview_token','assert_gameweek_hold_passed');
    if v_cnt <> 0 then
        raise exception 'ROLLBACK_VERIFY_FAILED: % v4.1.1 function(s) remain', v_cnt;
    end if;

    if exists (
        select 1 from information_schema.columns
        where table_schema = 'public' and table_name = 'gameweeks'
          and column_name in ('finalized_at','applied_preview_token')
    ) then
        raise exception 'ROLLBACK_VERIFY_FAILED: v4.1.1 column(s) remain';
    end if;
end
$$;

commit;

\echo 'ROLLBACK v4.1.1 DONE: helpers/apply removed; added columns dropped; legacy EXECUTE unchanged unless explicitly restored.'