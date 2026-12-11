-- Assert unstable FPL flags cannot stamp or apply results.
\set ON_ERROR_STOP on
update public.gameweeks set finalized_at = null where gw_number = 11;
do $$
declare r jsonb;
begin
    r := public.test_apply_gameweek(11,
        '{"final":false,"data_checked":true,"stale":false,"updated_at":null}'::jsonb,
        null::jsonb, null, false, true, false);
    if r->>'decision' <> 'NOT_FINAL' then raise exception 'TEST_FAILED: expected NOT_FINAL, got %', r; end if;
    if (select finalized_at from public.gameweeks where gw_number=11) is not null then
        raise exception 'TEST_FAILED: unstable snapshot stamped finalized_at';
    end if;
end $$;
update public.gameweeks set finalized_at = now() - interval '25 hours' where gw_number = 11;
do $$
declare r jsonb;
begin
    r := public.test_apply_gameweek(11,
        '{"final":true,"data_checked":true,"stale":true,"updated_at":null}'::jsonb,
        null::jsonb, null, true, true, true);
    if r->>'decision' <> 'DATA_NOT_READY' then raise exception 'TEST_FAILED: expected DATA_NOT_READY, got %', r; end if;
    if (select upper(status) from public.gameweeks where gw_number=11) <> 'PENDING' then
        raise exception 'TEST_FAILED: stale call wrote results';
    end if;
end $$;
\echo 'T5 PASS: unstable data did not stamp or apply results.'
