-- =============================================================================
-- THE LAST OF FPL — ACL v4.1.2 — ROLLBACK / ACL RESTORE
-- File: player_gameweek_history.migration.v4.1.2-acl.rollback.sql
-- -----------------------------------------------------------------------------
-- STATUS: PREPARATORY / DRAFT. Do NOT execute without explicit operator approval.
--         This is the standalone rollback for the v4.1.2 ACL lockdown.
--
-- PRECONDITION
--   acl_v4.1.2_snapshot.sql MUST have been run BEFORE the migration, and the
--   snapshot tables must still exist:
--       public._acl_v412_objects
--       public._acl_v412_grants
--   If they are missing, this script refuses (fail closed).
--
-- WHAT IT DOES
--   1. Reads the normalized snapshot (grantee/grantor/privilege/grantable).
--   2. Computes the live ACL for the same in-scope objects.
--   3. REVOKEs live entries that are not in the snapshot.
--   4. GRANTs snapshot entries that are not live (preserving grant option).
--   5. Verifies the live ACL now equals the snapshot exactly; raises on mismatch.
--
-- SCOPE (identical to the migration)
--   5 tables, all their columns, their identity sequences, and the overloads of
--   apply_gameweek / create_gameweek_preview_token / save_gameweek_fixtures /
--   confirm_gameweek_results.
--
-- ENVIRONMENT GATE (fail closed)
--   app.acl_expected_env must be set to 'local_test' or 'production'.
--   local_test  => fpl_test @ 127.0.0.1:5433
--   production  => app.acl_expected_db must equal current_database()
--   Unset/empty/other => refuse.
--
-- LIMITATIONS (see ACL_ROLLBACK_v4.1.2_REPORT.md)
--   * GRANTED BY requires PG16+ and a grantor that can grant (owner/superuser).
--   * Role OIDs are not portable; restore resolves roles by NAME.
--   * Role memberships (pg_auth_members) are NOT object ACLs and are not
--     restored here; the migration does not change them.
--   * Default-ACL (NULL relacl/attacl/proacl) is restored by removing all
--     explicit grants, which yields the owner default.
-- =============================================================================
\set ON_ERROR_STOP on

begin;

-- ---- Environment gate (fail closed) --------------------------------------
do $$
declare
    v_env text := current_setting('app.acl_expected_env', true);
    v_db  text := current_setting('app.acl_expected_db', true);
begin
    if v_env is null or v_env = '' then
        raise exception 'ROLLBACK_REFUSE: app.acl_expected_env is not set (fail closed).';
    end if;
    if v_env = 'local_test' then
        if current_database() is distinct from 'fpl_test'
           or inet_server_addr() is distinct from inet '127.0.0.1'
           or inet_server_port() is distinct from 5433 then
            raise exception 'ROLLBACK_REFUSE: local_test requires fpl_test @ 127.0.0.1:5433 (found % @ %:%)',
                current_database(), inet_server_addr(), inet_server_port();
        end if;
    elsif v_env = 'production' then
        if v_db is null or v_db = '' or v_db is distinct from current_database() then
            raise exception 'ROLLBACK_REFUSE: production requires app.acl_expected_db = current_database() (found % / expected %)',
                current_database(), v_db;
        end if;
    else
        raise exception 'ROLLBACK_REFUSE: environment "%" is not supported.', v_env;
    end if;

    -- Snapshot must exist and be populated.
    if to_regclass('public._acl_v412_objects') is null
       or to_regclass('public._acl_v412_grants') is null then
        raise exception 'ROLLBACK_REFUSE: snapshot tables missing. Run acl_v4.1.2_snapshot.sql first.';
    end if;
    if (select count(*) from public._acl_v412_objects) = 0 then
        raise exception 'ROLLBACK_REFUSE: snapshot is empty. Run acl_v4.1.2_snapshot.sql first.';
    end if;
end $$;

-- ---- Restore --------------------------------------------------------------
do $$
declare
    o record;
    r record;
    v_grantee text;
    v_sql text;
    v_diff integer := 0;
