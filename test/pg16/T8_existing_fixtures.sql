-- Existing schedules are accepted only when they exactly match the signed
-- preview and cover the post-result active roster without same-chapter rematches.
\set ON_ERROR_STOP on
update public.gameweeks set finalized_at = now() - interval '25 hours' where gw_number = 11;
insert into public.gameweeks(id,gw_number,chapter,status) values (12,12,'CHAPTER II — THE INFECTION','PENDING')
on conflict (gw_number) do nothing;
insert into public.matches(id,gameweek_id,player_a_id,player_b_id,status)
select 301,id,1,3,'PENDING' from public.gameweeks where gw_number=12 on conflict do nothing;
insert into public.matches(id,gameweek_id,player_a_id,player_b_id,status)
select 302,id,2,4,'PENDING' from public.gameweeks where gw_number=12 on conflict do nothing;
do $$
declare r jsonb;
begin
    r := public.test_apply_gameweek(11, '{"final":true,"data_checked":true,"stale":false,"updated_at":null}'::jsonb,
        '[{"player_a_id":1,"player_b_id":3},{"player_a_id":2,"player_b_id":4}]'::jsonb);
    if r->>'decision' <> 'APPLIED' then raise exception 'TEST_FAILED: existing complete fixtures rejected: %', r; end if;
    if (select count(*) from public.matches where gameweek_id=12) <> 2 then
        raise exception 'TEST_FAILED: existing fixtures duplicated or lost';
    end if;
end $$;
\echo 'T8 PASS: exact existing schedule validated and preserved without duplicates.'
