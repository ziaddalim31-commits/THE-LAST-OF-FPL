-- =============================================================================
-- THE LAST OF FPL — AUTONOMOUS MODE V2 — ACL/RLS Lockdown (DRAFT v4.1.4 — NOT EXECUTED)
-- File: player_gameweek_history.migration.v4.1.4-acl.draft.sql
-- -----------------------------------------------------------------------------
-- STATUS: DESIGN / DRAFT ONLY. Do NOT execute. Do NOT apply to any database.
-- Purpose: enforce table/column/sequence/function ACL lockdown so that ONLY the
--          SECURITY DEFINER workflow (apply_gameweek, create_gameweek_preview_token)
--          can write, and the legacy RPCs cannot be called by anyone.
--
-- v4.1.4 CHANGES (review draft; v4.1.2 and v4.1.3 are untouched):
--   * 6b: assert the apply_gameweek owner has USAGE on schema public (all
--     schema-qualified table reads/writes/LOCK) AND on schema extensions
--     (extensions.digest(text,text)).
--   * 6d: assert the create_gameweek_preview_token owner has USAGE on schema
--     extensions (extensions.digest(text,text)).
--   * These are effective-privilege checks (has_schema_privilege), so PUBLIC
--     or role membership can satisfy them; that is correct because those are
--     real effective paths. The local test grants directly to the role and
--     revokes PUBLIC to prove the role path.
--   * Fail-closed behavior is preserved; unprovable conditions raise.
--
-- v4.1.3 CHANGES (inherited):
--   * 6a: service_role USAGE on schema public.
--   * 6b: SELECT on read tables, LOCK TABLE via ownership/membership, digest EXECUTE.
--   * 6c: SELECT is still proven when RLS is disabled.
--
-- This migration is ADDITIVE and does NOT change tournament rules or result logic.
-- It only revokes write privileges and asserts the lockdown. SELECT is preserved.
--
-- TARGET TABLES (5):
--   public.players, public.gameweeks, public.matches,
--   public.gameweek_byes, public.player_gameweek_history
--
-- ROLES LOCKED OUT OF WRITES: PUBLIC, anon, authenticated, service_role
-- ROLES ALLOWED TO KEEP:      SELECT (all), EXECUTE on apply_gameweek /
--                             create_gameweek_preview_token (service_role only)
-- =============================================================================


-- =============================================================================
-- SECTION 0 — PREFLIGHT (read-only; refuses unexpected target)
-- =============================================================================
begin;

-- Environment gate is explicit and fail-closed:
--   * app.acl_expected_env must be set (unset/empty => refuse).
--   * Only 'local_test' is accepted; every other value (including any
--     production marker) is refused so production can never run by accident.
--   * In local_test the exact local coordinates are enforced.
-- Set it before running:  set_config('app.acl_expected_env','local_test',false);
do $$
declare
    v_env text := current_setting('app.acl_expected_env', true);
begin
    if v_env is null or v_env = '' then
        raise exception 'ACL_REFUSE: app.acl_expected_env is not set (fail closed). Set to local_test for the local fpl_test instance.';
    end if;
    if v_env <> 'local_test' then
        raise exception 'ACL_REFUSE: environment "%" is not supported. This migration runs only in local_test.', v_env;
    end if;
    if current_database() IS DISTINCT FROM 'fpl_test'
       or inet_server_addr() IS DISTINCT FROM inet '127.0.0.1'
       or inet_server_port() IS DISTINCT FROM 5433 then
        raise exception 'ACL_REFUSE: local_test requires fpl_test @ 127.0.0.1:5433 (found % @ %:%)',
            current_database(), inet_server_addr(), inet_server_port();
    end if;

    if to_regclass('public.players') is null then raise exception 'ACL_PREFLIGHT_MISSING_TABLE: public.players'; end if;
    if to_regclass('public.gameweeks') is null then raise exception 'ACL_PREFLIGHT_MISSING_TABLE: public.gameweeks'; end if;
    if to_regclass('public.matches') is null then raise exception 'ACL_PREFLIGHT_MISSING_TABLE: public.matches'; end if;
    if to_regclass('public.gameweek_byes') is null then raise exception 'ACL_PREFLIGHT_MISSING_TABLE: public.gameweek_byes'; end if;
    if to_regclass('public.player_gameweek_history') is null then raise exception 'ACL_PREFLIGHT_MISSING_TABLE: public.player_gameweek_history'; end if;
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
        -- PUBLIC
        execute format('revoke insert, update, delete, truncate, references, trigger on %s from public', v_rel);
        -- roles
        foreach v_role in array array['anon','authenticated','service_role'] loop
            execute format('revoke insert, update, delete, truncate, references, trigger on %s from %I', v_rel, v_role);
        end loop;

        -- ASSERT: no write privilege remains for PUBLIC or the 3 roles (direct).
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

        -- ASSERT: no column write privilege remains.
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
-- Revokes USAGE/SELECT/UPDATE on sequences owned by the 5 tables.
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
-- A role granted membership (USAGE or SET) into a role holding write privileges
-- would regain write access. This section asserts no such inherited/set path
-- remains for tables, columns, OR sequences.
-- =============================================================================
do $$
declare
    v_rel regclass;
    v_role text;
    v_seq record;