begin
    create temp table if not exists _cur_g(
        kind text, nsp text, relname text, colname text, procsig text,
        grantee text, grantor text, privilege text, is_grantable boolean);
    create temp table if not exists _des_g(
        kind text, nsp text, relname text, colname text, procsig text,
        grantee text, grantor text, privilege text, is_grantable boolean);
    delete from _cur_g;
    delete from _des_g;

    insert into _des_g
    select obj.kind,obj.nsp,obj.relname,obj.colname,obj.procsig,
           g.grantee,g.grantor,g.privilege,g.is_grantable
      from public._acl_v412_objects obj
      join public._acl_v412_grants g on g.object_id = obj.id;

    -- Live ACL for every in-scope object.
    for o in select * from public._acl_v412_objects loop
        if o.kind = 'TABLE' then
            insert into _cur_g
            select 'TABLE',o.nsp,o.relname,null,o.procsig,
                   case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                   (select rolname from pg_roles where oid=a.grantor), a.privilege_type, a.is_grantable
              from aclexplode(coalesce(
                       (select c.relacl from pg_class c join pg_namespace n on n.oid=c.relnamespace
                        where n.nspname=o.nsp and c.relname=o.relname and c.relkind in ('r','p')),
                       acldefault('r',(select c.relowner from pg_class c join pg_namespace n on n.oid=c.relnamespace
                                        where n.nspname=o.nsp and c.relname=o.relname and c.relkind in ('r','p'))))) a
             where a.grantee <> (select c.relowner from pg_class c join pg_namespace n on n.oid=c.relnamespace
                                  where n.nspname=o.nsp and c.relname=o.relname and c.relkind in ('r','p'));

        elsif o.kind = 'COLUMN' then
            insert into _cur_g
            select 'COLUMN',o.nsp,o.relname,o.colname,o.procsig,
                   case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                   (select rolname from pg_roles where oid=a.grantor), a.privilege_type, a.is_grantable
              from aclexplode(
                       (select c.attacl from pg_attribute c
                          join pg_class cl on cl.oid=c.attrelid
                          join pg_namespace n on n.oid=cl.relnamespace
                         where n.nspname=o.nsp and cl.relname=o.relname and c.attname=o.colname)) a
             where a.grantee <> (select cl.relowner from pg_class cl join pg_namespace n on n.oid=cl.relnamespace
                                  where n.nspname=o.nsp and cl.relname=o.relname);

        elsif o.kind = 'SEQUENCE' then
            insert into _cur_g
            select 'SEQUENCE',o.nsp,o.relname,null,o.procsig,
                   case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                   (select rolname from pg_roles where oid=a.grantor), a.privilege_type, a.is_grantable
              from aclexplode(coalesce(
                       (select c.relacl from pg_class c join pg_namespace n on n.oid=c.relnamespace
                        where n.nspname=o.nsp and c.relname=o.relname and c.relkind='S'),
                       acldefault('S',(select c.relowner from pg_class c join pg_namespace n on n.oid=c.relnamespace
                                        where n.nspname=o.nsp and c.relname=o.relname and c.relkind='S')))) a
             where a.grantee <> (select c.relowner from pg_class c join pg_namespace n on n.oid=c.relnamespace
                                  where n.nspname=o.nsp and c.relname=o.relname and c.relkind='S');

        elsif o.kind = 'FUNCTION' then
            insert into _cur_g
            select 'FUNCTION',o.nsp,o.relname,null,o.procsig,
                   case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                   (select rolname from pg_roles where oid=a.grantor), a.privilege_type, a.is_grantable
              from aclexplode(coalesce(
                       (select p.proacl from pg_proc p where p.oid=o.procsig::regprocedure),
                       acldefault('f',(select p.proowner from pg_proc p where p.oid=o.procsig::regprocedure)))) a
             where a.grantee <> (select p.proowner from pg_proc p where p.oid=o.procsig::regprocedure);
        end if;
    end loop;

    -- REVOKE live entries absent from snapshot.
    for r in
        select c.* from _cur_g c
         where not exists (
               select 1 from _des_g d
                where d.kind=c.kind and d.nsp=c.nsp and d.relname=c.relname
                  and coalesce(d.colname,'')=coalesce(c.colname,'')
                  and coalesce(d.procsig,'')=coalesce(c.procsig,'')
                  and d.grantee=c.grantee and d.grantor=c.grantor
                  and d.privilege=c.privilege and d.is_grantable=c.is_grantable)
    loop
        v_grantee := case when r.grantee='PUBLIC' then 'public' else quote_ident(r.grantee) end;
        v_sql := case r.kind
            when 'TABLE'    then format('revoke %s on table %I.%I from %s', r.privilege, r.nsp, r.relname, v_grantee)
            when 'COLUMN'   then format('revoke %s (%I) on table %I.%I from %s', r.privilege, r.colname, r.nsp, r.relname, v_grantee)
            when 'SEQUENCE' then format('revoke %s on sequence %I.%I from %s', r.privilege, r.nsp, r.relname, v_grantee)
            when 'FUNCTION' then format('revoke %s on function %s from %s', r.privilege, r.procsig, v_grantee)
        end;
        execute v_sql;
        v_diff := v_diff + 1;
    end loop;

    -- GRANT snapshot entries absent from live.
    for r in
        select d.* from _des_g d
         where not exists (
               select 1 from _cur_g c
                where c.kind=d.kind and c.nsp=d.nsp and c.relname=d.relname
                  and coalesce(c.colname,'')=coalesce(d.colname,'')
                  and coalesce(c.procsig,'')=coalesce(d.procsig,'')
                  and c.grantee=d.grantee and c.grantor=d.grantor
                  and c.privilege=d.privilege and c.is_grantable=d.is_grantable)
    loop
        v_grantee := case when r.grantee='PUBLIC' then 'public' else quote_ident(r.grantee) end;
        v_sql := case r.kind
            when 'TABLE'    then format('grant %s on table %I.%I to %s', r.privilege, r.nsp, r.relname, v_grantee)
            when 'COLUMN'   then format('grant %s (%I) on table %I.%I to %s', r.privilege, r.colname, r.nsp, r.relname, v_grantee)
            when 'SEQUENCE' then format('grant %s on sequence %I.%I to %s', r.privilege, r.nsp, r.relname, v_grantee)
            when 'FUNCTION' then format('grant %s on function %s to %s', r.privilege, r.procsig, v_grantee)
        end;
        if r.is_grantable then
            v_sql := v_sql || ' with grant option';
        end if;
        if r.grantor is not null and r.grantor <> current_user then
            v_sql := v_sql || format(' granted by %I', r.grantor);
        end if;
        execute v_sql;
        v_diff := v_diff + 1;
    end loop;

    raise notice 'ROLLBACK: % ACL statement(s) applied.', v_diff;
