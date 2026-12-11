-- =============================================================================
-- T25: v4.1.4 safe RLS allowlist identity (local, transactional)
-- File: test/pg/T25_rls_allowlist_identity.sql
-- -----------------------------------------------------------------------------
-- Run ONLY against disposable local fpl_test.
--
-- Proves:
--   * PUBLIC (OID 0) is recognized as a policy role without calling
--     pg_has_role(..., 0);
--   * a named role policy is recognized by role OID;
--   * a policy for an unrelated role is not treated as applying to the owner.
-- =============================================================================
\set ON_ERROR_STOP on
begin;

do $$
begin
    if current_database() is distinct from 'fpl_test'
       or inet_server_addr() is distinct from inet '127.0.0.1'
       or inet_server_port() is distinct from 5434 then
        raise exception 'T25_REFUSING_UNEXPECTED_DATABASE_TARGET';
    end if;
end $$;

create role t25_role;
create role t25_other;

create temp table t25_tbl(id integer);
alter table t25_tbl enable row level security;
create policy t25_public on t25_tbl for select to public using (true);
create policy t25_role on t25_tbl for select to t25_role using (true);
create policy t25_other on t25_tbl for select to t25_other using (true);

do $$
declare
    v_rel oid := 't25_tbl'::regclass;
    v_role_oid oid := (select oid from pg_roles where rolname = 't25_role');
begin
    if not exists (
        select 1 from pg_policy p
         where p.polrelid = v_rel
           and p.polpermissive
           and p.polcmd = 'r'
           and 0 = ANY(p.polroles)
    ) then
        raise exception 'T25_FAIL_PUBLIC_POLICY_NOT_RECOGNIZED';
    end if;

    if not exists (
        select 1 from pg_policy p
         where p.polrelid = v_rel
           and p.polpermissive
           and p.polcmd = 'r'
           and exists (
               select 1 from unnest(p.polroles) as role_entry(role_oid)
                where role_entry.role_oid = v_role_oid
           )
    ) then
        raise exception 'T25_FAIL_NAMED_ROLE_POLICY_NOT_RECOGNIZED';
    end if;

    if exists (
        select 1 from pg_policy p
         where p.polrelid = v_rel
           and p.polname = 't25_other'
           and exists (
               select 1 from unnest(p.polroles) as role_entry(role_oid)
                where role_entry.role_oid = v_role_oid
           )
    ) then
        raise exception 'T25_FAIL_UNRELATED_POLICY_TREATED_AS_APPLICABLE';
    end if;

    if exists (
        select 1 from pg_policy p
         where p.polrelid = v_rel
           and p.polname = 't25_role'
           and 0 = ANY(p.polroles)
    ) then
        raise exception 'T25_FAIL_PUBLIC_OID_IN_NAMED_ROLE_POLICY';
    end if;

    raise notice 'T25 VERIFY: PUBLIC and named-role RLS policy identities are safe.';
end $$;

rollback;
\echo 'T25 PASS: safe RLS allowlist identity verified; transaction rolled back.'