-- =============================================================================
-- THE LAST OF FPL — ACL v4.1.4 — ROLLBACK / ACL + DEFAULT ACL RESTORE (PRODUCTION CANDIDATE)
-- File: player_gameweek_history.migration.v4.1.4-acl.rollback.production-candidate.sql
-- -----------------------------------------------------------------------------
-- STATUS: PRODUCTION CANDIDATE — REVIEW REQUIRED. Do NOT execute without explicit
--         operator approval AND a verified database backup / PITR snapshot.
-- Derived from player_gameweek_history.migration.v4.1.4-acl.rollback.draft.sql.
-- The DRAFT file is preserved unchanged.
--
-- STRICT PRECONDITIONS (all fail closed)
--   * acl_v4.1.4_snapshot.sql MUST have been run before the migration.
--   * public._acl_v414_meta / _objects / _grants / _default_acls must exist.
--   * Snapshot metadata must match this database and PostgreSQL version.
--   * Snapshot grantee roles must still exist.
--   * Snapshot objects must still exist with the same kind/signature.
--   * The executing role must be superuser or the owner of every in-scope
--     object/default-ACL namespace (REVOKE/GRANT cannot be delegated safely).
--
-- WHAT IT DOES
--   1. Restores object ACLs (tables, columns, identity sequences, functions).
--   2. Restores default ACLs for future objects.
--   3. Verifies live ACLs equal the snapshot, including grantor.
--
-- GRANTED BY HANDLING
--   * PG11–13: never emits GRANTED BY.
--   * PG14+ : emits GRANTED BY CURRENT_USER only when grantor = CURRENT_USER.
--   * Any other grantor is reported as a grantor mismatch. Verification fails
--     closed rather than silently claiming exact restoration.
--
-- LIMITATIONS
--   * Role OIDs are not portable; restore resolves roles by NAME.
--   * Role memberships (pg_auth_members) are NOT object ACLs and are not
--     restored here; the migration does not change them.
--   * Default-ACL grantor restoration is limited by PostgreSQL GRANT semantics.
-- =============================================================================
\set ON_ERROR_STOP on

begin;

-- ---- Environment gate (fail closed) --------------------------------------
do $$
declare
    v_env text := current_setting('app.acl_expected_env', true);
    v_db  text := current_setting('app.acl_expected_db', true);
    v_pg_version integer := current_setting('server_version_num')::integer;
    v_pg_major integer;
begin
    v_pg_major := v_pg_version / 10000;
    if v_env is null or v_env = '' then
        raise exception 'ROLLBACK_REFUSE: app.acl_expected_env is not set (fail closed).';
    end if;
    if v_env <> 'production' then
        raise exception 'ROLLBACK_REFUSE: environment "%" is not supported. This candidate runs only with app.acl_expected_env=production.', v_env;
    end if;
    if v_db is null or v_db = '' or v_db is distinct from current_database() then
        raise exception 'ROLLBACK_REFUSE: production requires app.acl_expected_db = current_database() (found % / expected %)',
            current_database(), v_db;
    end if;
    if v_pg_major < 11 or v_pg_major > 17 then
        raise exception 'ROLLBACK_REFUSE: unsupported PostgreSQL major version % (server_version_num %, expected major 11..17)', v_pg_major, v_pg_version;
    end if;
end $$;

-- ---- Strict snapshot prerequisites ---------------------------------------
do $$
declare
    v_snapshot_version text;
    v_snapshot_db text;
    v_snapshot_pg text;
    v_objects integer;
    v_missing_roles integer;
    v_missing_objects integer;
    v_not_owner integer;
    v_owner_mismatch integer;
    v_def_owner_mismatch integer;
