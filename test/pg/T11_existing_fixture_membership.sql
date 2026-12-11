-- Existing fixture validation must reject a non-active replacement player.
\set ON_ERROR_STOP on
insert into public.players(id,name,status,hearts,is_infected,is_active)
values (5,'Inactive','ELIMINATED',0,false,false) on conflict (id) do nothing;
insert into public.gameweeks(id,gw_number,chapter,status)
values (12,12,'CHAPTER II — THE INFECTION','PENDING') on conflict (gw_number) do nothing;
insert into public.matches(id,gameweek_id,player_a_id,player_b_id,status)
select 311,id,1,3,'PENDING' from public.gameweeks where gw_number=12 on conflict do nothing;
insert into public.matches(id,gameweek_id,player_a_id,player_b_id,status)
select 312,id,2,5,'PENDING' from public.gameweeks where gw_number=12 on conflict do nothing;
update public.gameweeks set finalized_at=now()-interval '25 hours' where gw_number=11;
do $$
declare v_error text;
begin
    begin
        perform public.test_apply_gameweek(11,
            '{"final":true,"data_checked":true,"stale":false,"updated_at":null}'::jsonb,
            '[{"player_a_id":1,"player_b_id":3},{"player_a_id":2,"player_b_id":5}]'::jsonb);
        raise exception 'TEST_FAILED: inactive player was accepted in existing fixtures';
    exception when others then
        get stacked diagnostics v_error = message_text;
        if v_error <> 'FIXTURE_PLAYER_INVALID' then raise; end if;
    end;
    if (select upper(status) from public.gameweeks where gw_number=11) <> 'PENDING' or
       (select count(*) from public.player_gameweek_history where gameweek_id=11) <> 0 then
        raise exception 'TEST_FAILED: invalid existing fixtures allowed partial confirmation';
    end if;
end $$;
\echo 'T11 PASS: invalid existing fixture roster rolls back the result transaction.'
