-- Assert GW14 completes without creating GW15.
\set ON_ERROR_STOP on
insert into public.gameweeks(id,gw_number,chapter,status) values (14,14,'CHAPTER II — THE INFECTION','PENDING')
on conflict (gw_number) do nothing;
insert into public.matches(id,gameweek_id,player_a_id,player_b_id,status)
select 201,id,1,2,'PENDING' from public.gameweeks where gw_number=14 on conflict do nothing;
insert into public.matches(id,gameweek_id,player_a_id,player_b_id,status)
select 202,id,3,4,'PENDING' from public.gameweeks where gw_number=14 on conflict do nothing;
update public.gameweeks set finalized_at = now() - interval '25 hours' where gw_number=14;
do $$
declare r jsonb;
begin
    r := public.test_apply_gameweek(14, '{"final":true,"data_checked":true,"stale":false,"updated_at":null}'::jsonb, null::jsonb);
    if r->>'decision' <> 'APPLIED' or (r->>'next_gameweek_created')::boolean is distinct from false then
        raise exception 'TEST_FAILED: unexpected GW14 result %', r;
    end if;
    if exists(select 1 from public.gameweeks where gw_number=15) then
        raise exception 'TEST_FAILED: GW15 was created';
    end if;
end $$;
\echo 'T6 PASS: GW14 completed and GW15 does not exist.'
