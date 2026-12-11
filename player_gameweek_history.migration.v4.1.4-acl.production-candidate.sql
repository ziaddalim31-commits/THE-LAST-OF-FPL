-- =============================================================================
-- THE LAST OF FPL — AUTONOMOUS MODE V2 — ACL/RLS Lockdown (PRODUCTION CANDIDATE v4.1.4)
-- File: player_gameweek_history.migration.v4.1.4-acl.production-candidate.sql
-- -----------------------------------------------------------------------------
-- STATUS: PRODUCTION CANDIDATE — REVIEW REQUIRED. Do NOT execute without explicit
--         operator approval AND a verified database backup / PITR snapshot.
-- Derived from player_gameweek_history.migration.v4.1.4-acl.draft.sql. The DRAFT
-- file is preserved unchanged. This candidate differs in the target gate and in
-- the SECURITY DEFINER classification (platform vs manual-review).
--
-- ENVIRONMENT GATE (fail closed):
--   app.acl_expected_env must be 'production'.
--   app.acl_expected_db must equal current_database().
--   app.allow_v414_manual_definers must be 'true' if public.is_site_admin() exists.
--
-- SAFETY:
--   * No production connection or execution is performed by this file.
--   * The transaction is fail-closed: any unprovable condition raises.
--   * v4.1.4 requires a populated v4.1.4 snapshot before it will run.
-- =============================================================================


-- =============================================================================
-- SECTION 0 — PREFLIGHT (read-only; refuses unexpected target or missing snapshot)
-- =============================================================================
begin;

-- Version-compatible role-path helpers. They are TEMP objects and disappear at
-- session end. The SET branch is never evaluated on PG11–15.
-- C1 FIX: the functions are created EXPLICITLY in pg_temp (schema-qualified in
-- the CREATE statement) so creation-time resolution matches the pg_temp.-qualified
-- call sites regardless of the session search_path. Qualifying the CREATE both
-- initializes the temporary schema and guarantees the function-body validation of
-- _v414_policy_applies (which references pg_temp._v414_has_role_path) resolves.
create or replace function pg_temp._v414_has_role_path(target_role oid, member_role oid)
returns boolean
language plpgsql
stable
set search_path = pg_catalog
as $$
begin
    if current_setting('server_version_num')::integer >= 160000 then
        return pg_has_role(target_role, member_role, 'USAGE')
            or pg_has_role(target_role, member_role, 'SET');
    end if;
    return pg_has_role(target_role, member_role, 'MEMBER');
end;
$$;

-- Safe RLS policy-role identity: PUBLIC is OID 0 and must not be passed to
-- pg_has_role(). A non-zero policy role applies when the owner can use/set it.
create or replace function pg_temp._v414_policy_applies(polroles oid[], role_oid oid)
returns boolean
language sql
stable
set search_path = pg_catalog
as $$
    select 0 = ANY(polroles)
        or exists (
            select 1
              from unnest(polroles) as role_entry(role_oid)
             where role_entry.role_oid <> 0
               and pg_temp._v414_has_role_path(role_oid, role_entry.role_oid)
        );
$$;

-- Conservative RLS expression allowlist. Anything not provably true is rejected.
create or replace function pg_temp._v414_expr_permissive(p_expr text)
returns boolean
language sql
immutable
set search_path = pg_catalog
as $$
    select p_expr is null
        or btrim(p_expr) in (
            'true',
            '1 = 1',
            '1=1',
            'current_user = current_user',
            'session_user = session_user'
        );
$$;

-- Environment gate is explicit and fail-closed:
--   * app.acl_expected_env must be set to production.
--   * app.acl_expected_db must equal current_database().
--   * Version gate accepts major 11–17 (floor(server_version_num/10000)), so
--     point releases such as 17.12 (170012) are accepted.
--   * SUPPORT POLICY: the FULL local matrix (v4.1.1 harness + T18 + T22–T31) is
--     supported on PostgreSQL 16–17 only. PG11–15 pass the gate but are NOT
--     runnable end-to-end because the v4.1.1 baseline and T18 require PG16+
--     (SET/INHERIT role options, pg_has_role 'USAGE'/'SET').
do $$
declare
    v_env text := current_setting('app.acl_expected_env', true);
    v_db  text := current_setting('app.acl_expected_db', true);
    v_pg_version integer := current_setting('server_version_num')::integer;
    v_pg_major integer;
begin
    v_pg_major := v_pg_version / 10000;
    if v_env is null or v_env = '' then
        raise exception 'ACL_REFUSE: app.acl_expected_env is not set (fail closed).';
    end if;
    if v_env <> 'production' then
        raise exception 'ACL_REFUSE: environment "%" is not supported. This candidate runs only with app.acl_expected_env=production.', v_env;
    end if;
    if v_db is null or v_db = '' or v_db is distinct from current_database() then
        raise exception 'ACL_REFUSE: production db mismatch (expected "%", found "%").', v_db, current_database();
    end if;
    if v_pg_major < 11 or v_pg_major > 17 then
        raise exception 'ACL_REFUSE: unsupported PostgreSQL major version % (server_version_num %, expected major 11..17)', v_pg_major, v_pg_version;
    end if;

    if to_regclass('public.players') is null then raise exception 'ACL_PREFLIGHT_MISSING_TABLE: public.players'; end if;
    if to_regclass('public.gameweeks') is null then raise exception 'ACL_PREFLIGHT_MISSING_TABLE: public.gameweeks'; end if;
    if to_regclass('public.matches') is null then raise exception 'ACL_PREFLIGHT_MISSING_TABLE: public.matches'; end if;
    if to_regclass('public.gameweek_byes') is null then raise exception 'ACL_PREFLIGHT_MISSING_TABLE: public.gameweek_byes'; end if;
    if to_regclass('public.player_gameweek_history') is null then raise exception 'ACL_PREFLIGHT_MISSING_TABLE: public.player_gameweek_history'; end if;

    if not exists (select 1 from pg_roles where rolname = 'anon') then
        raise exception 'ACL_PREFLIGHT_MISSING_ROLE: anon';
    end if;
    if not exists (select 1 from pg_roles where rolname = 'authenticated') then
        raise exception 'ACL_PREFLIGHT_MISSING_ROLE: authenticated';
    end if;
    if not exists (select 1 from pg_roles where rolname = 'service_role') then
        raise exception 'ACL_PREFLIGHT_MISSING_ROLE: service_role';
    end if;

    if to_regprocedure('public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)') is null then
        raise exception 'ACL_PREFLIGHT_MISSING_FUNCTION: public.apply_gameweek(required signature)';
    end if;
    if to_regprocedure('public.create_gameweek_preview_token(jsonb)') is null then
        raise exception 'ACL_PREFLIGHT_MISSING_FUNCTION: public.create_gameweek_preview_token(jsonb)';
    end if;
    if to_regprocedure('public.assert_gameweek_hold_passed(bigint)') is null then
        raise exception 'ACL_PREFLIGHT_MISSING_FUNCTION: public.assert_gameweek_hold_passed(bigint)';
    end if;
    if to_regprocedure('extensions.digest(text,text)') is null then
        raise exception 'ACL_PREFLIGHT_MISSING_FUNCTION: extensions.digest(text,text)';
    end if;

    -- A superuser target role cannot be locked out by ACLs; fail closed.
    if exists (
        select 1 from pg_roles
         where rolname in ('anon','authenticated','service_role')
           and rolsuper
    ) then
        raise exception 'ACL_PREFLIGHT_TARGET_ROLE_SUPERUSER: ACL lockdown cannot constrain a superuser target role';
    end if;

    -- Strict snapshot prerequisite. The v4.1.4 rollback cannot restore what was
    -- never captured, so the migration refuses to run without a matching snapshot.
    if to_regclass('public._acl_v414_objects') is null
       or to_regclass('public._acl_v414_grants') is null
       or to_regclass('public._acl_v414_default_acls') is null
       or to_regclass('public._acl_v414_meta') is null then
        raise exception 'ACL_REFUSE: v4.1.4 snapshot tables missing. Run acl_v4.1.4_snapshot.sql first.';
    end if;
    if (select count(*) from public._acl_v414_objects) = 0 then
        raise exception 'ACL_REFUSE: v4.1.4 snapshot is empty. Run acl_v4.1.4_snapshot.sql first.';
    end if;
    if not exists (
        select 1 from public._acl_v414_meta
         where key = 'snapshot_version' and value = '4.1.4'
    ) then
        raise exception 'ACL_REFUSE: v4.1.4 snapshot metadata is missing or has the wrong version.';
    end if;
    if (select value from public._acl_v414_meta where key = 'database_name')
       is distinct from current_database() then
        raise exception 'ACL_REFUSE: v4.1.4 snapshot database_name does not match current_database()';
    end if;
    if (select value from public._acl_v414_meta where key = 'server_version_num')::integer
       is distinct from v_pg_version then
        raise exception 'ACL_REFUSE: v4.1.4 snapshot server_version_num does not match the live server';
    end if;
