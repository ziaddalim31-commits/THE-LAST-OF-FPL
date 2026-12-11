-- =============================================================================
-- T20: v4.1.3 ACL owner-gap checks (predicate-level local test)
-- File: test/pg/T20_acl_owner_gaps.sql
-- -----------------------------------------------------------------------------
-- Run ONLY against disposable local fpl_test, in this order:
--   1) 00_setup.sql
--   2) 01_apply_v4_1_1.sql
--   3) T20_acl_owner_gaps.sql
--
-- This test does NOT run the v4.1.3 migration file. It exercises the exact
-- predicates added in v4.1.3 6a/6b/6c against a low-privilege SECURITY DEFINER
-- owner, then grants the missing privileges and re-checks. It proves:
--   * missing schema USAGE is detected,
--   * missing SELECT on read tables is detected,
--   * missing LOCK TABLE capability (ownership) is detected,
--   * missing EXECUTE on extensions.digest(text,text) is detected,
--   * the positive case passes for every check except LOCK for a non-owner,
--   * LOCK is proven possible for the table owner (postgres).
-- All changes are transactional and rolled back.
-- =============================================================================
\set ON_ERROR_STOP on
begin;

do $$
begin
    if current_database() is distinct from 'fpl_test'
       or inet_server_addr() is distinct from inet '127.0.0.1'
       or inet_server_port() is distinct from 5434 then
        raise exception 'T20_REFUSING_UNEXPECTED_DATABASE_TARGET';
    end if;
end $$;

-- Low-privilege SECURITY DEFINER owner used to simulate a broken owner.
create role t20_low;

create function public.t20_apply_like()
returns integer
language plpgsql
security definer
set search_path = pg_catalog
as $$
begin
    perform 1 from public.players
     where is_active = true and hearts > 0 order by id for update;
    perform extensions.digest('t20', 'sha256');
    return 1;
end;
$$;

alter function public.t20_apply_like() owner to t20_low;

-- Strip every privilege the v4.1.3 checks require.
revoke all on schema public from t20_low;
revoke usage on schema public from public;
revoke all on table
    public.players, public.gameweeks, public.matches,
    public.gameweek_byes, public.player_gameweek_history
from t20_low;
do $$
declare v_seq text;
begin
    foreach v_seq in array array[
        'public.players_id_seq','public.gameweeks_id_seq','public.matches_id_seq',
        'public.gameweek_byes_id_seq','public.player_gameweek_history_id_seq'
    ] loop
        if to_regclass(v_seq) is not null then
            execute format('revoke all on sequence %s from t20_low', v_seq);
        end if;
    end loop;
end $$;
revoke execute on function extensions.digest(text,text) from t20_low;
-- pgcrypto grants EXECUTE on digest to PUBLIC by default. Revoking only from
-- t20_low leaves the PUBLIC path intact, so the effective privilege is still
-- present. Remove the PUBLIC path too (transactional; rolled back at the end).
revoke execute on function extensions.digest(text,text) from public;

-- ---- Negative cases: every gap must be detected --------------------------
do $$
declare
    v_owner text := 't20_low';
    v_tbl text;
    v_rel regclass;
    v_relowner oid;
    v_is_owner boolean;
begin
    -- 6a: schema USAGE missing.
    if has_schema_privilege(v_owner, 'public', 'USAGE') then
        raise exception 'T20_FAIL_SCHEMA_USAGE_UNEXPECTEDLY_PRESENT';
    end if;

    -- 6b/6c: SELECT missing on every read table.
    foreach v_tbl in array array['players','gameweeks','matches','gameweek_byes'] loop
        v_rel := to_regclass('public.' || v_tbl);
        if has_table_privilege(v_owner, v_rel, 'SELECT') then
            raise exception 'T20_FAIL_SELECT_UNEXPECTEDLY_PRESENT: %', v_tbl;
        end if;
    end loop;

    -- 6b: LOCK TABLE capability missing (non-owner, non-member, non-superuser).
    select relowner into v_relowner from pg_class where oid = 'public.players'::regclass;
    v_is_owner := (v_owner::regrole::oid = v_relowner)
        or pg_has_role(v_owner::regrole::oid, v_relowner, 'USAGE')
        or (select rolsuper from pg_roles where oid = v_owner::regrole::oid);
    if v_is_owner then
        raise exception 'T20_FAIL_LOCK_UNEXPECTEDLY_POSSIBLE';
    end if;

    -- 6b: digest EXECUTE missing.
    if has_function_privilege(v_owner, 'extensions.digest(text,text)', 'EXECUTE') then
        raise exception 'T20_FAIL_DIGEST_UNEXPECTEDLY_PRESENT';
    end if;

    raise notice 'T20 NEGATIVE CASES DETECTED: schema/SELECT/LOCK/digest.';
