\set ON_ERROR_STOP on
begin;

select public.hosted_test_assert();

insert into public.players(id, name, status, hearts, is_infected, is_active) values
    (1, 'PLAYER 1', 'SAFE', 3, false, true),
    (2, 'PLAYER 2', 'SAFE', 3, false, true),
    (3, 'PLAYER 3', 'SAFE', 3, false, true),
    (4, 'PLAYER 4', 'SAFE', 3, false, true),
    (5, 'PLAYER 5', 'NORMAL', 3, false, false),
    (6, 'PLAYER 6', 'NORMAL', 3, false, false),
    (7, 'PLAYER 7', 'NORMAL', 3, false, false),
    (8, 'PLAYER 8', 'NORMAL', 3, false, false),
    (9, 'PLAYER 9', 'NORMAL', 3, false, false),
    (10, 'PLAYER 10', 'NORMAL', 3, false, false),
    (11, 'PLAYER 11', 'NORMAL', 3, false, false),
    (12, 'PLAYER 12', 'NORMAL', 3, false, false),
    (13, 'PLAYER 13', 'NORMAL', 3, false, false),
    (14, 'PLAYER 14', 'NORMAL', 3, false, false),
    (15, 'PLAYER 15', 'NORMAL', 3, false, false),
    (16, 'PLAYER 16', 'NORMAL', 3, false, false),
    (17, 'PLAYER 17', 'NORMAL', 3, false, false),
    (18, 'PLAYER 18', 'NORMAL', 3, false, false),
    (19, 'PLAYER 19', 'NORMAL', 3, false, false),
    (20, 'PLAYER 20', 'NORMAL', 3, false, false),
    (21, 'PLAYER 21', 'NORMAL', 3, false, false),
    (22, 'PLAYER 22', 'NORMAL', 3, false, false),
    (23, 'PLAYER 23', 'NORMAL', 3, false, false),
    (24, 'PLAYER 24', 'NORMAL', 3, false, false)
on conflict (id) do nothing;

insert into public.gameweeks(id, gw_number, chapter, status, finalized_at, applied_preview_token) values
    (12, 12, 'CHAPTER II — THE INFECTION', 'PENDING', now() - interval '25 hours', null),
    (13, 13, 'CHAPTER II — THE INFECTION', 'PENDING', null, null)
on conflict (gw_number) do nothing;

insert into public.matches(id, gameweek_id, player_a_id, player_b_id, status) values
    (103, 12, 1, 2, 'PENDING'),
    (104, 12, 3, 4, 'PENDING')
on conflict (id) do nothing;

select setval(
    pg_get_serial_sequence('public.players', 'id'),
    coalesce((select max(id) from public.players), 1),
    exists (select 1 from public.players)
);
select setval(
    pg_get_serial_sequence('public.gameweeks', 'id'),
    coalesce((select max(id) from public.gameweeks), 1),
    exists (select 1 from public.gameweeks)
);
select setval(
    pg_get_serial_sequence('public.matches', 'id'),
    coalesce((select max(id) from public.matches), 1),
    exists (select 1 from public.matches)
);
select setval(
    pg_get_serial_sequence('public.gameweek_byes', 'id'),
    coalesce((select max(id) from public.gameweek_byes), 1),
    exists (select 1 from public.gameweek_byes)
);
select setval(
    pg_get_serial_sequence('public.player_gameweek_history', 'id'),
    coalesce((select max(id) from public.player_gameweek_history), 1),
    exists (select 1 from public.player_gameweek_history)
);

do $$
declare
    v_players integer;
    v_active integer;
    v_gw12 integer;
    v_gw13 integer;
    v_gw14 integer;
    v_matches integer;
    v_byes integer;
begin
    select count(*) into v_players from public.players;
    select count(*) into v_active from public.players where is_active = true;
    select count(*) into v_gw12 from public.gameweeks where gw_number = 12;
    select count(*) into v_gw13 from public.gameweeks where gw_number = 13;
    select count(*) into v_gw14 from public.gameweeks where gw_number in (14, 15);
    select count(*) into v_matches from public.matches where gameweek_id = 12;
    select count(*) into v_byes from public.gameweek_byes where gameweek_id = 12;

    if v_players <> 24 then raise exception 'SEED_FAIL: expected 24 players, found %', v_players; end if;
    if v_active <> 4 then raise exception 'SEED_FAIL: expected 4 active players, found %', v_active; end if;
    if v_gw12 <> 1 or v_gw13 <> 1 then raise exception 'SEED_FAIL: GW12/GW13 missing'; end if;
    if v_gw14 <> 0 then raise exception 'SEED_FAIL: GW14/GW15 must not exist'; end if;
    if v_matches <> 2 then raise exception 'SEED_FAIL: expected 2 GW12 matches, found %', v_matches; end if;
    if v_byes <> 0 then raise exception 'SEED_FAIL: expected no GW12 byes'; end if;
end $$;

commit;