end
$$;


-- =============================================================================
-- SECTION 1 — TABLE-LEVEL WRITE REVOKE (PUBLIC + 3 roles)
-- Preserves SELECT. Revokes INSERT/UPDATE/DELETE/TRUNCATE/REFERENCES/TRIGGER.
-- =============================================================================
do $$
declare
    v_rel regclass;
    v_role text;
begin
    foreach v_rel in array array[
        'public.players'::regclass,
        'public.gameweeks'::regclass,
        'public.matches'::regclass,
        'public.gameweek_byes'::regclass,
        'public.player_gameweek_history'::regclass
    ] loop
        execute format('revoke insert, update, delete, truncate, references, trigger on %s from public', v_rel);
        foreach v_role in array array['anon','authenticated','service_role'] loop
            execute format('revoke insert, update, delete, truncate, references, trigger on %s from %I', v_rel, v_role);
        end loop;

        if exists (
            select 1 from aclexplode(coalesce(
                (select relacl from pg_class where oid = v_rel),
                acldefault('r', (select relowner from pg_class where oid = v_rel)))) a
            where a.grantee = 0
              and a.privilege_type in ('INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER')
        ) then
            raise exception 'ACL_FAIL_PUBLIC_TABLE_WRITE: %', v_rel;
        end if;
        foreach v_role in array array['anon','authenticated','service_role'] loop
            if exists (
                select 1 from aclexplode(coalesce(
                    (select relacl from pg_class where oid = v_rel),
                    acldefault('r', (select relowner from pg_class where oid = v_rel)))) a
                join pg_roles r on r.oid = a.grantee
                where r.rolname = v_role
                  and a.privilege_type in ('INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER')
            ) then
                raise exception 'ACL_FAIL_ROLE_TABLE_WRITE: % %', v_role, v_rel;
            end if;
        end loop;
    end loop;
end
$$;

-- =============================================================================
-- SECTION 1b — PRESERVE SELECT
-- =============================================================================
grant select on table
    public.players,
    public.gameweeks,
    public.matches,
    public.gameweek_byes,
    public.player_gameweek_history
to anon, authenticated, service_role;


-- =============================================================================
-- SECTION 2 — COLUMN-LEVEL WRITE REVOKE
-- Revokes INSERT/UPDATE/REFERENCES on every column of the 5 tables.
-- =============================================================================
do $$
declare
    v_rel regclass;
    v_col record;
    v_role text;
begin
    foreach v_rel in array array[
        'public.players'::regclass,
        'public.gameweeks'::regclass,
        'public.matches'::regclass,
        'public.gameweek_byes'::regclass,
        'public.player_gameweek_history'::regclass
    ] loop
        for v_col in
            select attname from pg_attribute
            where attrelid = v_rel and attnum > 0 and not attisdropped
        loop
            execute format('revoke insert (%I), update (%I), references (%I) on table %s from public', v_col.attname, v_col.attname, v_col.attname, v_rel);
            foreach v_role in array array['anon','authenticated','service_role'] loop
                execute format('revoke insert (%I), update (%I), references (%I) on table %s from %I', v_col.attname, v_col.attname, v_col.attname, v_rel, v_role);
            end loop;
        end loop;

        if exists (
            select 1 from pg_attribute c
            where c.attrelid = v_rel and c.attnum > 0 and not c.attisdropped
              and c.attacl is not null
              and (select count(*)
                     from aclexplode(c.attacl) a
                    where a.grantee = 0
                      and a.privilege_type in ('INSERT','UPDATE','REFERENCES')) > 0
        ) then
            raise exception 'ACL_FAIL_PUBLIC_COLUMN_WRITE: %', v_rel;
        end if;
    end loop;
end
$$;


-- =============================================================================
-- SECTION 3 — SEQUENCE PRIVILEGES
-- Revokes USAGE/SELECT/UPDATE on identity sequences owned by the 5 tables.
-- =============================================================================
do $$
declare
    v_seq record;
    v_role text;
begin
    for v_seq in
        select distinct s.oid, s.relname, n.nspname, s.relowner
          from pg_class s
          join pg_namespace n on n.oid = s.relnamespace
          join pg_depend d on d.objid = s.oid and d.classid = 'pg_class'::regclass and d.refclassid = 'pg_class'::regclass
         where s.relkind = 'S'
           and d.deptype = 'i'
           and d.refobjid in (
               'public.players'::regclass,
               'public.gameweeks'::regclass,
               'public.matches'::regclass,
               'public.gameweek_byes'::regclass,
               'public.player_gameweek_history'::regclass
           )
    loop
        execute format('revoke usage, select, update on sequence %I.%I from public', v_seq.nspname, v_seq.relname);
        foreach v_role in array array['anon','authenticated','service_role'] loop
            execute format('revoke usage, select, update on sequence %I.%I from %I', v_seq.nspname, v_seq.relname, v_role);
        end loop;

        if exists (
            select 1 from aclexplode(coalesce(
                (select relacl from pg_class where oid = v_seq.oid),
                acldefault('S', v_seq.relowner))) a
            where a.grantee = 0
              and a.privilege_type in ('USAGE','SELECT','UPDATE')
        ) then
            raise exception 'ACL_FAIL_PUBLIC_SEQUENCE: %.%', v_seq.nspname, v_seq.relname;
        end if;
    end loop;
