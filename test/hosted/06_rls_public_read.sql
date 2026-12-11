\set ON_ERROR_STOP on
begin;

select public.hosted_test_assert();

grant usage on schema public to anon, authenticated;

alter table public.players enable row level security;
alter table public.gameweeks enable row level security;
alter table public.matches enable row level security;
alter table public.gameweek_byes enable row level security;

revoke insert, update, delete, truncate, references, trigger
    on table public.players from public, anon, authenticated;
revoke insert, update, delete, truncate, references, trigger
    on table public.gameweeks from public, anon, authenticated;
revoke insert, update, delete, truncate, references, trigger
    on table public.matches from public, anon, authenticated;
revoke insert, update, delete, truncate, references, trigger
    on table public.gameweek_byes from public, anon, authenticated;

grant select on table public.players to anon, authenticated;
grant select on table public.gameweeks to anon, authenticated;
grant select on table public.matches to anon, authenticated;
grant select on table public.gameweek_byes to anon, authenticated;

-- player_gameweek_history is NOT public-read: API reads it via service_role only.
revoke select on table public.player_gameweek_history from public, anon, authenticated;
grant select on table public.player_gameweek_history to service_role;

do $$
declare
    v_bad text[] := '{}';
begin
    if has_table_privilege('anon', 'public.player_gameweek_history', 'SELECT')
       or has_table_privilege('authenticated', 'public.player_gameweek_history', 'SELECT') then
        v_bad := array_append(v_bad, 'anon_or_authenticated_history_select');
    end if;
    if exists (
        select 1 from aclexplode(coalesce((select relacl from pg_class where oid = 'public.player_gameweek_history'::regclass), acldefault('r', (select relowner from pg_class where oid = 'public.player_gameweek_history'::regclass)))) x
         where x.grantee = 0 and x.privilege_type = 'SELECT'
    ) then
        v_bad := array_append(v_bad, 'public_history_select_acl');
    end if;
    if not has_table_privilege('service_role', 'public.player_gameweek_history', 'SELECT') then
        v_bad := array_append(v_bad, 'service_role_history_select_missing');
    end if;
    if exists (
        select 1 from pg_policies
         where schemaname = 'public'
           and tablename = 'player_gameweek_history'
    ) then
        v_bad := array_append(v_bad, 'history_policy_present');
    end if;
    if array_length(v_bad, 1) > 0 then
        raise exception 'HISTORY_READ_SCOPE_INVALID: %', array_to_string(v_bad, ',');
    end if;
end $$;

do $$
begin
    if not exists (
        select 1 from pg_policies
        where schemaname = 'public'
          and tablename = 'players'
          and policyname = 'hosted_read_players'
    ) then
        execute 'create policy hosted_read_players on public.players for select to anon, authenticated using (true)';
    end if;
    if not exists (
        select 1 from pg_policies
        where schemaname = 'public'
          and tablename = 'gameweeks'
          and policyname = 'hosted_read_gameweeks'
    ) then
        execute 'create policy hosted_read_gameweeks on public.gameweeks for select to anon, authenticated using (true)';
    end if;
    if not exists (
        select 1 from pg_policies
        where schemaname = 'public'
          and tablename = 'matches'
          and policyname = 'hosted_read_matches'
    ) then
        execute 'create policy hosted_read_matches on public.matches for select to anon, authenticated using (true)';
    end if;
    if not exists (
        select 1 from pg_policies
        where schemaname = 'public'
          and tablename = 'gameweek_byes'
          and policyname = 'hosted_read_gameweek_byes'
    ) then
        execute 'create policy hosted_read_gameweek_byes on public.gameweek_byes for select to anon, authenticated using (true)';
    end if;
end $$;

commit;