end $$;

-- ---- Positive cases: grant the required privileges -----------------------
grant usage on schema public to t20_low;
grant select on table
    public.players, public.gameweeks, public.matches, public.gameweek_byes
to t20_low;
grant update on table public.players, public.gameweeks, public.matches to t20_low;
grant insert on table
    public.gameweeks, public.matches, public.gameweek_byes, public.player_gameweek_history
to t20_low;
do $$
declare v_seq text;
begin
    foreach v_seq in array array[
        'public.players_id_seq','public.gameweeks_id_seq','public.matches_id_seq',
        'public.gameweek_byes_id_seq','public.player_gameweek_history_id_seq'
    ] loop
        if to_regclass(v_seq) is not null then
            execute format('grant usage, select, update on sequence %s to t20_low', v_seq);
        end if;
    end loop;
end $$;
grant execute on function extensions.digest(text,text) to t20_low;

do $$
declare
    v_owner text := 't20_low';
    v_tbl text;
    v_rel regclass;
    v_relowner oid;
    v_is_owner boolean;
    v_owner_is_postgres boolean;
begin
    -- 6a positive.
    if not has_schema_privilege(v_owner, 'public', 'USAGE') then
        raise exception 'T20_FAIL_SCHEMA_USAGE_STILL_MISSING';
    end if;

    -- 6b/6c positive SELECT.
    foreach v_tbl in array array['players','gameweeks','matches','gameweek_byes'] loop
        v_rel := to_regclass('public.' || v_tbl);
        if not has_table_privilege(v_owner, v_rel, 'SELECT') then
            raise exception 'T20_FAIL_SELECT_STILL_MISSING: %', v_tbl;
        end if;
    end loop;

    -- 6b positive digest.
    if not has_function_privilege(v_owner, 'extensions.digest(text,text)', 'EXECUTE') then
        raise exception 'T20_FAIL_DIGEST_STILL_MISSING';
    end if;

    -- LOCK is intentionally still false for a non-owner (no grantable LOCK).
    select relowner into v_relowner from pg_class where oid = 'public.players'::regclass;
    v_is_owner := (v_owner::regrole::oid = v_relowner)
        or pg_has_role(v_owner::regrole::oid, v_relowner, 'USAGE')
        or (select rolsuper from pg_roles where oid = v_owner::regrole::oid);
    if v_is_owner then
        raise exception 'T20_FAIL_LOCK_UNEXPECTEDLY_POSSIBLE_FOR_NON_OWNER';
    end if;

    -- LOCK is possible for the table owner (postgres in the local harness).
    v_owner_is_postgres := (
        (select relowner from pg_class where oid = 'public.players'::regclass)
            = (select oid from pg_roles where rolname = 'postgres')
        or pg_has_role('postgres',
            (select relowner from pg_class where oid = 'public.players'::regclass),
            'USAGE')
        or (select rolsuper from pg_roles where rolname = 'postgres')
    );
    if not v_owner_is_postgres then
        raise exception 'T20_FAIL_LOCK_NOT_POSSIBLE_FOR_TABLE_OWNER';
    end if;

    raise notice 'T20 POSITIVE CASES PASS (LOCK for non-owner correctly false).';
end $$;

rollback;
\echo 'T20 PASS: v4.1.3 owner-gap predicates detect missing privileges and pass when granted; transaction rolled back.'