-- =============================================================================
-- T21: v4.1.4 schema USAGE checks (local, transactional)
-- File: test/pg/T21_schema_usage.sql
-- -----------------------------------------------------------------------------
-- Run ONLY against disposable local fpl_test, in this order:
--   1) 00_setup.sql
--   2) 01_apply_v4_1_1.sql
--   3) T21_schema_usage.sql
--
-- Proves:
--   * a role with no schema USAGE is detected (PUBLIC path removed),
--   * the actual apply_gameweek owner has USAGE on public + extensions,
--   * the actual create_gameweek_preview_token owner has USAGE on extensions,
--   * granting USAGE directly to the role makes the check pass.
-- All changes are rolled back.
-- =============================================================================
\set ON_ERROR_STOP on
begin;

do $$
begin
    if current_database() is distinct from 'fpl_test'
       or inet_server_addr() is distinct from inet '127.0.0.1'
       or inet_server_port() is distinct from 5434 then
        raise exception 'T21_REFUSING_UNEXPECTED_DATABASE_TARGET';
    end if;
end $$;

create role t21_low;

-- Remove both the direct role path and the PUBLIC path.
revoke usage on schema public from t21_low;
revoke usage on schema extensions from t21_low;
revoke usage on schema public from public;
revoke usage on schema extensions from public;

-- ---- Negative + actual-owner positive ------------------------------------
do $$
declare
    v_apply_owner oid;
    v_preview_owner oid;
    v_apply_sig text := 'public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)';
    v_preview_sig text := 'public.create_gameweek_preview_token(jsonb)';
begin
    -- Negative: role must NOT have USAGE via any path.
    if has_schema_privilege('t21_low', 'public', 'USAGE') then
        raise exception 'T21_FAIL_SCHEMA_PUBLIC_UNEXPECTEDLY_PRESENT';
    end if;
    if has_schema_privilege('t21_low', 'extensions', 'USAGE') then
        raise exception 'T21_FAIL_SCHEMA_EXTENSIONS_UNEXPECTEDLY_PRESENT';
    end if;

    -- Actual owners must have the required USAGE.
    select proowner into v_apply_owner from pg_proc where oid = to_regprocedure(v_apply_sig);
    select proowner into v_preview_owner from pg_proc where oid = to_regprocedure(v_preview_sig);
    if v_apply_owner is null or v_preview_owner is null then
        raise exception 'T21_FAIL_REQUIRED_FUNCTION_MISSING';
    end if;

    if not has_schema_privilege(v_apply_owner, 'public', 'USAGE') then
        raise exception 'T21_FAIL_APPLY_OWNER_NO_PUBLIC_USAGE';
    end if;
    if not has_schema_privilege(v_apply_owner, 'extensions', 'USAGE') then
        raise exception 'T21_FAIL_APPLY_OWNER_NO_EXTENSIONS_USAGE';
    end if;
    if not has_schema_privilege(v_preview_owner, 'extensions', 'USAGE') then
        raise exception 'T21_FAIL_PREVIEW_OWNER_NO_EXTENSIONS_USAGE';
    end if;

    raise notice 'T21 NEGATIVE DETECTED + ACTUAL OWNER POSITIVE PASS.';
end $$;

-- ---- Positive role path (direct grant, not PUBLIC) -----------------------
grant usage on schema public, extensions to t21_low;

do $$
begin
    if not has_schema_privilege('t21_low', 'public', 'USAGE') then
        raise exception 'T21_FAIL_SCHEMA_PUBLIC_STILL_MISSING';
    end if;
    if not has_schema_privilege('t21_low', 'extensions', 'USAGE') then
        raise exception 'T21_FAIL_SCHEMA_EXTENSIONS_STILL_MISSING';
    end if;
    raise notice 'T21 POSITIVE ROLE PATH PASS.';
end $$;

rollback;
\echo 'T21 PASS: schema USAGE predicates detect missing USAGE and pass when granted; transaction rolled back.'