end
$$;


-- =============================================================================
-- SECTION 4 — INHERITED / SET ROLE MEMBERSHIP CHECK (TABLE + COLUMN + SEQUENCE)
-- A role granted membership into a role holding write privileges could regain
-- write access. Version-compatible helper:
--   PG11–15 MEMBER; PG16–17 USAGE or SET.
-- =============================================================================
do $$
declare
    v_rel regclass;
    v_role text;
    v_seq record;
begin
    foreach v_rel in array array[
        'public.players'::regclass,
        'public.gameweeks'::regclass,
        'public.matches'::regclass,
        'public.gameweek_byes'::regclass,
        'public.player_gameweek_history'::regclass
    ] loop
        foreach v_role in array array['anon','authenticated','service_role'] loop
            if exists (
                select 1 from aclexplode(coalesce(
                    (select relacl from pg_class where oid = v_rel),
                    acldefault('r', (select relowner from pg_class where oid = v_rel)))) a
                join pg_roles grantee_role on grantee_role.oid = a.grantee
                join pg_roles target_role on target_role.rolname = v_role
                where a.grantee <> 0
                  and a.privilege_type in ('INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER')
                  and pg_temp._v414_has_role_path(target_role.oid, grantee_role.oid)
            ) then
                raise exception 'ACL_FAIL_INHERITED_OR_SET_TABLE_WRITE: % %', v_role, v_rel;
            end if;
        end loop;
    end loop;

    foreach v_rel in array array[
        'public.players'::regclass,
        'public.gameweeks'::regclass,
        'public.matches'::regclass,
        'public.gameweek_byes'::regclass,
        'public.player_gameweek_history'::regclass
    ] loop
        foreach v_role in array array['anon','authenticated','service_role'] loop
            if exists (
                select 1 from pg_attribute c
                where c.attrelid = v_rel and c.attnum > 0 and not c.attisdropped
                  and c.attacl is not null
                  and (select count(*)
                         from aclexplode(c.attacl) a
                         join pg_roles grantee_role on grantee_role.oid = a.grantee
                         join pg_roles target_role on target_role.rolname = v_role
                        where a.grantee <> 0
                          and a.privilege_type in ('INSERT','UPDATE','REFERENCES')
                          and pg_temp._v414_has_role_path(target_role.oid, grantee_role.oid)) > 0
            ) then
                raise exception 'ACL_FAIL_INHERITED_OR_SET_COLUMN_WRITE: % %', v_role, v_rel;
            end if;
        end loop;
    end loop;

    for v_seq in
        select distinct s.oid, s.relname, n.nspname
          from pg_class s
          join pg_namespace n on n.oid = s.relnamespace
          join pg_depend d on d.objid = s.oid and d.classid = 'pg_class'::regclass and d.refclassid = 'pg_class'::regclass
         where s.relkind = 'S'
           and d.deptype = 'i'
           and d.refobjid in (
               'public.players'::regclass,
               'public.gameweeks'::regclass,
               'public.matches'::regclass,
               'public.gameweek_byes'::regclass,
               'public.player_gameweek_history'::regclass
           )
    loop
        foreach v_role in array array['anon','authenticated','service_role'] loop
            if exists (
                select 1 from aclexplode(coalesce(
                    (select relacl from pg_class where oid = v_seq.oid),
                    acldefault('S', (select relowner from pg_class where oid = v_seq.oid)))) a
                join pg_roles grantee_role on grantee_role.oid = a.grantee
                join pg_roles target_role on target_role.rolname = v_role
                where a.grantee <> 0
                  and a.privilege_type in ('USAGE','SELECT','UPDATE')
                  and pg_temp._v414_has_role_path(target_role.oid, grantee_role.oid)
            ) then
                raise exception 'ACL_FAIL_INHERITED_OR_SET_SEQUENCE: % %.%', v_role, v_seq.nspname, v_seq.relname;
            end if;
        end loop;
    end loop;
end
$$;


-- =============================================================================
-- SECTION 5 — REQUIRED RPC ACL + LEGACY RPC REVOKE
-- Required RPCs: apply_gameweek, create_gameweek_preview_token.
-- Legacy RPCs:  save_gameweek_fixtures, confirm_gameweek_results.
-- =============================================================================
do $$
declare
    v_sig text;
    v_role text;
    v_required_count integer := 0;