begin
    if to_regclass('public._acl_v414_objects') is null
       or to_regclass('public._acl_v414_grants') is null
       or to_regclass('public._acl_v414_default_acls') is null
       or to_regclass('public._acl_v414_meta') is null then
        raise exception 'ROLLBACK_REFUSE: v4.1.4 snapshot tables missing. Run acl_v4.1.4_snapshot.sql first.';
    end if;

    select value into v_snapshot_version from public._acl_v414_meta where key = 'snapshot_version';
    select value into v_snapshot_db from public._acl_v414_meta where key = 'database_name';
    select value into v_snapshot_pg from public._acl_v414_meta where key = 'server_version_num';

    if v_snapshot_version is distinct from '4.1.4' then
        raise exception 'ROLLBACK_REFUSE: snapshot_version is % (expected 4.1.4)', coalesce(v_snapshot_version,'NULL');
    end if;
    if v_snapshot_db is distinct from current_database() then
        raise exception 'ROLLBACK_REFUSE: snapshot database_name % does not match current_database() %',
            coalesce(v_snapshot_db,'NULL'), current_database();
    end if;
    if v_snapshot_pg is distinct from current_setting('server_version_num') then
        raise exception 'ROLLBACK_REFUSE: snapshot server_version_num % does not match live %',
            coalesce(v_snapshot_pg,'NULL'), current_setting('server_version_num');
    end if;

    select count(*) into v_objects from public._acl_v414_objects;
    if v_objects = 0 then
        raise exception 'ROLLBACK_REFUSE: snapshot has no objects.';
    end if;

    select count(*) into v_missing_roles
      from public._acl_v414_grants g
     where g.grantee <> 'PUBLIC'
       and not exists (select 1 from pg_roles r where r.rolname = g.grantee);
    if v_missing_roles > 0 then
        raise exception 'ROLLBACK_REFUSE: % snapshot grantee role(s) no longer exist.', v_missing_roles;
    end if;

    select count(*) into v_missing_objects
      from public._acl_v414_objects o
     where (o.kind = 'TABLE' and to_regclass(o.nsp || '.' || o.relname) is null)
        or (o.kind = 'COLUMN' and not exists (
                select 1 from pg_attribute a
                join pg_class c on c.oid = a.attrelid
                join pg_namespace n on n.oid = c.relnamespace
               where n.nspname = o.nsp and c.relname = o.relname
                 and a.attname = o.colname and a.attnum > 0 and not a.attisdropped))
        or (o.kind = 'SEQUENCE' and to_regclass(o.nsp || '.' || o.relname) is null)
        or (o.kind = 'FUNCTION' and to_regprocedure(o.procsig) is null);
    if v_missing_objects > 0 then
        raise exception 'ROLLBACK_REFUSE: % snapshot object(s) no longer exist or changed signature.', v_missing_objects;
    end if;

    -- Object OWNERSHIP must be unchanged since the snapshot. If an object was
    -- reassigned, the snapshot owner/grantor can no longer be reproduced and the
    -- ACL restore would be wrong. Fail closed.
    select count(*) into v_owner_mismatch
      from public._acl_v414_objects o
     where (o.kind = 'TABLE' and exists (
                select 1 from pg_class c join pg_namespace n on n.oid=c.relnamespace
                join pg_roles r on r.oid=c.relowner
                where n.nspname=o.nsp and c.relname=o.relname and c.relkind in ('r','p')
                  and r.rolname is distinct from o.owner))
        or (o.kind = 'COLUMN' and exists (
                select 1 from pg_attribute a
                join pg_class c on c.oid=a.attrelid
                join pg_namespace n on n.oid=c.relnamespace
                join pg_roles r on r.oid=c.relowner
                where n.nspname=o.nsp and c.relname=o.relname
                  and a.attname=o.colname and a.attnum>0 and not a.attisdropped
                  and r.rolname is distinct from o.owner))
        or (o.kind = 'SEQUENCE' and exists (
                select 1 from pg_class c join pg_namespace n on n.oid=c.relnamespace
                join pg_roles r on r.oid=c.relowner
                where n.nspname=o.nsp and c.relname=o.relname and c.relkind='S'
                  and r.rolname is distinct from o.owner))
        or (o.kind = 'FUNCTION' and exists (
                select 1 from pg_proc p join pg_roles r on r.oid=p.proowner
                where p.oid=o.procsig::regprocedure
                  and r.rolname is distinct from o.owner));
    if v_owner_mismatch > 0 then
        raise exception 'ROLLBACK_REFUSE: % in-scope object(s) changed owner since the snapshot (fail closed).', v_owner_mismatch;
    end if;

    -- Default-ACL namespace OWNERSHIP must be unchanged since the snapshot.
    -- Compare the live pg_default_acl.defaclrole against the captured owner.
    select count(*) into v_def_owner_mismatch
      from public._acl_v414_default_acls d
      join pg_default_acl da
        on da.defaclobjtype::text = d.def_obj_type
       and (case when da.defaclnamespace = 0 then 'GLOBAL'
                 else da.defaclnamespace::regnamespace::text end) = d.def_obj_schema
      join pg_roles r on r.oid = da.defaclrole
     where r.rolname is distinct from d.def_obj_owner;
    if v_def_owner_mismatch > 0 then
        raise exception 'ROLLBACK_REFUSE: % default-ACL namespace(s) changed defaclrole since the snapshot (fail closed).', v_def_owner_mismatch;
    end if;

    if not exists (select 1 from pg_roles where rolname = current_user and rolsuper) then
        select count(*) into v_not_owner
          from public._acl_v414_objects o
         where o.owner is distinct from current_user;
        if v_not_owner > 0 then
            raise exception 'ROLLBACK_REFUSE: current_user is not superuser and does not own % in-scope object(s).', v_not_owner;
        end if;

        select count(*) into v_not_owner
          from public._acl_v414_default_acls d
         where d.def_obj_owner is distinct from current_user;
        if v_not_owner > 0 then
            raise exception 'ROLLBACK_REFUSE: current_user is not superuser and does not own % default-ACL namespace(s).', v_not_owner;
        end if;
    end if;
