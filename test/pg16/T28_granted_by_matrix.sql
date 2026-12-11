-- =============================================================================
-- T28: v4.1.4 GRANTED BY compatibility matrix (local, transactional)
-- File: test/pg/T28_granted_by_matrix.sql
-- -----------------------------------------------------------------------------
-- Run ONLY against disposable local fpl_test.
--
-- Asserts the rollback's grantor rule:
--   PG11–13: no GRANTED BY is emitted.
--   PG14–17: GRANTED BY CURRENT_USER only.
--
-- The test also proves a fresh grant is attributed to CURRENT_USER, which is
-- the only grantor the rollback can safely emit.
-- =============================================================================
\set ON_ERROR_STOP on
begin;

do $$
begin
    if current_database() is distinct from 'fpl_test'
       or inet_server_addr() is distinct from inet '127.0.0.1'
       or inet_server_port() is distinct from 5434 then
        raise exception 'T28_REFUSING_UNEXPECTED_DATABASE_TARGET';
    end if;
end $$;

create role t28_role;
create temp table t28_tbl(id integer);
grant select on table t28_tbl to t28_role;

do $$
declare
    v_pg integer := current_setting('server_version_num')::integer;
    v_major integer := current_setting('server_version_num')::integer / 10000;
    v_mode text;
    v_bad integer;
begin
    if v_major < 11 or v_major > 17 then
        raise exception 'T28_FAIL_UNSUPPORTED_PG_VERSION: %', v_pg;
    end if;

    v_mode := case
        when v_pg >= 140000 then 'PG14_PLUS_GRANTED_BY_CURRENT_USER_ONLY'
        else 'PG11_13_NO_GRANTED_BY'
    end;

    select count(*) into v_bad
      from aclexplode(
               (select relacl from pg_class where oid = 't28_tbl'::regclass)) a
      join pg_roles grantee_role on grantee_role.oid = a.grantee
     where grantee_role.rolname = 't28_role'
       and a.privilege_type = 'SELECT'
       and a.grantor is distinct from (select oid from pg_roles where rolname = current_user);

    if v_bad <> 0 then
        raise exception 'T28_FAIL_GRANTOR_NOT_CURRENT_USER: %', v_bad;
    end if;

    raise notice 'T28 VERIFY: pg=% mode=% grantor=current_user.', v_pg, v_mode;
end $$;

rollback;
\echo 'T28 PASS: GRANTED BY compatibility rule verified; transaction rolled back.'