begin
    -- 5a. Legacy RPCs: revoke from everyone, then prove no direct/inherited path.
    for v_sig in
        select p.oid::regprocedure::text
          from pg_proc p
          join pg_namespace n on n.oid = p.pronamespace
         where n.nspname = 'public'
           and p.proname in ('save_gameweek_fixtures','confirm_gameweek_results')
           and p.prokind = 'f'
    loop
        execute format('revoke all on function %s from public, anon, authenticated, service_role', v_sig);

        if exists (
            select 1 from pg_proc p
            cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
            where p.oid = v_sig::regprocedure
              and a.grantee = 0 and a.privilege_type = 'EXECUTE'
        ) then
            raise exception 'ACL_FAIL_PUBLIC_LEGACY_EXECUTE: %', v_sig;
        end if;

        foreach v_role in array array['anon','authenticated','service_role'] loop
            if has_function_privilege(v_role, v_sig, 'EXECUTE') then
                raise exception 'ACL_FAIL_ROLE_LEGACY_EXECUTE: % %', v_role, v_sig;
            end if;
            if exists (
                select 1 from pg_proc p
                cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
                join pg_roles grantee_role on grantee_role.oid = a.grantee
                join pg_roles target_role on target_role.rolname = v_role
                where p.oid = v_sig::regprocedure
                  and a.grantee <> 0
                  and a.privilege_type = 'EXECUTE'
                  and pg_temp._v414_has_role_path(target_role.oid, grantee_role.oid)
            ) then
                raise exception 'ACL_FAIL_INHERITED_OR_SET_LEGACY_EXECUTE: % %', v_role, v_sig;
            end if;
        end loop;
    end loop;

    -- 5b. Required RPCs: revoke all overloads from every client role, then grant
    --     EXECUTE only to service_role. The exact apply signature is mandatory.
    for v_sig in
        select p.oid::regprocedure::text
          from pg_proc p
          join pg_namespace n on n.oid = p.pronamespace
         where n.nspname = 'public'
           and p.proname in ('apply_gameweek','create_gameweek_preview_token')
           and p.prokind = 'f'
    loop
        execute format('revoke all on function %s from public, anon, authenticated, service_role', v_sig);
    end loop;

    for v_sig in
        select p.oid::regprocedure::text
          from pg_proc p
          join pg_namespace n on n.oid = p.pronamespace
         where n.nspname = 'public'
           and p.proname = 'create_gameweek_preview_token'
           and p.prokind = 'f'
    loop
        execute format('grant execute on function %s to service_role', v_sig);
        v_required_count := v_required_count + 1;
    end loop;

    if to_regprocedure('public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)') is null then
        raise exception 'ACL_FAIL_REQUIRED_APPLY_GAMEWEEK_MISSING';
    end if;
    execute format(
        'grant execute on function %s to service_role',
        'public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)'
    );
    v_required_count := v_required_count + 1;

    if v_required_count < 2 then
        raise exception 'ACL_FAIL_REQUIRED_RPC_COUNT: expected at least 2 required overloads, found %', v_required_count;
    end if;

    -- 5c. Required RPC assertions: service_role allowed; clients denied.
    if not has_function_privilege('service_role',
        'public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)',
        'EXECUTE') then
        raise exception 'ACL_FAIL_REQUIRED_APPLY_GAMEWEEK_EXECUTE';
    end if;

    for v_sig in
        select p.oid::regprocedure::text
          from pg_proc p
          join pg_namespace n on n.oid = p.pronamespace
         where n.nspname = 'public'
           and p.proname = 'create_gameweek_preview_token'
           and p.prokind = 'f'
    loop
        if not has_function_privilege('service_role', v_sig, 'EXECUTE') then
            raise exception 'ACL_FAIL_REQUIRED_PREVIEW_TOKEN_EXECUTE: %', v_sig;
        end if;
    end loop;

    foreach v_role in array array['anon','authenticated'] loop
        if has_function_privilege(v_role,
            'public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)',
            'EXECUTE') then
            raise exception 'ACL_FAIL_REQUIRED_APPLY_CLIENT_EXECUTE: %', v_role;
        end if;
        if exists (
            select 1 from pg_proc p
            cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
            join pg_roles grantee_role on grantee_role.oid = a.grantee
            join pg_roles target_role on target_role.rolname = v_role
            where p.oid = to_regprocedure('public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)')
              and a.grantee <> 0
              and a.privilege_type = 'EXECUTE'
              and pg_temp._v414_has_role_path(target_role.oid, grantee_role.oid)
        ) then
            raise exception 'ACL_FAIL_REQUIRED_APPLY_INHERITED_EXECUTE: %', v_role;
        end if;
    end loop;

    foreach v_role in array array['anon','authenticated'] loop
        if exists (
            select 1 from pg_proc p
            cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
            join pg_roles grantee_role on grantee_role.oid = a.grantee
            join pg_roles target_role on target_role.rolname = v_role
            where p.oid = to_regprocedure('public.create_gameweek_preview_token(jsonb)')
              and a.grantee <> 0
              and a.privilege_type = 'EXECUTE'
              and pg_temp._v414_has_role_path(target_role.oid, grantee_role.oid)
        ) then
            raise exception 'ACL_FAIL_REQUIRED_PREVIEW_INHERITED_EXECUTE: %', v_role;
        end if;
    end loop;

    if exists (
        select 1 from pg_proc p
        cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
        where p.oid in (
                to_regprocedure('public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)'),
                to_regprocedure('public.create_gameweek_preview_token(jsonb)')
            )
          and a.grantee = 0
          and a.privilege_type = 'EXECUTE'
    ) then
        raise exception 'ACL_FAIL_PUBLIC_REQUIRED_RPC_EXECUTE';
    end if;

    if not has_schema_privilege('service_role', 'public', 'USAGE') then
        raise exception 'ACL_FAIL_REQUIRED_SERVICE_SCHEMA_USAGE';
    end if;
end
$$;


-- =============================================================================
-- SECTION 5d — assert_gameweek_hold_passed ACL ENFORCEMENT
-- This SECURITY DEFINER helper is invoked by service_role workflows. It must be
-- EXECUTE-able by service_role and denied to PUBLIC and the client roles, with
-- no inherited/SET-ROLE path back in. (Previously unasserted.)
-- =============================================================================
do $$
declare
    v_sig text := 'public.assert_gameweek_hold_passed(bigint)';
    v_role text;
begin
    if to_regprocedure(v_sig) is null then
        raise exception 'ACL_FAIL_HOLD_FN_MISSING: %', v_sig;
    end if;

    if not has_function_privilege('service_role', v_sig, 'EXECUTE') then
        raise exception 'ACL_FAIL_HOLD_SERVICE_EXECUTE: service_role missing EXECUTE on %', v_sig;
    end if;

    foreach v_role in array array['anon','authenticated'] loop
        if has_function_privilege(v_role, v_sig, 'EXECUTE') then
            raise exception 'ACL_FAIL_HOLD_CLIENT_EXECUTE: % has EXECUTE on %', v_role, v_sig;
        end if;
        if exists (
            select 1 from pg_proc p
            cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
            join pg_roles grantee_role on grantee_role.oid = a.grantee
            join pg_roles target_role on target_role.rolname = v_role
            where p.oid = to_regprocedure(v_sig)
              and a.grantee <> 0
              and a.privilege_type = 'EXECUTE'
              and pg_temp._v414_has_role_path(target_role.oid, grantee_role.oid)
        ) then
            raise exception 'ACL_FAIL_HOLD_INHERITED_EXECUTE: % has inherited EXECUTE on %', v_role, v_sig;
        end if;
    end loop;

    if exists (
        select 1 from pg_proc p
        cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
        where p.oid = to_regprocedure(v_sig)
          and a.grantee = 0
          and a.privilege_type = 'EXECUTE'
    ) then
        raise exception 'ACL_FAIL_HOLD_PUBLIC_EXECUTE: PUBLIC has EXECUTE on %', v_sig;
    end if;
end
$$;


