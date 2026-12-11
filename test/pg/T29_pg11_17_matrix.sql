-- =============================================================================
-- T29: PostgreSQL 11–17 compatibility matrix (local, transactional)
-- File: test/pg/T29_pg11_17_matrix.sql
-- -----------------------------------------------------------------------------
-- Run ONLY against disposable local fpl_test on a supported PG11–17 server.
--
-- Asserts the catalog surface used by the v4.1.4 draft:
--   * server_version_num is in the supported matrix;
--   * pg_proc.prokind exists (PG11+);
--   * pg_policy / pg_default_acl exist;
--   * MEMBER membership checks are available.
-- =============================================================================
\set ON_ERROR_STOP on
begin;

do $$
begin
    if current_database() is distinct from 'fpl_test'
       or inet_server_addr() is distinct from inet '127.0.0.1'
       or inet_server_port() is distinct from 5433 then
        raise exception 'T29_REFUSING_UNEXPECTED_DATABASE_TARGET';
    end if;
end $$;

do $$
declare
    v_pg integer := current_setting('server_version_num')::integer;
    v_major integer := current_setting('server_version_num')::integer / 10000;
    v_prokind integer;
    v_policy integer;
    v_default_acl integer;
begin
    if v_major < 11 or v_major > 17 then
        raise exception 'T29_FAIL_UNSUPPORTED_PG_VERSION: %', v_pg;
    end if;

    select count(*) into v_prokind
      from pg_attribute
     where attrelid = 'pg_proc'::regclass and attname = 'prokind' and attnum > 0;
    if v_prokind <> 1 then
        raise exception 'T29_FAIL_PROKIND_MISSING';
    end if;

    select count(*) into v_policy
      from pg_class where oid = 'pg_policy'::regclass;
    if v_policy <> 1 then
        raise exception 'T29_FAIL_PG_POLICY_MISSING';
    end if;

    select count(*) into v_default_acl
      from pg_class where oid = 'pg_default_acl'::regclass;
    if v_default_acl <> 1 then
        raise exception 'T29_FAIL_PG_DEFAULT_ACL_MISSING';
    end if;

    if not pg_has_role(current_user, current_user, 'MEMBER') then
        raise exception 'T29_FAIL_MEMBER_MEMBERSHIP_UNAVAILABLE';
    end if;

    raise notice 'T29 VERIFY: PG% compatibility surface present.', v_pg;
end $$;

rollback;
\echo 'T29 PASS: PostgreSQL 11–17 compatibility surface verified; transaction rolled back.'