end $$;

-- ---- Verify: live ACL must equal snapshot exactly ------------------------
do $$
declare
    o record;
    v_cur integer;
    v_des integer;
    v_bad integer := 0;
begin
    create temp table if not exists _cur2_g(
        kind text, nsp text, relname text, colname text, procsig text,
        grantee text, grantor text, privilege text, is_grantable boolean);
    delete from _cur2_g;

    for o in select * from public._acl_v412_objects loop
        if o.kind = 'TABLE' then
            insert into _cur2_g
            select 'TABLE',o.nsp,o.relname,null,o.procsig,
                   case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                   (select rolname from pg_roles where oid=a.grantor), a.privilege_type, a.is_grantable
              from aclexplode(coalesce(
                       (select c.relacl from pg_class c join pg_namespace n on n.oid=c.relnamespace
                        where n.nspname=o.nsp and c.relname=o.relname and c.relkind in ('r','p')),
                       acldefault('r',(select c.relowner from pg_class c join pg_namespace n on n.oid=c.relnamespace
                                        where n.nspname=o.nsp and c.relname=o.relname and c.relkind in ('r','p'))))) a
             where a.grantee <> (select c.relowner from pg_class c join pg_namespace n on n.oid=c.relnamespace
                                  where n.nspname=o.nsp and c.relname=o.relname and c.relkind in ('r','p'));
        elsif o.kind = 'COLUMN' then
            insert into _cur2_g
            select 'COLUMN',o.nsp,o.relname,o.colname,o.procsig,
                   case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                   (select rolname from pg_roles where oid=a.grantor), a.privilege_type, a.is_grantable
              from aclexplode(
                       (select c.attacl from pg_attribute c
                          join pg_class cl on cl.oid=c.attrelid
                          join pg_namespace n on n.oid=cl.relnamespace
                         where n.nspname=o.nsp and cl.relname=o.relname and c.attname=o.colname)) a
             where a.grantee <> (select cl.relowner from pg_class cl join pg_namespace n on n.oid=cl.relnamespace
                                  where n.nspname=o.nsp and cl.relname=o.relname);
        elsif o.kind = 'SEQUENCE' then
            insert into _cur2_g
            select 'SEQUENCE',o.nsp,o.relname,null,o.procsig,
                   case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                   (select rolname from pg_roles where oid=a.grantor), a.privilege_type, a.is_grantable
              from aclexplode(coalesce(
                       (select c.relacl from pg_class c join pg_namespace n on n.oid=c.relnamespace
                        where n.nspname=o.nsp and c.relname=o.relname and c.relkind='S'),
                       acldefault('S',(select c.relowner from pg_class c join pg_namespace n on n.oid=c.relnamespace
                                        where n.nspname=o.nsp and c.relname=o.relname and c.relkind='S')))) a
             where a.grantee <> (select c.relowner from pg_class c join pg_namespace n on n.oid=c.relnamespace
                                  where n.nspname=o.nsp and c.relname=o.relname and c.relkind='S');
        elsif o.kind = 'FUNCTION' then
            insert into _cur2_g
            select 'FUNCTION',o.nsp,o.relname,null,o.procsig,
                   case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                   (select rolname from pg_roles where oid=a.grantor), a.privilege_type, a.is_grantable
              from aclexplode(coalesce(
                       (select p.proacl from pg_proc p where p.oid=o.procsig::regprocedure),
                       acldefault('f',(select p.proowner from pg_proc p where p.oid=o.procsig::regprocedure)))) a
             where a.grantee <> (select p.proowner from pg_proc p where p.oid=o.procsig::regprocedure);
        end if;
    end loop;

    select
      (select count(*) from _cur2_g c where not exists (
            select 1 from public._acl_v412_grants g
             join public._acl_v412_objects obj on obj.id=g.object_id
            where obj.kind=c.kind and obj.nsp=c.nsp and obj.relname=c.relname
              and coalesce(obj.colname,'')=coalesce(c.colname,'')
              and coalesce(obj.procsig,'')=coalesce(c.procsig,'')
              and g.grantee=c.grantee and g.grantor=c.grantor
              and g.privilege=c.privilege and g.is_grantable=c.is_grantable))
      + (select count(*) from public._acl_v412_grants g
          join public._acl_v412_objects obj on obj.id=g.object_id
         where not exists (
            select 1 from _cur2_g c
            where obj.kind=c.kind and obj.nsp=c.nsp and obj.relname=c.relname
              and coalesce(obj.colname,'')=coalesce(c.colname,'')
              and coalesce(obj.procsig,'')=coalesce(c.procsig,'')
              and g.grantee=c.grantee and g.grantor=c.grantor
              and g.privilege=c.privilege and g.is_grantable=c.is_grantable))
      into v_bad;

    if v_bad <> 0 then
        raise exception 'ROLLBACK_VERIFY_FAILED: % ACL difference(s) remain after restore.', v_bad;
    end if;
    raise notice 'ROLLBACK VERIFIED: live ACL equals snapshot exactly.';
end $$;

commit;

\echo 'ROLLBACK DONE: ACL restored to the pre-migration snapshot and verified.'