end $$;

-- ---- PRE-ROLLBACK ACL DRIFT CHECK (read-only; no GRANT/REVOKE yet) --------
-- Expected post-migration ACLs are derived from the v4.1.4 snapshot by applying
-- exactly the ACL delta that the v4.1.4 migration is allowed to make. Any live
-- ACL entry outside that expected set is drift and aborts before the first
-- mutation. Grantor is intentionally ignored here because GRANT/REVOKE cannot
-- always reproduce grantor; exact grantor is enforced by the post-restore check.
do $$
declare
    o record;
    v_obj_drift integer := 0;
    v_def_drift integer := 0;
begin
    create temp table if not exists _v414_pre_cur_g(
        kind text, nsp text, relname text, colname text, procsig text,
        grantee text, privilege text, is_grantable boolean);
    create temp table if not exists _v414_pre_exp_g(
        kind text, nsp text, relname text, colname text, procsig text,
        grantee text, privilege text, is_grantable boolean);
    create temp table if not exists _v414_pre_cur_def(
        def_obj_type text, def_obj_schema text, def_obj_owner text,
        grantee text, privilege text, is_grantable boolean);
    create temp table if not exists _v414_pre_exp_def(
        def_obj_type text, def_obj_schema text, def_obj_owner text,
        grantee text, privilege text, is_grantable boolean);
    delete from _v414_pre_cur_g;
    delete from _v414_pre_exp_g;
    delete from _v414_pre_cur_def;
    delete from _v414_pre_exp_def;

    -- Expected object ACLs = snapshot minus the privileges v4.1.4 revokes,
    -- plus the SELECT grants and service_role EXECUTE grants v4.1.4 makes.
    insert into _v414_pre_exp_g
    select ob.kind,ob.nsp,ob.relname,ob.colname,ob.procsig,
           g.grantee,g.privilege,g.is_grantable
      from public._acl_v414_objects ob
      join public._acl_v414_grants g on g.object_id = ob.id
     where not (
           (ob.kind = 'TABLE' and g.privilege in
               ('INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER'))
        or (ob.kind = 'COLUMN' and g.privilege in ('INSERT','UPDATE','REFERENCES'))
        or (ob.kind = 'SEQUENCE' and g.privilege in ('USAGE','SELECT','UPDATE'))
        or (ob.kind = 'FUNCTION' and g.privilege = 'EXECUTE' and (
               ob.relname in ('save_gameweek_fixtures','confirm_gameweek_results')
            or ob.relname in ('apply_gameweek','create_gameweek_preview_token',
                              'assert_gameweek_hold_passed')))
     );

    insert into _v414_pre_exp_g
    select 'TABLE',ob.nsp,ob.relname,null,'SELECT',r.rolname,false
      from public._acl_v414_objects ob
      cross join (values ('anon'),('authenticated'),('service_role')) r(rolname)
     where ob.kind = 'TABLE'
       and not exists (
           select 1 from _v414_pre_exp_g e
            where e.kind = 'TABLE' and e.nsp = ob.nsp and e.relname = ob.relname
              and e.grantee = r.rolname and e.privilege = 'SELECT'
       );

    insert into _v414_pre_exp_g
    select 'FUNCTION',ob.nsp,ob.relname,null,ob.procsig,'service_role','EXECUTE',false
      from public._acl_v414_objects ob
     where ob.kind = 'FUNCTION'
       and ob.relname in ('apply_gameweek','create_gameweek_preview_token',
                          'assert_gameweek_hold_passed');

    -- Live object ACLs (grantor ignored for drift comparison).
    for o in select * from public._acl_v414_objects loop
        if o.kind = 'TABLE' then
            insert into _v414_pre_cur_g
            select 'TABLE',o.nsp,o.relname,null,null,
                   case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                   a.privilege_type,a.is_grantable
              from aclexplode(
                       (select c.relacl from pg_class c join pg_namespace n on n.oid=c.relnamespace
                        where n.nspname=o.nsp and c.relname=o.relname and c.relkind in ('r','p'))) a
             where a.grantee <> (select c.relowner from pg_class c join pg_namespace n on n.oid=c.relnamespace
                                 where n.nspname=o.nsp and c.relname=o.relname and c.relkind in ('r','p'));

        elsif o.kind = 'COLUMN' then
            insert into _v414_pre_cur_g
            select 'COLUMN',o.nsp,o.relname,o.colname,null,
                   case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                   a.privilege_type,a.is_grantable
              from aclexplode(
                       (select c.attacl from pg_attribute c
                          join pg_class cl on cl.oid=c.attrelid
                          join pg_namespace n on n.oid=cl.relnamespace
                         where n.nspname=o.nsp and cl.relname=o.relname and c.attname=o.colname)) a
             where a.grantee <> (select cl.relowner from pg_class cl join pg_namespace n on n.oid=cl.relnamespace
                                 where n.nspname=o.nsp and cl.relname=o.relname);

        elsif o.kind = 'SEQUENCE' then
            insert into _v414_pre_cur_g
            select 'SEQUENCE',o.nsp,o.relname,null,null,
                   case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                   a.privilege_type,a.is_grantable
              from aclexplode(
                       (select c.relacl from pg_class c join pg_namespace n on n.oid=c.relnamespace
                        where n.nspname=o.nsp and c.relname=o.relname and c.relkind='S')) a
             where a.grantee <> (select c.relowner from pg_class c join pg_namespace n on n.oid=c.relnamespace
                                 where n.nspname=o.nsp and c.relname=o.relname and c.relkind='S');

        elsif o.kind = 'FUNCTION' then
            insert into _v414_pre_cur_g
            select 'FUNCTION',o.nsp,o.relname,null,o.procsig,
                   case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                   a.privilege_type,a.is_grantable
              from aclexplode(
                       (select p.proacl from pg_proc p where p.oid=o.procsig::regprocedure)) a
             where a.grantee <> (select p.proowner from pg_proc p where p.oid=o.procsig::regprocedure);
        end if;
    end loop;

    -- Default ACLs are not changed by v4.1.4, so expected == snapshot exactly.
    insert into _v414_pre_exp_def
    select def_obj_type,def_obj_schema,def_obj_owner,
           grantee,privilege,is_grantable
      from public._acl_v414_default_acls;

    insert into _v414_pre_cur_def
    select d.defaclobjtype::text,
           case when d.defaclnamespace = 0 then 'GLOBAL'
                else d.defaclnamespace::regnamespace::text end,
           (select rolname from pg_roles where oid = d.defaclrole),
           case when a.grantee = 0 then 'PUBLIC'
                else (select rolname from pg_roles where oid = a.grantee) end,
           a.privilege_type,
           a.is_grantable
      from pg_default_acl d
      cross join lateral aclexplode(d.defaclacl) a;

    select
      (select count(*) from _v414_pre_cur_g c
        where not exists (
          select 1 from _v414_pre_exp_g e
           where e.kind=c.kind and e.nsp=c.nsp and e.relname=c.relname
             and coalesce(e.colname,'')=coalesce(c.colname,'')
             and coalesce(e.procsig,'')=coalesce(c.procsig,'')
             and e.grantee=c.grantee and e.privilege=c.privilege
             and e.is_grantable=c.is_grantable))
      + (select count(*) from _v414_pre_exp_g e
        where not exists (
          select 1 from _v414_pre_cur_g c
           where c.kind=e.kind and c.nsp=e.nsp and c.relname=e.relname
             and coalesce(c.colname,'')=coalesce(e.colname,'')
             and coalesce(c.procsig,'')=coalesce(e.procsig,'')
             and c.grantee=e.grantee and c.privilege=e.privilege
             and c.is_grantable=e.is_grantable))
      into v_obj_drift;

    select
      (select count(*) from _v414_pre_cur_def c
        where not exists (
          select 1 from _v414_pre_exp_def e
           where e.def_obj_type=c.def_obj_type
             and e.def_obj_schema=c.def_obj_schema
             and e.def_obj_owner=c.def_obj_owner
             and e.grantee=c.grantee and e.privilege=c.privilege
             and e.is_grantable=c.is_grantable))
      + (select count(*) from _v414_pre_exp_def e
        where not exists (
          select 1 from _v414_pre_cur_def c
           where c.def_obj_type=e.def_obj_type
             and c.def_obj_schema=e.def_obj_schema
             and c.def_obj_owner=e.def_obj_owner
             and c.grantee=e.grantee and c.privilege=e.privilege
             and c.is_grantable=e.is_grantable))
      into v_def_drift;

    if v_obj_drift <> 0 or v_def_drift <> 0 then
        raise exception 'ROLLBACK_PRECHECK_DRIFT: object_acl_drift=% default_acl_drift=% (no ACL changes applied)',
            v_obj_drift, v_def_drift;
    end if;

    raise notice 'ROLLBACK PRECHECK: no ACL drift (object drift=0, default drift=0).';