-- =============================================================================
-- SECTION 6 — SECURITY DEFINER INVENTORY + OWNER CHECKS
-- Scope: ALL non-system schemas (pg_catalog, pg_toast*, pg_temp* and
-- information_schema are excluded via `nspname !~ '^pg_' and nspname <> ...`).
-- Allowlist is EXACT regprocedure signatures, not bare pronames, so an
-- unexpected overload fails closed. The five known v4.1.1 definers are:
--   * public.apply_gameweek(...)            — active required RPC (DEFINER kept)
--   * public.create_gameweek_preview_token  — active required RPC (DEFINER kept)
--   * public.assert_gameweek_hold_passed    — active helper (DEFINER kept)
--   * public.confirm_gameweek_results       — LEGACY (DEFINER kept, exact-sig)
--   * public.save_gameweek_fixtures         — LEGACY (DEFINER kept, exact-sig)
-- The two legacy definers are NOT converted to SECURITY INVOKER: the v4.1.4
-- rollback restores ACLs only (not prosecdef), so a definer->invoker change
-- would be irreversible by this rollback. They are instead exact-signature
-- allowlisted AND fully EXECUTE-revoked (Section 5a), with a non-client owner.
-- extensions.digest(text,text) is reviewed separately (Section 6b/6d); it is
-- not a definer and is never added to this allowlist.
-- =============================================================================
do $$
declare
    v_unexpected text;
    v_platform text;
    v_manual text;
    v_platform_count integer := 0;
    v_manual_count integer := 0;
    v_definer_count integer := 0;
    v_bad_owner text;
    -- C2 FIX: allowlist by function OID (search_path-independent). to_regprocedure
    -- with a schema-qualified literal resolves the exact overload regardless of the
    -- session search_path; comparing OIDs avoids regprocedure::text qualification
    -- differences. NULLs (missing functions) are filtered so the array has no NULLs.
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

-- Any SECURITY DEFINER function in any non-system schema is classified as:
    --   * known v4.1.1 workflow definer (exact OID allowlist)
    --   * Supabase platform definer (pgbouncer/storage/vault)
    --   * manual-review app definer (public.is_site_admin only)
    -- Anything else fails closed.
    select count(*),
           string_agg(p.oid::regprocedure::text, ', ' order by p.oid::regprocedure::text)
      into v_definer_count, v_unexpected
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname !~ '^pg_'
       and n.nspname <> 'information_schema'
       and p.prokind = 'f'
       and p.prosecdef
       and p.oid <> all (v_known)
       and n.nspname not in ('pgbouncer','storage','vault')
       and p.oid <> to_regprocedure('public.is_site_admin()');

    if v_unexpected is not null then
        raise exception 'ACL_FAIL_UNEXPECTED_SECURITY_DEFINER: %', v_unexpected;
    end if;

    -- Supabase platform definers are expected and counted separately.
    select count(*), string_agg(p.oid::regprocedure::text, ', ' order by p.oid::regprocedure::text)
      into v_platform_count, v_platform
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname in ('pgbouncer','storage','vault')
       and p.prokind = 'f'
       and p.prosecdef;

    -- public.is_site_admin() is app-created and remains under manual security review.
    select count(*), string_agg(p.oid::regprocedure::text, ', ' order by p.oid::regprocedure::text)
      into v_manual_count, v_manual
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and p.oid = to_regprocedure('public.is_site_admin()')
       and p.prosecdef;

    if v_manual_count > 0
       and coalesce(current_setting('app.allow_v414_manual_definers', true), 'false') <> 'true' then
        raise exception 'ACL_FAIL_MANUAL_DEFENDER_REVIEW_REQUIRED: % (set app.allow_v414_manual_definers=true only after security review)',
            v_manual;
    end if;

    -- All five known definers must be present (exact overloads).
    select count(*) into v_definer_count
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname !~ '^pg_'
       and n.nspname <> 'information_schema'
       and p.prokind = 'f'
       and p.prosecdef
       and p.oid = any (v_known);

    if v_definer_count <> 5 then
        raise exception 'ACL_FAIL_SECURITY_DEFINER_INVENTORY: expected 5 known definers, found %', v_definer_count;
    end if;

    -- No known definer may be owned by a client role (privilege-escalation guard).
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
        raise exception 'ACL_FAIL_SECURITY_DEFINER_CLIENT_OWNER: %', v_bad_owner;
    end if;

    raise notice 'ACL SECURITY DEFINER INVENTORY: % known definer(s), % platform definer(s), % manual-review definer(s); no unknown definers; no client-role owners.',
        v_definer_count, v_platform_count, v_manual_count;
end
$$;


-- 6b. SECURITY DEFINER owner of apply_gameweek must retain the exact DML on the
--     apply_gameweek target tables AND USAGE/UPDATE on every identity sequence
--     actually used by apply_gameweek.
do $$
declare
    v_owner oid;
    v_seq regclass;
    v_tbl text;
    v_cnt integer;
    v_owner_count integer := 0;
