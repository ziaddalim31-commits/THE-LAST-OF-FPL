-- Assert a fixture failure rolls back every result/history/player write.
\set ON_ERROR_STOP on
update public.gameweeks set finalized_at = now() - interval '25 hours' where gw_number = 11;
do $$
declare v_error text;
        v_hold timestamptz;
begin
    select finalized_at into v_hold from public.gameweeks where gw_number=11;
    begin
        perform public.test_apply_gameweek(11, '{"final":true,"data_checked":true,"stale":false,"updated_at":null}'::jsonb, null::jsonb);
        raise exception 'TEST_FAILED: expected FIXTURES_REQUIRED';
    exception when others then
        get stacked diagnostics v_error = message_text;
        if v_error not like 'FIXTURES_REQUIRED:%' then raise; end if;
    end;
    if (select upper(status) from public.gameweeks where gw_number=11) <> 'PENDING' then
        raise exception 'TEST_FAILED: status changed after rollback';
    end if;
    if (select count(*) from public.player_gameweek_history where gameweek_id=11) <> 0 then
        raise exception 'TEST_FAILED: history persisted after rollback';
    end if;
    if (select count(*) from public.matches where gameweek_id=11 and upper(status)='COMPLETED') <> 0 then
        raise exception 'TEST_FAILED: match results persisted after rollback';
    end if;
    if (select hearts from public.players where id=2) <> 3 then
        raise exception 'TEST_FAILED: player state persisted after rollback';
    end if;
    if (select finalized_at from public.gameweeks where gw_number=11) is distinct from v_hold then
        raise exception 'TEST_FAILED: finalized_at was not preserved';
    end if;
    if exists (select 1 from public.gameweeks where gw_number=12) then
        raise exception 'TEST_FAILED: next gameweek insert persisted after rollback';
    end if;
end $$;
\echo 'T2 PASS: error rolled back all writes and preserved the hold timestamp.'
