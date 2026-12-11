-- Corrupt current-round fixture participation must reject before any writes.
\set ON_ERROR_STOP on
update public.gameweeks set finalized_at = now() - interval '25 hours' where gw_number=11;
update public.matches set player_b_id = 3 where id = 101;
do $$
declare v_error text;
begin
    begin
        perform public.test_apply_gameweek(11,
            '{"final":true,"data_checked":true,"stale":false,"updated_at":null}'::jsonb,
            '[{"player_a_id":1,"player_b_id":3},{"player_a_id":2,"player_b_id":4}]'::jsonb);
        raise exception 'TEST_FAILED: duplicated current participant was accepted';
    exception when others then
        get stacked diagnostics v_error = message_text;
        if v_error <> 'CURRENT_FIXTURE_DUPLICATE_PARTICIPATION' then raise; end if;
    end;
    if (select upper(status) from public.gameweeks where gw_number=11) <> 'PENDING' or
       (select count(*) from public.player_gameweek_history where gameweek_id=11) <> 0 or
       (select count(*) from public.matches where gameweek_id=11 and upper(status)='COMPLETED') <> 0 then
        raise exception 'TEST_FAILED: bad current roster caused writes';
    end if;
end $$;
update public.matches set player_b_id = 2 where id = 101;
delete from public.matches where id = 102;
do $$
declare v_error text;
begin
    begin
        perform public.test_apply_gameweek(11,
            '{"final":true,"data_checked":true,"stale":false,"updated_at":null}'::jsonb,
            '[{"player_a_id":1,"player_b_id":3},{"player_a_id":2,"player_b_id":4}]'::jsonb);
        raise exception 'TEST_FAILED: omitted current-round players were accepted';
    exception when others then
        get stacked diagnostics v_error = message_text;
        if v_error <> 'CURRENT_FIXTURE_ROSTER_INVALID' then raise; end if;
    end;
    if (select upper(status) from public.gameweeks where gw_number=11) <> 'PENDING' or
       (select count(*) from public.player_gameweek_history where gameweek_id=11) <> 0 then
        raise exception 'TEST_FAILED: bad current bye count caused result writes';
    end if;
end $$;
update public.players set hearts=0, is_active=false, status='ELIMINATED' where id=4;
insert into public.gameweek_byes(gameweek_id,player_id)
select id,3 from public.gameweeks where gw_number=11;
delete from public.gameweek_byes where gameweek_id=(select id from public.gameweeks where gw_number=11);
do $$
declare v_error text;
begin
    begin
        perform public.test_apply_gameweek(11,
            '{"final":true,"data_checked":true,"stale":false,"updated_at":null}'::jsonb,
            '[{"player_a_id":1,"player_b_id":2}]'::jsonb);
        raise exception 'TEST_FAILED: missing current-round bye was accepted';
    exception when others then
        get stacked diagnostics v_error = message_text;
        if v_error <> 'CURRENT_FIXTURE_ROSTER_INVALID' then raise; end if;
    end;
    if (select upper(status) from public.gameweeks where gw_number=11) <> 'PENDING' or
       (select count(*) from public.player_gameweek_history where gameweek_id=11) <> 0 then
        raise exception 'TEST_FAILED: bad current bye count caused result writes';
    end if;
end $$;
\echo 'T16 PASS: duplicate participation, incomplete coverage, and missing bye are rejected before writes.'
