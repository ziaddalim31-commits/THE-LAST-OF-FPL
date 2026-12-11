-- =============================================================================
-- T24: v4.1.4 role-membership matrix (local, transactional)
-- File: test/pg/T24_membership_matrix.sql
-- -----------------------------------------------------------------------------
-- Run ONLY against disposable local fpl_test.
--
-- Proves the version-compatible membership rule used by the migration:
--   PG11–15: MEMBER is the available membership/SET-ROLE path test.
--   PG16–17: USAGE (inherited) and SET (can SET ROLE) are both available.
--
-- A NOINHERIT member is still a MEMBER and can SET ROLE on PG16+, but does not
-- inherit privileges via USAGE. This is the distinction the helper encodes.
-- =============================================================================
\set ON_ERROR_STOP on
begin;

do $$
begin
    if current_database() is distinct from 'fpl_test'
       or inet_server_addr() is distinct from inet '127.0.0.1'
       or inet_server_port() is distinct from 5433 then
        raise exception 'T24_REFUSING_UNEXPECTED_DATABASE_TARGET';
    end if;
end $$;

create role t24_parent;
create role t24_inherit;
create role t24_noinherit noinherit;

create temp table t24_tbl(id integer);
grant insert on table t24_tbl to t24_parent;
grant t24_parent to t24_inherit;
grant t24_parent to t24_noinherit;

do $$
declare
    v_pg integer := current_setting('server_version_num')::integer;
    v_major integer := current_setting('server_version_num')::integer / 10000;
begin
    if v_major < 11 or v_major > 17 then
        raise exception 'T24_FAIL_UNSUPPORTED_PG_VERSION: %', v_pg;
    end if;

    if not pg_has_role('t24_inherit', 't24_parent', 'MEMBER') then
        raise exception 'T24_FAIL_INHERIT_MEMBER_NOT_DETECTED';
    end if;
    if not pg_has_role('t24_noinherit', 't24_parent', 'MEMBER') then
        raise exception 'T24_FAIL_NOINHERIT_MEMBER_NOT_DETECTED';
    end if;

    if v_pg >= 160000 then
        if not pg_has_role('t24_inherit', 't24_parent', 'USAGE') then
            raise exception 'T24_FAIL_INHERIT_USAGE_NOT_DETECTED';
        end if;
        if pg_has_role('t24_noinherit', 't24_parent', 'USAGE') then
            raise exception 'T24_FAIL_NOINHERIT_USAGE_UNEXPECTEDLY_DETECTED';
        end if;
        if not pg_has_role('t24_inherit', 't24_parent', 'SET') then
            raise exception 'T24_FAIL_INHERIT_SET_NOT_DETECTED';
        end if;
        if not pg_has_role('t24_noinherit', 't24_parent', 'SET') then
            raise exception 'T24_FAIL_NOINHERIT_SET_NOT_DETECTED';
        end if;
    else
        if not pg_has_role('t24_inherit', 't24_parent', 'USAGE') then
            raise exception 'T24_FAIL_INHERIT_USAGE_NOT_DETECTED';
        end if;
        if pg_has_role('t24_noinherit', 't24_parent', 'USAGE') then
            raise exception 'T24_FAIL_NOINHERIT_USAGE_UNEXPECTEDLY_DETECTED';
        end if;
    end if;

    raise notice 'T24 VERIFY: membership matrix passed for PG%.', v_pg;
end $$;

rollback;
\echo 'T24 PASS: version-compatible membership matrix verified; transaction rolled back.'