begin
    -- 4a. TABLE-level inherited/set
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
                  and (pg_has_role(target_role.oid, grantee_role.oid, 'USAGE')
                       or pg_has_role(target_role.oid, grantee_role.oid, 'SET'))
            ) then
                raise exception 'ACL_FAIL_INHERITED_OR_SET_TABLE_WRITE: % %', v_role, v_rel;
            end if;
        end loop;
    end loop;

    -- 4b. COLUMN-level inherited/set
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
                          and (pg_has_role(target_role.oid, grantee_role.oid, 'USAGE')
                               or pg_has_role(target_role.oid, grantee_role.oid, 'SET'))) > 0
            ) then
                raise exception 'ACL_FAIL_INHERITED_OR_SET_COLUMN_WRITE: % %', v_role, v_rel;
            end if;
        end loop;
    end loop;

    -- 4c. SEQUENCE-level inherited/set
    for v_seq in
        select distinct s.oid, s.relname, n.nspname
          from pg_class s
          join pg_namespace n on n.oid = s.relnamespace
          join pg_depend d on d.objid = s.oid and d.classid = 'pg_class'::regclass and d.refclassid = 'pg_class'::regclass
         where s.relkind = 'S'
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
                  and (pg_has_role(target_role.oid, grantee_role.oid, 'USAGE')
                       or pg_has_role(target_role.oid, grantee_role.oid, 'SET'))
            ) then
                raise exception 'ACL_FAIL_INHERITED_OR_SET_SEQUENCE: % %.%', v_role, v_seq.nspname, v_seq.relname;
            end if;
        end loop;
    end loop;
end
$$;


-- =============================================================================
-- SECTION 5 — LEGACY RPC EXECUTE REVOKE (all overloads, PUBLIC + inherited)
-- save_gameweek_fixtures(bigint,jsonb,bigint)
-- confirm_gameweek_results(bigint,jsonb,jsonb)
-- Also blocks re-opening the old write path via chapter_rematch_policy.sql.
-- =============================================================================
do $$
declare
    v_sig text;
    v_role text;
begin
    for v_sig in
        select p.oid::regprocedure::text
          from pg_proc p
          join pg_namespace n on n.oid = p.pronamespace
         where n.nspname = 'public'
           and p.proname in ('save_gameweek_fixtures','confirm_gameweek_results')
           and p.prokind = 'f'
    loop
        execute format('revoke all on function %s from public, anon, authenticated, service_role', v_sig);

        -- 5a. PUBLIC EXECUTE
        if exists (
            select 1 from pg_proc p
            cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
            where p.oid = v_sig::regprocedure
              and a.grantee = 0 and a.privilege_type = 'EXECUTE'
        ) then
            raise exception 'ACL_FAIL_PUBLIC_LEGACY_EXECUTE: %', v_sig;
        end if;

        -- 5b. direct role EXECUTE
        foreach v_role in array array['anon','authenticated','service_role'] loop
            if has_function_privilege(v_role, v_sig, 'EXECUTE') then
                raise exception 'ACL_FAIL_ROLE_LEGACY_EXECUTE: % %', v_role, v_sig;
            end if;
        end loop;

        -- 5c. inherited/set EXECUTE
        foreach v_role in array array['anon','authenticated','service_role'] loop
            if exists (
                select 1 from pg_proc p
                cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
                join pg_roles grantee_role on grantee_role.oid = a.grantee
                join pg_roles target_role on target_role.rolname = v_role
                where p.oid = v_sig::regprocedure
                  and a.grantee <> 0
                  and a.privilege_type = 'EXECUTE'
                  and (pg_has_role(target_role.oid, grantee_role.oid, 'USAGE')
                       or pg_has_role(target_role.oid, grantee_role.oid, 'SET'))
            ) then
                raise exception 'ACL_FAIL_INHERITED_OR_SET_LEGACY_EXECUTE: % %', v_role, v_sig;
            end if;
        end loop;
    end loop;
