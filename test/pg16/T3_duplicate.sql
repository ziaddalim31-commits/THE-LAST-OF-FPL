-- Assert duplicate confirmation is idempotent.
\set ON_ERROR_STOP on
update public.gameweeks set finalized_at = now() - interval '25 hours' where gw_number = 11;
do $$
declare first_result jsonb; second_result jsonb;
begin
    first_result := public.test_apply_gameweek(11, '{"final":true,"data_checked":true,"stale":false,"updated_at":null}'::jsonb,
        '[{"player_a_id":1,"player_b_id":3},{"player_a_id":2,"player_b_id":4}]'::jsonb);
    second_result := public.test_apply_gameweek(11, '{"final":true,"data_checked":true,"stale":false,"updated_at":null}'::jsonb,
        '[{"player_a_id":1,"player_b_id":3},{"player_a_id":2,"player_b_id":4}]'::jsonb);
    if first_result->>'decision' <> 'APPLIED' or second_result->>'decision' <> 'ALREADY_APPLIED' then
        raise exception 'TEST_FAILED: decisions were %, %', first_result, second_result;
    end if;
    if (select count(*) from public.player_gameweek_history where gameweek_id=11) <> 4 then
        raise exception 'TEST_FAILED: duplicate history rows';
    end if;
    if (select hearts from public.players where id=2) <> 2 then
        raise exception 'TEST_FAILED: duplicate heart transition';
    end if;
end $$;
\echo 'T3 PASS: duplicate call did not repeat any state changes.'