end $$;

-- ---- Restore object ACLs --------------------------------------------------
do $$
declare
    o record;
    r record;
    v_grantee text;
    v_sql text;
    v_diff integer := 0;
    v_grantor_mismatch integer := 0;
    v_use_granted_by boolean := current_setting('server_version_num')::integer >= 140000;
begin
    create temp table if not exists _v414_cur_g(
        kind text, nsp text, relname text, colname text, procsig text,
        grantee text, grantor text, privilege text, is_grantable boolean);
    create temp table if not exists _v414_des_g(
        kind text, nsp text, relname text, colname text, procsig text,
        grantee text, grantor text, privilege text, is_grantable boolean);
    delete from _v414_cur_g;
    delete from _v414_des_g;

    insert into _v414_des_g
    select ob.kind,ob.nsp,ob.relname,ob.colname,ob.procsig,
           g.grantee,g.grantor,g.privilege,g.is_grantable
      from public._acl_v414_objects ob
      join public._acl_v414_grants g on g.object_id = ob.id;

    for o in select * from public._acl_v414_objects loop
        if o.kind = 'TABLE' then
            insert into _v414_cur_g
            select 'TABLE',o.nsp,o.relname,null,o.procsig,
                   case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                   (select rolname from pg_roles where oid=a.grantor), a.privilege_type, a.is_grantable
               from aclexplode(
                        (select c.relacl from pg_class c join pg_namespace n on n.oid=c.relnamespace
                         where n.nspname=o.nsp and c.relname=o.relname and c.relkind in ('r','p'))) a
              where a.grantee <> (select c.relowner from pg_class c join pg_namespace n on n.oid=c.relnamespace
                                   where n.nspname=o.nsp and c.relname=o.relname and c.relkind in ('r','p'));

        elsif o.kind = 'COLUMN' then
            insert into _v414_cur_g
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
            insert into _v414_cur_g
            select 'SEQUENCE',o.nsp,o.relname,null,o.procsig,
                   case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                   (select rolname from pg_roles where oid=a.grantor), a.privilege_type, a.is_grantable
               from aclexplode(
                        (select c.relacl from pg_class c join pg_namespace n on n.oid=c.relnamespace
                         where n.nspname=o.nsp and c.relname=o.relname and c.relkind='S')) a
              where a.grantee <> (select c.relowner from pg_class c join pg_namespace n on n.oid=c.relnamespace
                                   where n.nspname=o.nsp and c.relname=o.relname and c.relkind='S');

        elsif o.kind = 'FUNCTION' then
            insert into _v414_cur_g
            select 'FUNCTION',o.nsp,o.relname,null,o.procsig,
                   case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                   (select rolname from pg_roles where oid=a.grantor), a.privilege_type, a.is_grantable
              from aclexplode(
                       (select p.proacl from pg_proc p where p.oid=o.procsig::regprocedure)) a
             where a.grantee <> (select p.proowner from pg_proc p where p.oid=o.procsig::regprocedure);
        end if;
    end loop;

    -- REVOKE live entries absent from snapshot.
    for r in
        select c.* from _v414_cur_g c
         where not exists (
               select 1 from _v414_des_g d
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
        select d.* from _v414_des_g d
         where not exists (
               select 1 from _v414_cur_g c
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
        if r.grantor is distinct from current_user then
            v_grantor_mismatch := v_grantor_mismatch + 1;
            raise notice 'ROLLBACK GRANTOR MISMATCH: % % % granted by % (current_user %); exact grantor not emitted',
                r.kind, r.relname, r.privilege, r.grantor, current_user;
        end if;
        if v_use_granted_by and r.grantor = current_user then
            v_sql := v_sql || ' granted by current_user';
        end if;
        execute v_sql;
        v_diff := v_diff + 1;
    end loop;

    raise notice 'ROLLBACK OBJECT ACL: % statement(s) applied; grantor mismatch count so far %.',
        v_diff, v_grantor_mismatch;
end $$;

-- ---- Restore default ACLs -------------------------------------------------
do $$
declare
    r record;
    v_sql text;
    v_grantee text;
    v_object_type text;
    v_schema_clause text;
    v_role_clause text;
    v_diff integer := 0;
    v_grantor_mismatch integer := 0;
begin
    create temp table if not exists _v414_cur_def(
        def_obj_type text, def_obj_schema text, def_obj_owner text,
        grantee text, grantor text, privilege text, is_grantable boolean);
    create temp table if not exists _v414_des_def(
        def_obj_type text, def_obj_schema text, def_obj_owner text,
        grantee text, grantor text, privilege text, is_grantable boolean);
    delete from _v414_cur_def;
    delete from _v414_des_def;

    insert into _v414_des_def
    select def_obj_type, def_obj_schema, def_obj_owner,
           grantee, grantor, privilege, is_grantable
      from public._acl_v414_default_acls;

    insert into _v414_cur_def
    select d.defaclobjtype::text,
           case when d.defaclnamespace = 0 then 'GLOBAL'
                else d.defaclnamespace::regnamespace::text end,
           (select rolname from pg_roles where oid = d.defaclrole),
           case when a.grantee = 0 then 'PUBLIC'
                else (select rolname from pg_roles where oid = a.grantee) end,
           (select rolname from pg_roles where oid = a.grantor),
           a.privilege_type,
           a.is_grantable
      from pg_default_acl d
      cross join lateral aclexplode(d.defaclacl) a;

    -- REVOKE live default entries absent from snapshot.
    for r in
        select c.* from _v414_cur_def c
         where not exists (
               select 1 from _v414_des_def d
                where d.def_obj_type=c.def_obj_type
                  and d.def_obj_schema=c.def_obj_schema
                  and d.def_obj_owner=c.def_obj_owner
                  and d.grantee=c.grantee and d.grantor=c.grantor
                  and d.privilege=c.privilege and d.is_grantable=c.is_grantable)
    loop
        v_object_type := case r.def_obj_type
            when 'r' then 'TABLES' when 'S' then 'SEQUENCES'
            when 'f' then 'FUNCTIONS' when 'T' then 'TYPES'
            when 'n' then 'SCHEMAS' else null end;
        if v_object_type is null then
            raise exception 'ROLLBACK_DEFAULT_ACL_UNSUPPORTED_TYPE: %', r.def_obj_type;
        end if;
        v_grantee := case when r.grantee='PUBLIC' then 'public' else quote_ident(r.grantee) end;
        v_role_clause := case when r.def_obj_owner = current_user then '' else format(' for role %I', r.def_obj_owner) end;
        v_schema_clause := case when r.def_obj_schema = 'GLOBAL' then '' else format(' in schema %I', r.def_obj_schema) end;
        v_sql := format('alter default privileges%s%s revoke %s on %s from %s',
            v_role_clause, v_schema_clause, r.privilege, v_object_type, v_grantee);
        execute v_sql;
        v_diff := v_diff + 1;
    end loop;

    -- GRANT snapshot default entries absent from live.
    for r in
        select d.* from _v414_des_def d
         where not exists (
               select 1 from _v414_cur_def c
                where c.def_obj_type=d.def_obj_type
                  and c.def_obj_schema=d.def_obj_schema
                  and c.def_obj_owner=d.def_obj_owner
                  and c.grantee=d.grantee and c.grantor=d.grantor
                  and c.privilege=d.privilege and c.is_grantable=d.is_grantable)
    loop
        v_object_type := case r.def_obj_type
            when 'r' then 'TABLES' when 'S' then 'SEQUENCES'
            when 'f' then 'FUNCTIONS' when 'T' then 'TYPES'
            when 'n' then 'SCHEMAS' else null end;
        if v_object_type is null then
            raise exception 'ROLLBACK_DEFAULT_ACL_UNSUPPORTED_TYPE: %', r.def_obj_type;
        end if;
        v_grantee := case when r.grantee='PUBLIC' then 'public' else quote_ident(r.grantee) end;
        v_role_clause := case when r.def_obj_owner = current_user then '' else format(' for role %I', r.def_obj_owner) end;
        v_schema_clause := case when r.def_obj_schema = 'GLOBAL' then '' else format(' in schema %I', r.def_obj_schema) end;
        v_sql := format('alter default privileges%s%s grant %s on %s to %s',
            v_role_clause, v_schema_clause, r.privilege, v_object_type, v_grantee);
        if r.is_grantable then
            v_sql := v_sql || ' with grant option';
        end if;
        if r.grantor is distinct from current_user then
            v_grantor_mismatch := v_grantor_mismatch + 1;
            raise notice 'ROLLBACK DEFAULT GRANTOR MISMATCH: % % % granted by % (current_user %); exact grantor not emitted',
                r.def_obj_type, r.def_obj_schema, r.privilege, r.grantor, current_user;
        end if;
        execute v_sql;
        v_diff := v_diff + 1;
    end loop;

    raise notice 'ROLLBACK DEFAULT ACL: % statement(s) applied; grantor mismatch count %.',
        v_diff, v_grantor_mismatch;
end $$;

-- ---- Verify: live ACLs must equal snapshot exactly -----------------------
do $$
declare
    o record;
    v_obj_bad integer := 0;
    v_def_bad integer := 0;
    v_grantor_bad integer := 0;
    v_null_bad integer := 0;
begin
    create temp table if not exists _v414_cur2_g(
        kind text, nsp text, relname text, colname text, procsig text,
        grantee text, grantor text, privilege text, is_grantable boolean);
    create temp table if not exists _v414_cur2_def(
        def_obj_type text, def_obj_schema text, def_obj_owner text,
        grantee text, grantor text, privilege text, is_grantable boolean);
    delete from _v414_cur2_g;
    delete from _v414_cur2_def;

    for o in select * from public._acl_v414_objects loop
        if o.kind = 'TABLE' then
            insert into _v414_cur2_g
            select 'TABLE',o.nsp,o.relname,null,o.procsig,
                   case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                   (select rolname from pg_roles where oid=a.grantor), a.privilege_type, a.is_grantable
               from aclexplode(
                        (select c.relacl from pg_class c join pg_namespace n on n.oid=c.relnamespace
                         where n.nspname=o.nsp and c.relname=o.relname and c.relkind in ('r','p'))) a
              where a.grantee <> (select c.relowner from pg_class c join pg_namespace n on n.oid=c.relnamespace
                                   where n.nspname=o.nsp and c.relname=o.relname and c.relkind in ('r','p'));
         elsif o.kind = 'COLUMN' then
            insert into _v414_cur2_g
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
            insert into _v414_cur2_g
            select 'SEQUENCE',o.nsp,o.relname,null,o.procsig,
                   case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                   (select rolname from pg_roles where oid=a.grantor), a.privilege_type, a.is_grantable
               from aclexplode(
                        (select c.relacl from pg_class c join pg_namespace n on n.oid=c.relnamespace
                         where n.nspname=o.nsp and c.relname=o.relname and c.relkind='S')) a
              where a.grantee <> (select c.relowner from pg_class c join pg_namespace n on n.oid=c.relnamespace
                                   where n.nspname=o.nsp and c.relname=o.relname and c.relkind='S');
         elsif o.kind = 'FUNCTION' then
             insert into _v414_cur2_g
             select 'FUNCTION',o.nsp,o.relname,null,o.procsig,
                    case when a.grantee=0 then 'PUBLIC' else (select rolname from pg_roles where oid=a.grantee) end,
                    (select rolname from pg_roles where oid=a.grantor), a.privilege_type, a.is_grantable
               from aclexplode(
                        (select p.proacl from pg_proc p where p.oid=o.procsig::regprocedure)) a
              where a.grantee <> (select p.proowner from pg_proc p where p.oid=o.procsig::regprocedure);
        end if;
    end loop;

    insert into _v414_cur2_def
    select d.defaclobjtype::text,
           case when d.defaclnamespace = 0 then 'GLOBAL'
                else d.defaclnamespace::regnamespace::text end,
           (select rolname from pg_roles where oid = d.defaclrole),
           case when a.grantee = 0 then 'PUBLIC'
                else (select rolname from pg_roles where oid = a.grantee) end,
           (select rolname from pg_roles where oid = a.grantor),
           a.privilege_type,
           a.is_grantable
      from pg_default_acl d
      cross join lateral aclexplode(d.defaclacl) a;

    select
      (select count(*) from _v414_cur2_g c where not exists (
            select 1 from public._acl_v414_grants g
            join public._acl_v414_objects ob on ob.id=g.object_id
            where ob.kind=c.kind and ob.nsp=c.nsp and ob.relname=c.relname
              and coalesce(ob.colname,'')=coalesce(c.colname,'')
              and coalesce(ob.procsig,'')=coalesce(c.procsig,'')
              and g.grantee=c.grantee and g.grantor=c.grantor
              and g.privilege=c.privilege and g.is_grantable=c.is_grantable))
      + (select count(*) from public._acl_v414_grants g
          join public._acl_v414_objects ob on ob.id=g.object_id
         where not exists (
            select 1 from _v414_cur2_g c
            where ob.kind=c.kind and ob.nsp=c.nsp and ob.relname=c.relname
              and coalesce(ob.colname,'')=coalesce(c.colname,'')
              and coalesce(ob.procsig,'')=coalesce(c.procsig,'')
              and g.grantee=c.grantee and g.grantor=c.grantor
              and g.privilege=c.privilege and g.is_grantable=c.is_grantable))
      into v_obj_bad;

    select
      (select count(*) from _v414_cur2_def c where not exists (
            select 1 from public._acl_v414_default_acls d
            where d.def_obj_type=c.def_obj_type
              and d.def_obj_schema=c.def_obj_schema
              and d.def_obj_owner=c.def_obj_owner
              and d.grantee=c.grantee and d.grantor=c.grantor
              and d.privilege=c.privilege and d.is_grantable=c.is_grantable))
      + (select count(*) from public._acl_v414_default_acls d
         where not exists (
            select 1 from _v414_cur2_def c
            where d.def_obj_type=c.def_obj_type
              and d.def_obj_schema=c.def_obj_schema
              and d.def_obj_owner=c.def_obj_owner
              and d.grantee=c.grantee and d.grantor=c.grantor
              and d.privilege=c.privilege and d.is_grantable=c.is_grantable))
      into v_def_bad;

    select count(*) into v_grantor_bad
      from public._acl_v414_grants g
     where g.grantor is distinct from current_user;

    -- P1.1 FIX: compare ACTUAL ACL nullness, not only expanded grant rows. The
    -- meaningful regression is an EXPLICIT acl being lost (snapshot has_acl=true
    -- but live acl IS NULL). The reverse (snapshot NULL -> live owner-only non-null)
    -- is NOT failed: PostgreSQL cannot restore a NULL acl via GRANT/REVOKE, and an
    -- owner-only acl is semantically identical to the default/NULL acl (same
    -- effective privileges). That accepted drift is reported informationally below.
    select count(*) into v_null_bad
      from public._acl_v414_objects ob
     where (ob.kind = 'TABLE' and ob.has_acl = true and exists (
                select 1 from pg_class c join pg_namespace n on n.oid=c.relnamespace
                where n.nspname=ob.nsp and c.relname=ob.relname and c.relkind in ('r','p')
                  and c.relacl is null))
        or (ob.kind = 'COLUMN' and ob.has_acl = true and exists (
                select 1 from pg_attribute a
                join pg_class c on c.oid=a.attrelid
                join pg_namespace n on n.oid=c.relnamespace
                where n.nspname=ob.nsp and c.relname=ob.relname
                  and a.attname=ob.colname and a.attnum>0 and not a.attisdropped
                  and a.attacl is null))
        or (ob.kind = 'SEQUENCE' and ob.has_acl = true and exists (
                select 1 from pg_class c join pg_namespace n on n.oid=c.relnamespace
                where n.nspname=ob.nsp and c.relname=ob.relname and c.relkind='S'
                  and c.relacl is null))
        or (ob.kind = 'FUNCTION' and ob.has_acl = true and exists (
                select 1 from pg_proc p
                where p.oid=ob.procsig::regprocedure
                  and p.proacl is null));

    if v_obj_bad <> 0 or v_def_bad <> 0 or v_null_bad <> 0 then
        raise exception 'ROLLBACK_VERIFY_FAILED: object_acl_diff=% default_acl_diff=% explicit_acl_lost=% grantor_mismatch_rows=% (exact restoration not claimed)',
            v_obj_bad, v_def_bad, v_null_bad, v_grantor_bad;
    end if;
    raise notice 'ROLLBACK VERIFIED: live object and default ACLs equal the v4.1.4 snapshot (grant rows; no explicit ACL lost). NULL->owner-only drift is accepted (owner-only == default). grantor mismatch rows=% (informational).',
        v_grantor_bad;
end $$;

commit;

\echo 'ROLLBACK DONE: v4.1.4 object and default ACLs restored from snapshot and verified.'