end
$$;


-- =============================================================================
-- SECTION 6 — PRESERVE REQUIRED SERVICE RPCs + SECURITY DEFINER OWNER CHECK
-- apply_gameweek(...) and create_gameweek_preview_token(jsonb) MUST remain
-- executable by service_role. Additionally, the SECURITY DEFINER owner of each
-- function MUST actually be able to write the 5 tables after the lockdown
-- (ownership + RLS + FORCE RLS verified). Otherwise the workflow is broken.
-- =============================================================================

-- 6a. service_role EXECUTE on both required RPCs.
do $$
declare
    v_fn record;
    v_rel regclass;
    v_owner oid;
begin
    if not has_function_privilege('service_role',
        'public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)',
        'EXECUTE') then
        raise exception 'ACL_FAIL_REQUIRED_APPLY_GAMEWEEK_EXECUTE';
    end if;
    if not has_function_privilege('service_role',
        'public.create_gameweek_preview_token(jsonb)',
        'EXECUTE') then
        raise exception 'ACL_FAIL_REQUIRED_PREVIEW_TOKEN_EXECUTE';
    end if;
    if not has_schema_privilege('service_role', 'public', 'USAGE') then
        raise exception 'ACL_FAIL_REQUIRED_SERVICE_SCHEMA_USAGE';
    end if;
end
$$;


