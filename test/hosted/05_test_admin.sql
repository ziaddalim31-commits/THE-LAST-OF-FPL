\set ON_ERROR_STOP on
begin;

select public.hosted_test_assert();

create table if not exists public.test_site_admins (
    user_id uuid primary key references auth.users(id) on delete cascade,
    created_at timestamptz not null default now()
);

alter table public.test_site_admins enable row level security;
revoke all on table public.test_site_admins from public, anon, authenticated, service_role;

create or replace function public.is_site_admin()
returns boolean
language sql
stable
security definer
set search_path = pg_catalog, public
as $$
    select exists (
        select 1
          from public.test_site_admins a
         where a.user_id = auth.uid()
    );
$$;

revoke all on function public.is_site_admin() from public, anon, service_role;
grant execute on function public.is_site_admin() to authenticated;

do $$
declare
    v_owner text;
    v_secdef boolean;
    v_search_path text;
    v_returns text;
begin
    select r.rolname, p.prosecdef, p.proconfig::text, p.prorettype::regtype::text
      into v_owner, v_secdef, v_search_path, v_returns
      from pg_proc p
      join pg_roles r on r.oid = p.proowner
     where p.oid = 'public.is_site_admin()'::regprocedure;

    if v_owner is distinct from 'postgres' then
        raise exception 'TEST_ADMIN_REFUSE: is_site_admin owner must be postgres (found %)', v_owner;
    end if;
    if v_secdef is not true then
        raise exception 'TEST_ADMIN_REFUSE: is_site_admin must be SECURITY DEFINER';
    end if;
    if v_search_path is null or position('search_path=pg_catalog, public' in v_search_path) = 0 then
        raise exception 'TEST_ADMIN_REFUSE: is_site_admin search_path is not pinned';
    end if;
    if v_returns is distinct from 'boolean' then
        raise exception 'TEST_ADMIN_REFUSE: is_site_admin must return boolean';
    end if;
    if exists (
        select 1 from pg_proc p
        cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) x
         where p.oid = 'public.is_site_admin()'::regprocedure
           and x.grantee = 0
           and x.privilege_type = 'EXECUTE'
    ) or has_function_privilege('anon', 'public.is_site_admin()', 'EXECUTE')
       or has_function_privilege('service_role', 'public.is_site_admin()', 'EXECUTE') then
        raise exception 'TEST_ADMIN_REFUSE: is_site_admin EXECUTE remains available to a forbidden role';
    end if;
    if not has_function_privilege('authenticated', 'public.is_site_admin()', 'EXECUTE') then
        raise exception 'TEST_ADMIN_REFUSE: authenticated must be able to EXECUTE is_site_admin';
    end if;
    if not exists (
        select 1 from pg_policies
        where schemaname = 'public'
          and tablename = 'test_site_admins'
    ) then
        null;
    else
        raise exception 'TEST_ADMIN_REFUSE: test_site_admins must not have direct access policies';
    end if;
end $$;

commit;