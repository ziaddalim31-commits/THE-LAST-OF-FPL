-- =============================================================================
-- T22: v4.1.4 required RPC ACL (local, transactional)
-- File: test/pg/T22_required_rpc_acl.sql
-- -----------------------------------------------------------------------------
-- Run ONLY against disposable local fpl_test after:
--   00_setup.sql -> 01_apply_v4_1_1.sql -> acl_v4.1.4_snapshot.sql
--   -> player_gameweek_history.migration.v4.1.4-acl.draft.sql
--
-- Asserts:
--   * service_role can EXECUTE the exact apply_gameweek signature and every
--     create_gameweek_preview_token overload.
--   * anon/authenticated cannot EXECUTE the required RPCs directly or via a
--     role-membership path.
--   * PUBLIC has no EXECUTE on the required RPCs.
--   * Legacy RPCs remain denied to PUBLIC and all client roles.
-- =============================================================================
\set ON_ERROR_STOP on
begin;

do $$
begin
    if current_database() is distinct from 'fpl_test'
       or inet_server_addr() is distinct from inet '127.0.0.1'
       or inet_server_port() is distinct from 5434 then
        raise exception 'T22_REFUSING_UNEXPECTED_DATABASE_TARGET';
    end if;
end $$;

do $$
declare
    v_apply text := 'public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)';
    v_preview text := 'public.create_gameweek_preview_token(jsonb)';
    v_role text;
    v_sig text;
    v_target_oid oid;
begin
    if to_regprocedure(v_apply) is null or to_regprocedure(v_preview) is null then
        raise exception 'T22_FAIL_REQUIRED_FUNCTION_MISSING';
    end if;

    if not has_function_privilege('service_role', v_apply, 'EXECUTE') then
        raise exception 'T22_FAIL_SERVICE_APPLY_EXECUTE';
    end if;
    if not has_function_privilege('service_role', v_preview, 'EXECUTE') then
        raise exception 'T22_FAIL_SERVICE_PREVIEW_EXECUTE';
    end if;

    foreach v_role in array array['anon','authenticated'] loop
        if has_function_privilege(v_role, v_apply, 'EXECUTE') then
            raise exception 'T22_FAIL_CLIENT_APPLY_EXECUTE: %', v_role;
        end if;
        if has_function_privilege(v_role, v_preview, 'EXECUTE') then
            raise exception 'T22_FAIL_CLIENT_PREVIEW_EXECUTE: %', v_role;
        end if;

        v_target_oid := to_regprocedure(v_apply);
        if exists (
            select 1
              from pg_proc p
              cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
              join pg_roles grantee_role on grantee_role.oid = a.grantee
              join pg_roles target_role on target_role.rolname = v_role
             where p.oid = v_target_oid
               and a.grantee <> 0
               and a.privilege_type = 'EXECUTE'
               and pg_has_role(target_role.oid, grantee_role.oid, 'MEMBER')
        ) then
            raise exception 'T22_FAIL_CLIENT_APPLY_INHERITED_EXECUTE: %', v_role;
        end if;

        v_target_oid := to_regprocedure(v_preview);
        if exists (
            select 1
              from pg_proc p
              cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
              join pg_roles grantee_role on grantee_role.oid = a.grantee
              join pg_roles target_role on target_role.rolname = v_role
             where p.oid = v_target_oid
               and a.grantee <> 0
               and a.privilege_type = 'EXECUTE'
               and pg_has_role(target_role.oid, grantee_role.oid, 'MEMBER')
        ) then
            raise exception 'T22_FAIL_CLIENT_PREVIEW_INHERITED_EXECUTE: %', v_role;
        end if;
    end loop;

    if exists (
        select 1
          from pg_proc p
          cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
         where p.oid in (to_regprocedure(v_apply), to_regprocedure(v_preview))
           and a.grantee = 0
           and a.privilege_type = 'EXECUTE'
    ) then
        raise exception 'T22_FAIL_PUBLIC_REQUIRED_EXECUTE';
    end if;

    -- assert_gameweek_hold_passed: service_role EXECUTE; clients/PUBLIC denied.
    if to_regprocedure('public.assert_gameweek_hold_passed(bigint)') is null then
        raise exception 'T22_FAIL_HOLD_FUNCTION_MISSING';
    end if;
    if not has_function_privilege('service_role', 'public.assert_gameweek_hold_passed(bigint)', 'EXECUTE') then
        raise exception 'T22_FAIL_HOLD_SERVICE_EXECUTE';
    end if;
    foreach v_role in array array['anon','authenticated'] loop
        if has_function_privilege(v_role, 'public.assert_gameweek_hold_passed(bigint)', 'EXECUTE') then
            raise exception 'T22_FAIL_HOLD_CLIENT_EXECUTE: %', v_role;
        end if;
        if exists (
            select 1
              from pg_proc p
              cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
              join pg_roles grantee_role on grantee_role.oid = a.grantee
              join pg_roles target_role on target_role.rolname = v_role
             where p.oid = to_regprocedure('public.assert_gameweek_hold_passed(bigint)')
               and a.grantee <> 0
               and a.privilege_type = 'EXECUTE'
               and pg_has_role(target_role.oid, grantee_role.oid, 'MEMBER')
        ) then
            raise exception 'T22_FAIL_HOLD_INHERITED_EXECUTE: %', v_role;
        end if;
    end loop;
    if exists (
        select 1
          from pg_proc p
          cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
         where p.oid = to_regprocedure('public.assert_gameweek_hold_passed(bigint)')
           and a.grantee = 0
           and a.privilege_type = 'EXECUTE'
    ) then
        raise exception 'T22_FAIL_HOLD_PUBLIC_EXECUTE';
    end if;

    foreach v_sig in array array[
        'public.save_gameweek_fixtures(bigint,jsonb,bigint)',
        'public.confirm_gameweek_results(bigint,jsonb,jsonb)'
    ] loop
        if to_regprocedure(v_sig) is null then
            raise exception 'T22_FAIL_LEGACY_FUNCTION_MISSING: %', v_sig;
        end if;
        foreach v_role in array array['anon','authenticated','service_role'] loop
            if has_function_privilege(v_role, v_sig, 'EXECUTE') then
                raise exception 'T22_FAIL_LEGACY_EXECUTE: % %', v_role, v_sig;
            end if;
        end loop;
        if exists (
            select 1
              from pg_proc p
              cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
             where p.oid = to_regprocedure(v_sig)
               and a.grantee = 0
               and a.privilege_type = 'EXECUTE'
        ) then
            raise exception 'T22_FAIL_PUBLIC_LEGACY_EXECUTE: %', v_sig;
        end if;
    end loop;

    raise notice 'T22 VERIFY: required RPCs are service_role-only; legacy RPCs denied.';
end $$;

rollback;
\echo 'T22 PASS: required RPC ACL and legacy RPC denial verified; transaction rolled back.'