begin
    for v_owner in
        select distinct p.proowner
        from pg_proc p
        join pg_namespace n on n.oid = p.pronamespace
        where p.proname = 'apply_gameweek'
          and n.nspname = 'public'
          and p.prosecdef
    loop
        v_owner_count := v_owner_count + 1;

        if not has_schema_privilege(v_owner, 'public', 'USAGE') then
            raise exception 'ACL_FAIL: apply_gameweek owner % missing USAGE on schema public',
                v_owner::regrole;
        end if;
        if not has_schema_privilege(v_owner, 'extensions', 'USAGE') then
            raise exception 'ACL_FAIL: apply_gameweek owner % missing USAGE on schema extensions',
                v_owner::regrole;
        end if;

        if not has_table_privilege(v_owner, 'public.players', 'UPDATE') then
            raise exception 'ACL_FAIL: apply_gameweek owner % missing UPDATE on public.players',
                v_owner::regrole;
        end if;
        if not has_table_privilege(v_owner, 'public.gameweeks', 'INSERT') then
            raise exception 'ACL_FAIL: apply_gameweek owner % missing INSERT on public.gameweeks',
                v_owner::regrole;
        end if;
        if not has_table_privilege(v_owner, 'public.gameweeks', 'UPDATE') then
            raise exception 'ACL_FAIL: apply_gameweek owner % missing UPDATE on public.gameweeks',
                v_owner::regrole;
        end if;
        if not has_table_privilege(v_owner, 'public.matches', 'INSERT') then
            raise exception 'ACL_FAIL: apply_gameweek owner % missing INSERT on public.matches',
                v_owner::regrole;
        end if;
        if not has_table_privilege(v_owner, 'public.matches', 'UPDATE') then
            raise exception 'ACL_FAIL: apply_gameweek owner % missing UPDATE on public.matches',
                v_owner::regrole;
        end if;
        if not has_table_privilege(v_owner, 'public.gameweek_byes', 'INSERT') then
            raise exception 'ACL_FAIL: apply_gameweek owner % missing INSERT on public.gameweek_byes',
                v_owner::regrole;
        end if;
        if not has_table_privilege(v_owner, 'public.player_gameweek_history', 'INSERT') then
            raise exception 'ACL_FAIL: apply_gameweek owner % missing INSERT on public.player_gameweek_history',
                v_owner::regrole;
        end if;

        if not has_table_privilege(v_owner, 'public.players', 'SELECT') then
            raise exception 'ACL_FAIL: apply_gameweek owner % missing SELECT on public.players',
                v_owner::regrole;
        end if;
        if not has_table_privilege(v_owner, 'public.gameweeks', 'SELECT') then
            raise exception 'ACL_FAIL: apply_gameweek owner % missing SELECT on public.gameweeks',
                v_owner::regrole;
        end if;
        if not has_table_privilege(v_owner, 'public.matches', 'SELECT') then
            raise exception 'ACL_FAIL: apply_gameweek owner % missing SELECT on public.matches',
                v_owner::regrole;
        end if;
        if not has_table_privilege(v_owner, 'public.gameweek_byes', 'SELECT') then
            raise exception 'ACL_FAIL: apply_gameweek owner % missing SELECT on public.gameweek_byes',
                v_owner::regrole;
        end if;

        -- LOCK TABLE is not a grantable privilege. Owner, owner membership, or
        -- superuser can lock. The helper is version compatible.
        if not (
            v_owner = (select relowner from pg_class where oid = 'public.players'::regclass)
            or pg_temp._v414_has_role_path(
                v_owner,
                (select relowner from pg_class where oid = 'public.players'::regclass))
            or (select rolsuper from pg_roles where oid = v_owner)
        ) then
            raise exception 'ACL_FAIL: apply_gameweek owner % cannot LOCK TABLE public.players',
                v_owner::regrole;
        end if;

        if to_regprocedure('extensions.digest(text,text)') is null then
            raise exception 'ACL_FAIL: extensions.digest(text,text) is missing';
        end if;
        if not has_function_privilege(v_owner, 'extensions.digest(text,text)', 'EXECUTE') then
            raise exception 'ACL_FAIL: apply_gameweek owner % missing EXECUTE on extensions.digest(text,text)',
                v_owner::regrole;
        end if;

        foreach v_tbl in array ARRAY['gameweeks','matches','gameweek_byes','player_gameweek_history'] loop
            select count(*) into v_cnt
            from pg_class c
            join pg_namespace n on n.oid = c.relnamespace
            join pg_depend d
              on d.objid = c.oid
             and d.classid = 'pg_class'::regclass
             and d.refclassid = 'pg_class'::regclass
             and d.deptype = 'i'
            where c.relkind = 'S'
              and n.nspname = 'public'
              and d.refobjid = to_regclass('public.' || v_tbl);

            if v_cnt <> 1 then
                raise exception 'ACL_FAIL: expected exactly one identity sequence for public.%, found %',
                    v_tbl, v_cnt;
            end if;

            select c.oid::regclass into v_seq
            from pg_class c
            join pg_namespace n on n.oid = c.relnamespace
            join pg_depend d
              on d.objid = c.oid
             and d.classid = 'pg_class'::regclass
             and d.refclassid = 'pg_class'::regclass
             and d.deptype = 'i'
            where c.relkind = 'S'
              and n.nspname = 'public'
              and d.refobjid = to_regclass('public.' || v_tbl);

            if not has_sequence_privilege(v_owner, v_seq, 'USAGE')
               and not has_sequence_privilege(v_owner, v_seq, 'UPDATE') then
                raise exception 'ACL_FAIL: apply_gameweek owner % has neither USAGE nor UPDATE on %',
                    v_owner::regrole, v_seq;
            end if;
        end loop;
    end loop;

    if v_owner_count = 0 then
        raise exception 'ACL_FAIL: no SECURITY DEFINER apply_gameweek overload exists';
    end if;
end
$$;


-- 6c. RLS must not block the SECURITY DEFINER owners of apply_gameweek.
-- Safe policy-role identity and explicit permissive-expression allowlist.
do $$
declare
    v_owner oid;
    v_tbl text;
    v_rel regclass;
    v_rls boolean;
    v_force boolean;
    v_table_owner oid;
    v_owner_bypass boolean;
    v_cmds text[];
    v_cmd text;
    v_policy_ok boolean;
    v_restrict_block boolean;
    v_owner_count integer := 0;
begin
    for v_owner in
        select distinct p.proowner
        from pg_proc p
        join pg_namespace n on n.oid = p.pronamespace
        where p.proname = 'apply_gameweek'
          and n.nspname = 'public'
          and p.prosecdef
    loop
        v_owner_count := v_owner_count + 1;

        foreach v_tbl in array ARRAY['players','gameweeks','matches','gameweek_byes','player_gameweek_history'] loop
            v_rel := to_regclass('public.' || v_tbl);
            select relrowsecurity, relforcerowsecurity, relowner
              into v_rls, v_force, v_table_owner
              from pg_class where oid = v_rel;

            if v_tbl = 'players' then
                v_cmds := array['UPDATE','SELECT'];
            elsif v_tbl in ('gameweeks','matches') then
                v_cmds := array['INSERT','UPDATE','SELECT'];
            elsif v_tbl = 'gameweek_byes' then
                v_cmds := array['INSERT','SELECT'];
            else
                v_cmds := array['INSERT'];
            end if;

            if not v_rls then
                if v_tbl <> 'player_gameweek_history'
                   and not has_table_privilege(v_owner, v_rel, 'SELECT') then
                    raise exception 'ACL_FAIL_NO_RLS_SELECT_MISSING: owner % cannot SELECT public.%',
                        v_owner::regrole, v_tbl;
                end if;
                continue;
            end if;

            -- Superuser and BYPASSRLS always bypass RLS.
            v_owner_bypass := exists (
                select 1 from pg_roles r
                 where r.oid = v_owner and (r.rolbypassrls or r.rolsuper)
            );
            if v_owner_bypass then
                continue;
            end if;

            -- Owner bypasses RLS only when FORCE RLS is off.
            if v_owner = v_table_owner and not v_force then
                continue;
            end if;

            foreach v_cmd in array v_cmds loop
                v_policy_ok := exists (
                    select 1
                      from pg_policy pol
                     where pol.polrelid = v_rel
                       and pol.polpermissive
                       and pg_temp._v414_policy_applies(pol.polroles, v_owner)
                       and (
                            (v_cmd = 'INSERT' and pol.polcmd in ('a','*')
                             and pg_temp._v414_expr_permissive(
                                 pg_get_expr(COALESCE(pol.polwithcheck, pol.polqual), pol.polrelid)))
                            or (v_cmd = 'UPDATE' and pol.polcmd in ('w','*')
                             and pg_temp._v414_expr_permissive(pg_get_expr(pol.polqual, pol.polrelid))
                             and pg_temp._v414_expr_permissive(
                                 pg_get_expr(COALESCE(pol.polwithcheck, pol.polqual), pol.polrelid)))
                            or (v_cmd = 'SELECT' and pol.polcmd in ('r','*')
                             and pg_temp._v414_expr_permissive(pg_get_expr(pol.polqual, pol.polrelid)))
                       )
                );

                v_restrict_block := exists (
                    select 1
                      from pg_policy pol
                     where pol.polrelid = v_rel
                       and not pol.polpermissive
                       and pg_temp._v414_policy_applies(pol.polroles, v_owner)
                       and (
                            (v_cmd = 'INSERT' and pol.polcmd in ('a','*')
                             and not pg_temp._v414_expr_permissive(
                                 pg_get_expr(COALESCE(pol.polwithcheck, pol.polqual), pol.polrelid)))
                            or (v_cmd = 'UPDATE' and pol.polcmd in ('w','*')
                             and not (
                                 pg_temp._v414_expr_permissive(pg_get_expr(pol.polqual, pol.polrelid))
                                 and pg_temp._v414_expr_permissive(
                                     pg_get_expr(COALESCE(pol.polwithcheck, pol.polqual), pol.polrelid))))
                            or (v_cmd = 'SELECT' and pol.polcmd in ('r','*')
                             and not pg_temp._v414_expr_permissive(pg_get_expr(pol.polqual, pol.polrelid)))
                       )
                );

                if not v_policy_ok or v_restrict_block then
                    raise exception 'ACL_FAIL_RLS_NO_WRITE: owner % cannot prove % on public.% (RLS on, no bypass, permissive grant missing or restrictive policy blocks)',
                        v_owner::regrole, v_cmd, v_tbl;
                end if;
            end loop;
        end loop;
    end loop;

    if v_owner_count = 0 then
        raise exception 'ACL_FAIL: no SECURITY DEFINER apply_gameweek overload exists';
    end if;
