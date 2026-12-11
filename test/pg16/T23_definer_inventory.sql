-- =============================================================================
-- T23: v4.1.4 SECURITY DEFINER inventory (local, transactional)
-- File: test/pg/T23_definer_inventory.sql
-- -----------------------------------------------------------------------------
-- Run ONLY against disposable local fpl_test after the v4.1.4 migration.
--
-- Asserts:
--   * every SECURITY DEFINER function in ANY non-system schema is one of the
--     five exact known signatures (apply_gameweek, create_gameweek_preview_token,
--     assert_gameweek_hold_passed, confirm_gameweek_results, save_gameweek_fixtures);
--   * all five known definers exist;
--   * no known definer is owned by a client role (anon/authenticated/service_role).
-- =============================================================================
\set ON_ERROR_STOP on
begin;

do $$
begin
    if current_database() is distinct from 'fpl_test'
       or inet_server_addr() is distinct from inet '127.0.0.1'
       or inet_server_port() is distinct from 5434 then
        raise exception 'T23_REFUSING_UNEXPECTED_DATABASE_TARGET';
    end if;
end $$;

do $$
declare
    v_unexpected text;
    v_count integer := 0;
    v_bad_owner text;
    -- C2 FIX: allowlist by function OID (search_path-independent). to_regprocedure
    -- with a schema-qualified literal resolves the exact overload regardless of the
    -- session search_path; comparing OIDs avoids regprocedure::text qualification
    -- differences. NULLs (missing functions) are filtered out.
    v_known oid[];
begin
    select coalesce(array_agg(x), array[]::oid[]) into v_known
      from (
        select to_regprocedure('public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)') as x
        union all select to_regprocedure('public.create_gameweek_preview_token(jsonb)')
        union all select to_regprocedure('public.assert_gameweek_hold_passed(bigint)')
        union all select to_regprocedure('public.confirm_gameweek_results(bigint,jsonb,jsonb)')
        union all select to_regprocedure('public.save_gameweek_fixtures(bigint,jsonb,bigint)')
      ) s
     where x is not null;

    select count(*),
           string_agg(p.oid::regprocedure::text, ', ' order by p.oid::regprocedure::text)
      into v_count, v_unexpected
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname !~ '^pg_'
       and n.nspname <> 'information_schema'
       and p.prokind = 'f'
       and p.prosecdef
       and p.oid <> all (v_known);

    if v_unexpected is not null then
        raise exception 'T23_FAIL_UNEXPECTED_DEFINER: %', v_unexpected;
    end if;

    select count(*) into v_count
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname !~ '^pg_'
       and n.nspname <> 'information_schema'
       and p.prokind = 'f'
       and p.prosecdef
       and p.oid = any (v_known);

    if v_count <> 5 then
        raise exception 'T23_FAIL_KNOWN_DEFINER_COUNT: expected 5, found %', v_count;
    end if;

    select string_agg(p.oid::regprocedure::text || ' owner=' || r.rolname, ', ')
      into v_bad_owner
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
      join pg_roles r on r.oid = p.proowner
     where n.nspname !~ '^pg_'
       and n.nspname <> 'information_schema'
       and p.prosecdef
       and p.oid = any (v_known)
       and r.rolname in ('anon','authenticated','service_role');

    if v_bad_owner is not null then
        raise exception 'T23_FAIL_DEFINER_CLIENT_OWNER: %', v_bad_owner;
    end if;

    raise notice 'T23 VERIFY: SECURITY DEFINER inventory closed across all non-system schemas (% known, exact signatures).', v_count;
end $$;

rollback;
\echo 'T23 PASS: SECURITY DEFINER inventory is closed; transaction rolled back.'