-- 6b. SECURITY DEFINER owner of apply_gameweek must retain the exact DML on the
--     apply_gameweek target tables AND USAGE/UPDATE on every identity sequence
--     actually used by apply_gameweek. Fail if no SECURITY DEFINER overload
--     exists, if any expected table DML is missing, or if an owner has BOTH
--     sequence privileges absent on a used sequence.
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

        -- Schema USAGE required by apply_gameweek:
        --   public    : every public.* table read/written/locked by the body.
        --   extensions: extensions.digest(text,text) for the preview token.
        -- has_schema_privilege() is an effective check (PUBLIC/membership count),
        -- which is correct; the local test grants directly and revokes PUBLIC.
        if not has_schema_privilege(v_owner, 'public', 'USAGE') then
            raise exception 'ACL_FAIL: apply_gameweek owner % missing USAGE on schema public',
                v_owner::regrole;
        end if;
        if not has_schema_privilege(v_owner, 'extensions', 'USAGE') then
            raise exception 'ACL_FAIL: apply_gameweek owner % missing USAGE on schema extensions',
                v_owner::regrole;
        end if;

        -- Per-table DML owner privilege checks.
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

        -- SELECT checks for every table apply_gameweek reads. This includes the
        -- SELECT ... FOR UPDATE reads on public.players. player_gameweek_history
        -- is INSERT-only and is never read by apply_gameweek.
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

        -- LOCK TABLE public.players. PostgreSQL has NO grantable LOCK privilege
        -- (it is not a has_table_privilege() privilege type). The table owner can
        -- lock; a member of the owner role with INHERIT can; a superuser can.
        if not (
            v_owner = (select relowner from pg_class where oid = 'public.players'::regclass)
            or pg_has_role(v_owner,
                (select relowner from pg_class where oid = 'public.players'::regclass),
                'USAGE')
            or (select rolsuper from pg_roles where oid = v_owner)
        ) then
            raise exception 'ACL_FAIL: apply_gameweek owner % cannot LOCK TABLE public.players',
                v_owner::regrole;
        end if;

        -- apply_gameweek calls extensions.digest(text,text) for the preview token.
        if to_regprocedure('extensions.digest(text,text)') is null then
            raise exception 'ACL_FAIL: extensions.digest(text,text) is missing';
        end if;
        if not has_function_privilege(v_owner, 'extensions.digest(text,text)', 'EXECUTE') then
            raise exception 'ACL_FAIL: apply_gameweek owner % missing EXECUTE on extensions.digest(text,text)',
                v_owner::regrole;
        end if;

        -- Identity sequence checks for the four INSERT targets.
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
-- Scope: ONLY definer owners of apply_gameweek.
-- For each target table, the required commands are (write + read visibility):
--   players: UPDATE, SELECT
--   gameweeks: INSERT, UPDATE, SELECT
--   matches: INSERT, UPDATE, SELECT
--   gameweek_byes: INSERT, SELECT
--   player_gameweek_history: INSERT   (INSERT-only; never read by apply_gameweek)
-- apply_gameweek's UPDATEs carry WHERE on the target table and the body issues
-- explicit reads (SELECT / FOR UPDATE); under RLS those reads are filtered by
-- SELECT policies, so SELECT visibility is required and verified here.
-- A SELECT policy is NEVER treated as write permission. A policy counts only if
-- its USING/WITH CHECK expressions are provably permissive (NULL or literal
-- true); any unprovable predicate is rejected. Write access is proven only by
-- BYPASSRLS, owner-bypass (owner + FORCE RLS off), or such a permissive policy
-- that grants the specific INSERT/UPDATE (or ALL) to the owner/PUBLIC.
-- Fails closed when write access OR required read visibility cannot be proven.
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

            -- Required commands per table.
            -- Write commands (INSERT/UPDATE) cover the DML apply_gameweek performs.
            -- SELECT is additionally required for every table the function READS
            -- (explicit SELECT / FOR UPDATE, and UPDATE ... WHERE referencing the
            -- target table): under RLS those reads are filtered by SELECT policies
            -- too. player_gameweek_history is INSERT-only in apply_gameweek, so no
            -- SELECT is required for it.
            if v_tbl = 'players' then
                v_cmds := array['UPDATE','SELECT'];
            elsif v_tbl in ('gameweeks','matches') then
                v_cmds := array['INSERT','UPDATE','SELECT'];
            elsif v_tbl = 'gameweek_byes' then
                v_cmds := array['INSERT','SELECT'];
            else
                v_cmds := array['INSERT'];
            end if;

            -- No RLS => RLS cannot block, but SELECT must still be proven
            -- (except player_gameweek_history, which is INSERT-only).
            if not v_rls then
                if v_tbl <> 'player_gameweek_history'
                   and not has_table_privilege(v_owner, v_rel, 'SELECT') then
                    raise exception 'ACL_FAIL_NO_RLS_SELECT_MISSING: owner % cannot SELECT public.%',
                        v_owner::regrole, v_tbl;
                end if;
                continue;
            end if;

            -- (b) owner has BYPASSRLS => RLS cannot block.
            v_owner_bypass := exists (
                select 1 from pg_roles r where r.oid = v_owner and r.rolbypassrls
            );
            if v_owner_bypass then
                continue;
            end if;

            -- (c) owner owns the table AND FORCE RLS is off => owner bypasses RLS.
            if v_owner = v_table_owner and not v_force then
                continue;
            end if;

            -- (d) otherwise a permissive policy must PROVE each required command,
            --     and NO restrictive policy may block it.
            -- Role-applies: PUBLIC (0 = ANY(polroles)) OR the owner is a member of
            -- a policy role (pg_has_role ... 'USAGE' covers direct OID match AND
            -- role membership, not just direct OID equality).
            -- Effective WITH CHECK: when polwithcheck IS NULL, PostgreSQL falls
            -- back to polqual (USING) for policies that inherit USING as WITH
            -- CHECK (UPDATE and ALL). A NULL polwithcheck is therefore NOT assumed
            -- TRUE; the effective expression is COALESCE(polwithcheck, polqual).
            -- Proven <=> effective expression IS NULL OR literal 'true'.
            --   * INSERT: effective WITH CHECK proven (USING unused for INSERT).
            --   * UPDATE: USING (polqual) AND effective WITH CHECK proven.
            --   * SELECT: USING (polqual) proven; SELECT is read visibility ONLY,
            --     NEVER a write permission, and restrictive SELECT policies block.
            -- Restrictive policies are ANDed: any restrictive policy that applies
            -- to the command and is NOT provably permissive blocks => fail closed.
            foreach v_cmd in array v_cmds loop
                -- Permissive grant must exist for this command.
                v_policy_ok := exists (
                    select 1
                      from pg_policy pol
                     where pol.polrelid = v_rel
                       and pol.polpermissive
                       and (
                           0 = ANY(pol.polroles)
                           or exists (
                               select 1 from unnest(pol.polroles) as role_entry(role_oid)
                               where role_oid <> 0 and pg_has_role(v_owner, role_oid, 'USAGE')
                           )
                       )
                       and (
                           (v_cmd = 'INSERT' and pol.polcmd in ('a','*')
                            and (COALESCE(pol.polwithcheck, pol.polqual) IS NULL
                                 or pg_get_expr(COALESCE(pol.polwithcheck, pol.polqual), pol.polrelid) = 'true'))
                           or (v_cmd = 'UPDATE' and pol.polcmd in ('w','*')
                            and (pol.polqual IS NULL
                                 or pg_get_expr(pol.polqual, pol.polrelid) = 'true')
                            and (COALESCE(pol.polwithcheck, pol.polqual) IS NULL
                                 or pg_get_expr(COALESCE(pol.polwithcheck, pol.polqual), pol.polrelid) = 'true'))
                           or (v_cmd = 'SELECT' and pol.polcmd in ('r','*')
                            and (pol.polqual IS NULL
                                 or pg_get_expr(pol.polqual, pol.polrelid) = 'true'))
                       )
                );

                -- No restrictive policy may block this command.
                v_restrict_block := exists (
                    select 1
                      from pg_policy pol
                     where pol.polrelid = v_rel
                       and not pol.polpermissive
                       and (
                           0 = ANY(pol.polroles)
                           or exists (
                               select 1 from unnest(pol.polroles) as role_entry(role_oid)
                               where role_oid <> 0 and pg_has_role(v_owner, role_oid, 'USAGE')
                           )
                       )
                       and (
                           (v_cmd = 'INSERT' and pol.polcmd in ('a','*')
                            and not (COALESCE(pol.polwithcheck, pol.polqual) IS NULL
                                     or pg_get_expr(COALESCE(pol.polwithcheck, pol.polqual), pol.polrelid) = 'true'))
                           or (v_cmd = 'UPDATE' and pol.polcmd in ('w','*')
                            and not (
                                (pol.polqual IS NULL
                                 or pg_get_expr(pol.polqual, pol.polrelid) = 'true')
                                and (COALESCE(pol.polwithcheck, pol.polqual) IS NULL
                                     or pg_get_expr(COALESCE(pol.polwithcheck, pol.polqual), pol.polrelid) = 'true')
                            ))
                           or (v_cmd = 'SELECT' and pol.polcmd in ('r','*')
                            and not (pol.polqual IS NULL
                                     or pg_get_expr(pol.polqual, pol.polrelid) = 'true'))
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
    -- Preflight: extensions.digest(text,text) must exist before calling
    -- has_function_privilege on it; otherwise that call raises a generic
    -- "function does not exist" error instead of a clear ACL failure.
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
-- SECTION 7 — FINAL ASSERTION SUMMARY (PUBLIC + direct + inherited; table/column/sequence)
-- Re-checks every write/execute path is closed and SELECT is preserved.
-- =============================================================================
do $$
declare
    v_rel regclass;
    v_role text;
    v_sig regprocedure;
    v_seq record;
begin
    -- 7a. TABLE: PUBLIC + direct + inherited
    foreach v_rel in array array[
        'public.players'::regclass,
        'public.gameweeks'::regclass,
        'public.matches'::regclass,
        'public.gameweek_byes'::regclass,
        'public.player_gameweek_history'::regclass
    ] loop
        -- PUBLIC write
        if exists (
            select 1 from aclexplode(coalesce(
                (select relacl from pg_class where oid = v_rel),
                acldefault('r', (select relowner from pg_class where oid = v_rel)))) a
            where a.grantee = 0
              and a.privilege_type in ('INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER')
        ) then
            raise exception 'ACL_FINAL_FAIL_PUBLIC_TABLE_WRITE: %', v_rel;
        end if;
        -- direct role write + SELECT preserved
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
            -- inherited/set table write
            if exists (
                select 1 from aclexplode(coalesce(
                    (select relacl from pg_class where oid = v_rel),
                    acldefault('r', (select relowner from pg_class where oid = v_rel)))) a
                join pg_roles grantee_role on grantee_role.oid = a.grantee
                join pg_roles target_role on target_role.rolname = v_role
                where a.grantee <> 0
                  and a.privilege_type in ('INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER')
                  and (pg_has_role(target_role.oid, grantee_role.oid, 'USAGE')
                       or pg_has_role(target_role.oid, grantee_role.oid, 'SET'))
            ) then
                raise exception 'ACL_FINAL_FAIL_INHERITED_TABLE_WRITE: % %', v_role, v_rel;
            end if;
        end loop;
    end loop;

    -- 7b. COLUMN: PUBLIC + direct + inherited/SET ROLE (INSERT/UPDATE/REFERENCES)
    foreach v_rel in array array[
        'public.players'::regclass,
        'public.gameweeks'::regclass,
        'public.matches'::regclass,
        'public.gameweek_byes'::regclass,
        'public.player_gameweek_history'::regclass
    ] loop
        -- PUBLIC column write (INSERT/UPDATE/REFERENCES)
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
        -- direct role column write (INSERT/UPDATE/REFERENCES)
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
            -- inherited/set column write (INSERT/UPDATE/REFERENCES)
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
                          and (pg_has_role(target_role.oid, grantee_role.oid, 'USAGE')
                               or pg_has_role(target_role.oid, grantee_role.oid, 'SET'))) > 0
            ) then
                raise exception 'ACL_FINAL_FAIL_INHERITED_COLUMN_WRITE: % %', v_role, v_rel;
            end if;
        end loop;
    end loop;

    -- 7c. SEQUENCE: PUBLIC + direct + inherited
    for v_seq in
        select distinct s.oid, s.relname, n.nspname
          from pg_class s
          join pg_namespace n on n.oid = s.relnamespace
          join pg_depend d on d.objid = s.oid and d.classid = 'pg_class'::regclass and d.refclassid = 'pg_class'::regclass
         where s.relkind = 'S'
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
                  and (pg_has_role(target_role.oid, grantee_role.oid, 'USAGE')
                       or pg_has_role(target_role.oid, grantee_role.oid, 'SET'))
            ) then
                raise exception 'ACL_FINAL_FAIL_INHERITED_SEQUENCE: % %.%', v_role, v_seq.nspname, v_seq.relname;
            end if;
        end loop;
    end loop;

    -- 7d. LEGACY RPC: PUBLIC + direct + inherited/SET ROLE
    for v_sig in
        select p.oid::regprocedure
          from pg_proc p
          join pg_namespace n on n.oid = p.pronamespace
         where n.nspname = 'public'
           and p.proname in ('save_gameweek_fixtures','confirm_gameweek_results')
           and p.prokind = 'f'
    loop
        -- PUBLIC EXECUTE
        if exists (
            select 1 from pg_proc p
            cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
            where p.oid = v_sig::regprocedure
              and a.grantee = 0 and a.privilege_type = 'EXECUTE'
        ) then
            raise exception 'ACL_FINAL_FAIL_PUBLIC_LEGACY_EXECUTE: %', v_sig;
        end if;
        -- direct role EXECUTE
        if has_function_privilege('anon', v_sig, 'EXECUTE')
           or has_function_privilege('authenticated', v_sig, 'EXECUTE')
           or has_function_privilege('service_role', v_sig, 'EXECUTE') then
            raise exception 'ACL_FINAL_FAIL_LEGACY_EXECUTE: %', v_sig;
        end if;
        -- inherited/set EXECUTE
        foreach v_role in array array['anon','authenticated','service_role'] loop
            if exists (
                select 1 from pg_proc p
                cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
                join pg_roles grantee_role on grantee_role.oid = a.grantee
                join pg_roles target_role on target_role.rolname = v_role
                where p.oid = v_sig::regprocedure
                  and a.grantee <> 0
                  and a.privilege_type = 'EXECUTE'
                  and (pg_has_role(target_role.oid, grantee_role.oid, 'USAGE')
                       or pg_has_role(target_role.oid, grantee_role.oid, 'SET'))
            ) then
                raise exception 'ACL_FINAL_FAIL_INHERITED_LEGACY_EXECUTE: % %', v_role, v_sig;
            end if;
        end loop;
    end loop;
end
$$;

-- ACL lockdown complete: writes revoked (PUBLIC/anon/authenticated/service_role),
-- SELECT preserved, service RPCs intact, legacy RPCs denied.

commit;