end
$$;


-- 6d. create_gameweek_preview_token overloads: existence, service_role EXECUTE,
--     at least one SECURITY DEFINER overload, and owner-specific digest grants.
do $$
declare
    v_fn record;
    v_count integer := 0;
    v_definer_count integer := 0;
    v_missing text := '';
    v_digest_missing text := '';
    v_schema_missing text := '';
begin
    if to_regprocedure('extensions.digest(text,text)') is null then
        raise exception 'ACL_FAIL: extensions.digest(text,text) is missing (pgcrypto not installed in extensions schema)';
    end if;

    for v_fn in
        select p.oid, p.proowner, p.prosecdef, p.oid::regprocedure::text as sig
        from pg_proc p
        join pg_namespace n on n.oid = p.pronamespace
        where p.proname = 'create_gameweek_preview_token'
          and n.nspname = 'public'
          and p.prokind = 'f'
    loop
        v_count := v_count + 1;

        if not has_function_privilege('service_role', v_fn.oid, 'EXECUTE') then
            v_missing := v_missing || ' ' || v_fn.sig;
        end if;

        if v_fn.prosecdef then
            v_definer_count := v_definer_count + 1;
            if not has_function_privilege(v_fn.proowner, 'extensions.digest(text,text)', 'EXECUTE') then
                v_digest_missing := v_digest_missing || ' ' || v_fn.sig
                    || ' (owner ' || v_fn.proowner::regrole || ')';
            end if;
            if not has_schema_privilege(v_fn.proowner, 'extensions', 'USAGE') then
                v_schema_missing := v_schema_missing || ' ' || v_fn.sig
                    || ' (owner ' || v_fn.proowner::regrole || ')';
            end if;
        end if;
    end loop;

    if v_count = 0 then
        raise exception 'ACL_FAIL: no create_gameweek_preview_token overload exists';
    end if;
    if v_definer_count = 0 then
        raise exception 'ACL_FAIL: no SECURITY DEFINER create_gameweek_preview_token overload exists';
    end if;
    if v_missing <> '' then
        raise exception 'ACL_FAIL: service_role missing EXECUTE on preview-token overloads:%', v_missing;
    end if;
    if v_digest_missing <> '' then
        raise exception 'ACL_FAIL: SECURITY DEFINER preview-token owner missing EXECUTE on extensions.digest(text,text):%',
            v_digest_missing;
    end if;
    if v_schema_missing <> '' then
        raise exception 'ACL_FAIL: SECURITY DEFINER preview-token owner missing USAGE on schema extensions:%',
            v_schema_missing;
    end if;
end
$$;


-- =============================================================================
-- SECTION 7 — FINAL ASSERTION SUMMARY
-- Re-checks every write/execute path is closed, SELECT is preserved, required
-- RPCs are service_role-only, and role paths use the version-compatible helper.
-- =============================================================================
do $$
declare
    v_rel regclass;
    v_role text;
    v_sig regprocedure;
    v_seq record;
