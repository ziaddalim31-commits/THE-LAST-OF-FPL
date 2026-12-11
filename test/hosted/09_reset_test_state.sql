\set ON_ERROR_STOP on
begin;

select public.hosted_test_assert();

truncate table public.player_gameweek_history,
           public.gameweek_byes,
           public.matches,
           public.gameweeks,
           public.players
restart identity cascade;

commit;