begin
    foreach v_rel in array array[
        'public.players'::regclass,
        'public.gameweeks'::regclass,
        'public.matches'::regclass,
        'public.gameweek_byes'::regclass,
        'public.player_gameweek_history'::regclass
    ] loop
        if exists (
            select 1 from aclexplode(coalesce(
                (select relacl from pg_class where oid = v_rel),
                acldefault('r', (select relowner from pg_class where oid = v_rel)))) a
            where a.grantee = 0
              and a.privilege_type in ('INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER')
        ) then
            raise exception 'ACL_FINAL_FAIL_PUBLIC_TABLE_WRITE: %', v_rel;
        end if;

        foreach v_role in array array['anon','authenticated','service_role'] loop
            if has_table_privilege(v_role, v_rel, 'INSERT')
               or has_table_privilege(v_role, v_rel, 'UPDATE')
               or has_table_privilege(v_role, v_rel, 'DELETE')
               or has_table_privilege(v_role, v_rel, 'TRUNCATE')
               or has_table_privilege(v_role, v_rel, 'REFERENCES')
               or has_table_privilege(v_role, v_rel, 'TRIGGER') then
                raise exception 'ACL_FINAL_FAIL_TABLE_WRITE: % %', v_role, v_rel;
            end if;
            if not has_table_privilege(v_role, v_rel, 'SELECT') then
                raise exception 'ACL_FINAL_FAIL_SELECT_LOST: % %', v_role, v_rel;
            end if;
            if exists (
                select 1 from aclexplode(coalesce(
                    (select relacl from pg_class where oid = v_rel),
                    acldefault('r', (select relowner from pg_class where oid = v_rel)))) a
                join pg_roles grantee_role on grantee_role.oid = a.grantee
                join pg_roles target_role on target_role.rolname = v_role
                where a.grantee <> 0
                  and a.privilege_type in ('INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER')
                  and pg_temp._v414_has_role_path(target_role.oid, grantee_role.oid)
            ) then
                raise exception 'ACL_FINAL_FAIL_INHERITED_TABLE_WRITE: % %', v_role, v_rel;
            end if;
        end loop;
    end loop;

    foreach v_rel in array array[
        'public.players'::regclass,
        'public.gameweeks'::regclass,
        'public.matches'::regclass,
        'public.gameweek_byes'::regclass,
        'public.player_gameweek_history'::regclass
    ] loop
        if exists (
            select 1 from pg_attribute c
            where c.attrelid = v_rel and c.attnum > 0 and not c.attisdropped
              and c.attacl is not null
              and (select count(*)
                     from aclexplode(c.attacl) a
                    where a.grantee = 0
                      and a.privilege_type in ('INSERT','UPDATE','REFERENCES')) > 0
        ) then
            raise exception 'ACL_FINAL_FAIL_PUBLIC_COLUMN_WRITE: %', v_rel;
        end if;

        foreach v_role in array array['anon','authenticated','service_role'] loop
            if exists (
                select 1 from pg_attribute c
                where c.attrelid = v_rel and c.attnum > 0 and not c.attisdropped
                  and (
                      has_column_privilege(v_role, v_rel, c.attname, 'INSERT')
                      or has_column_privilege(v_role, v_rel, c.attname, 'UPDATE')
                      or has_column_privilege(v_role, v_rel, c.attname, 'REFERENCES')
                  )
            ) then
                raise exception 'ACL_FINAL_FAIL_COLUMN_WRITE: % %', v_role, v_rel;
            end if;
            if exists (
                select 1 from pg_attribute c
                where c.attrelid = v_rel and c.attnum > 0 and not c.attisdropped
                  and c.attacl is not null
                  and (select count(*)
                         from aclexplode(c.attacl) a
                         join pg_roles grantee_role on grantee_role.oid = a.grantee
                         join pg_roles target_role on target_role.rolname = v_role
                        where a.grantee <> 0
                          and a.privilege_type in ('INSERT','UPDATE','REFERENCES')
                          and pg_temp._v414_has_role_path(target_role.oid, grantee_role.oid)) > 0
            ) then
                raise exception 'ACL_FINAL_FAIL_INHERITED_COLUMN_WRITE: % %', v_role, v_rel;
            end if;
        end loop;
    end loop;

    for v_seq in
        select distinct s.oid, s.relname, n.nspname
          from pg_class s
          join pg_namespace n on n.oid = s.relnamespace
          join pg_depend d on d.objid = s.oid and d.classid = 'pg_class'::regclass and d.refclassid = 'pg_class'::regclass
         where s.relkind = 'S'
           and d.deptype = 'i'
           and d.refobjid in (
               'public.players'::regclass,
               'public.gameweeks'::regclass,
               'public.matches'::regclass,
               'public.gameweek_byes'::regclass,
               'public.player_gameweek_history'::regclass
           )
    loop
        if exists (
            select 1 from aclexplode(coalesce(
                (select relacl from pg_class where oid = v_seq.oid),
                acldefault('S', (select relowner from pg_class where oid = v_seq.oid)))) a
            where a.grantee = 0
              and a.privilege_type in ('USAGE','SELECT','UPDATE')
        ) then
            raise exception 'ACL_FINAL_FAIL_PUBLIC_SEQUENCE: %.%', v_seq.nspname, v_seq.relname;
        end if;
        foreach v_role in array array['anon','authenticated','service_role'] loop
            if has_sequence_privilege(v_role, v_seq.oid, 'USAGE')
               or has_sequence_privilege(v_role, v_seq.oid, 'SELECT')
               or has_sequence_privilege(v_role, v_seq.oid, 'UPDATE') then
                raise exception 'ACL_FINAL_FAIL_SEQUENCE: % %.%', v_role, v_seq.nspname, v_seq.relname;
            end if;
            if exists (
                select 1 from aclexplode(coalesce(
                    (select relacl from pg_class where oid = v_seq.oid),
                    acldefault('S', (select relowner from pg_class where oid = v_seq.oid)))) a
                join pg_roles grantee_role on grantee_role.oid = a.grantee
                join pg_roles target_role on target_role.rolname = v_role
                where a.grantee <> 0
                  and a.privilege_type in ('USAGE','SELECT','UPDATE')
                  and pg_temp._v414_has_role_path(target_role.oid, grantee_role.oid)
            ) then
                raise exception 'ACL_FINAL_FAIL_INHERITED_SEQUENCE: % %.%', v_role, v_seq.nspname, v_seq.relname;
            end if;
        end loop;
    end loop;

    -- Legacy RPC final check.
    for v_sig in
        select p.oid::regprocedure
          from pg_proc p
          join pg_namespace n on n.oid = p.pronamespace
         where n.nspname = 'public'
           and p.proname in ('save_gameweek_fixtures','confirm_gameweek_results')
           and p.prokind = 'f'
    loop
        if exists (
            select 1 from pg_proc p
            cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
            where p.oid = v_sig::regprocedure
              and a.grantee = 0 and a.privilege_type = 'EXECUTE'
        ) then
            raise exception 'ACL_FINAL_FAIL_PUBLIC_LEGACY_EXECUTE: %', v_sig;
        end if;
        if has_function_privilege('anon', v_sig, 'EXECUTE')
           or has_function_privilege('authenticated', v_sig, 'EXECUTE')
           or has_function_privilege('service_role', v_sig, 'EXECUTE') then
            raise exception 'ACL_FINAL_FAIL_LEGACY_EXECUTE: %', v_sig;
        end if;
        foreach v_role in array array['anon','authenticated','service_role'] loop
            if exists (
                select 1 from pg_proc p
                cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
                join pg_roles grantee_role on grantee_role.oid = a.grantee
                join pg_roles target_role on target_role.rolname = v_role
                where p.oid = v_sig::regprocedure
                  and a.grantee <> 0
                  and a.privilege_type = 'EXECUTE'
                  and pg_temp._v414_has_role_path(target_role.oid, grantee_role.oid)
            ) then
                raise exception 'ACL_FINAL_FAIL_INHERITED_LEGACY_EXECUTE: % %', v_role, v_sig;
            end if;
        end loop;
    end loop;

    -- Required RPC final check: service_role only, no PUBLIC/client path.
    if not has_function_privilege('service_role',
        'public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)',
        'EXECUTE') then
        raise exception 'ACL_FINAL_FAIL_REQUIRED_APPLY_EXECUTE';
    end if;
    foreach v_role in array array['anon','authenticated'] loop
        if has_function_privilege(v_role,
            'public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)',
            'EXECUTE') then
            raise exception 'ACL_FINAL_FAIL_REQUIRED_APPLY_CLIENT_EXECUTE: %', v_role;
        end if;
    end loop;
    if exists (
        select 1 from pg_proc p
        cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
        where p.oid = to_regprocedure('public.create_gameweek_preview_token(jsonb)')
          and a.grantee = 0
          and a.privilege_type = 'EXECUTE'
    ) then
        raise exception 'ACL_FINAL_FAIL_PUBLIC_REQUIRED_PREVIEW_EXECUTE';
    end if;
end
$$;

-- ACL lockdown complete: writes revoked (PUBLIC/anon/authenticated/service_role),
-- SELECT preserved, required RPCs service_role-only, legacy RPCs denied,
-- SECURITY DEFINER inventory closed, and v4.1.4 snapshot prerequisite verified.

commit;