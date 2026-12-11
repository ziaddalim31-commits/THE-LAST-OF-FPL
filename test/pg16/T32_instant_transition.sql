-- T32 (TEST env only; fpl_test @ 127.0.0.1:5434): instant transition.
-- Proves, with the 24h hold removed:
--   * GW12 -> GW13 immediately (APPLIED, GW13 + 2 fixtures created).
--   * GW13 -> GW14 immediately.
--   * GW14 completes and never creates GW15.
--   * Re-confirming GW12 is idempotent (ALREADY_APPLIED, no double history).
--   * Non-final FPL data is rejected (NOT_FINAL) and applies nothing.
-- NOTE: This file was authored but NOT executed by the author (no DB access).
--       Run it manually against the local TEST database only.
\set ON_ERROR_STOP on

do $$
declare
    v_chapter text := 'CHAPTER II — THE INFECTION';
    v_gw12 bigint; v_gw13 bigint; v_gw14 bigint;
    v_m12a bigint; v_m12b bigint; v_m13a bigint; v_m13b bigint; v_m14a bigint; v_m14b bigint;
    v_meta jsonb := '{"final":true,"data_checked":true,"stale":false,"updated_at":null}'::jsonb;
    v_res12 jsonb; v_res13 jsonb; v_res14 jsonb;
    v_upd12 jsonb; v_upd13 jsonb; v_upd14 jsonb;
    v_fix13 jsonb := '[{"player_a_id":1,"player_b_id":3},{"player_a_id":2,"player_b_id":4}]'::jsonb;
    v_fix14 jsonb := '[{"player_a_id":1,"player_b_id":4},{"player_a_id":2,"player_b_id":3}]'::jsonb;
    v_tok text; v_r jsonb;
begin
    -- Seed GW12 + its two matches (players 1-4 active).
    insert into public.gameweeks(id,gw_number,chapter,status) values (12,12,v_chapter,'PENDING')
        on conflict (gw_number) do nothing;
    insert into public.matches(id,gameweek_id,player_a_id,player_b_id,status)
        select 103,id,1,2,'PENDING' from public.gameweeks where gw_number=12 on conflict do nothing;
    insert into public.matches(id,gameweek_id,player_a_id,player_b_id,status)
        select 104,id,3,4,'PENDING' from public.gameweeks where gw_number=12 on conflict do nothing;
    select id into v_gw12 from public.gameweeks where gw_number=12;
    select id into v_m12a from public.matches where gameweek_id=v_gw12 and player_a_id=1;
    select id into v_m12b from public.matches where gameweek_id=v_gw12 and player_a_id=3;

    v_upd12 := '[
      {"player_id":1,"status":"SAFE","hearts":3,"is_infected":false,"is_active":true,"before":{"status":"SAFE","hearts":3,"is_infected":false,"is_active":true}},
      {"player_id":2,"status":"NORMAL","hearts":2,"is_infected":false,"is_active":true,"before":{"status":"SAFE","hearts":3,"is_infected":false,"is_active":true}},
      {"player_id":3,"status":"NORMAL","hearts":2,"is_infected":false,"is_active":true,"before":{"status":"SAFE","hearts":3,"is_infected":false,"is_active":true}},
      {"player_id":4,"status":"SAFE","hearts":3,"is_infected":false,"is_active":true,"before":{"status":"SAFE","hearts":3,"is_infected":false,"is_active":true}}
    ]'::jsonb;
    v_res12 := jsonb_build_array(
        jsonb_build_object('match_id',v_m12a,'points_a',50,'points_b',40,'winner_id',1,'winner_method','FPL_POINTS','tiebreak',null),
        jsonb_build_object('match_id',v_m12b,'points_a',30,'points_b',35,'winner_id',4,'winner_method','FPL_POINTS','tiebreak',null));

    -- 1) NON-FINAL first: must be NOT_FINAL and apply nothing.
    v_tok := public.create_gameweek_preview_token(jsonb_build_object(
        'gameweek_id',v_gw12,'results',v_res12,'player_updates',v_upd12,
        'fpl_final',true,'fpl_data_checked',true,'fpl_stale',true,
        'fpl_mapping','{}'::jsonb,'snapshot_meta','{"final":true,"data_checked":true,"stale":true,"updated_at":null}'::jsonb,
        'fixtures',v_fix13,'bye_player_id',null));
    v_r := public.apply_gameweek(v_gw12,v_res12,v_upd12,true,true,true,v_tok,'{}'::jsonb,
        '{"final":true,"data_checked":true,"stale":true,"updated_at":null}'::jsonb,v_fix13,null);
    if v_r->>'decision' <> 'NOT_FINAL' then
        raise exception 'T32_FAIL: non-final expected NOT_FINAL, got %', v_r;
    end if;
    if (select upper(status) from public.gameweeks where gw_number=12) <> 'PENDING' then
        raise exception 'T32_FAIL: NOT_FINAL changed GW12 status';
    end if;

    -- 2) GW12 -> GW13 immediately.
    v_tok := public.create_gameweek_preview_token(jsonb_build_object(
        'gameweek_id',v_gw12,'results',v_res12,'player_updates',v_upd12,
        'fpl_final',true,'fpl_data_checked',true,'fpl_stale',false,
        'fpl_mapping','{}'::jsonb,'snapshot_meta',v_meta,'fixtures',v_fix13,'bye_player_id',null));
    v_r := public.apply_gameweek(v_gw12,v_res12,v_upd12,true,true,false,v_tok,'{}'::jsonb,v_meta,v_fix13,null);
    if v_r->>'decision' <> 'APPLIED' then
        raise exception 'T32_FAIL: GW12 expected APPLIED, got %', v_r;
    end if;
    select id into v_gw13 from public.gameweeks where gw_number=13;
    if v_gw13 is null then raise exception 'T32_FAIL: GW13 not created immediately'; end if;
    if (select count(*) from public.matches where gameweek_id=v_gw13) <> 2 then
        raise exception 'T32_FAIL: GW13 fixtures != 2';
    end if;

    -- 3) Idempotency: re-confirm GW12 applies nothing twice.
    v_r := public.apply_gameweek(v_gw12,v_res12,v_upd12,true,true,false,v_tok,'{}'::jsonb,v_meta,v_fix13,null);
    if v_r->>'decision' <> 'ALREADY_APPLIED' then
        raise exception 'T32_FAIL: GW12 re-confirm expected ALREADY_APPLIED, got %', v_r;
    end if;
    if (select count(*) from public.player_gameweek_history where gameweek_id=v_gw12) <> 4 then
        raise exception 'T32_FAIL: duplicate history rows for GW12';
    end if;

    -- 4) GW13 -> GW14 immediately.
    select id into v_m13a from public.matches where gameweek_id=v_gw13 and least(player_a_id,player_b_id)=1 and greatest(player_a_id,player_b_id)=3;
    select id into v_m13b from public.matches where gameweek_id=v_gw13 and least(player_a_id,player_b_id)=2 and greatest(player_a_id,player_b_id)=4;
    v_upd13 := '[
      {"player_id":1,"status":"NORMAL","hearts":3,"is_infected":false,"is_active":true,"before":{"status":"SAFE","hearts":3,"is_infected":false,"is_active":true}},
      {"player_id":2,"status":"DANGER","hearts":2,"is_infected":false,"is_active":true,"before":{"status":"NORMAL","hearts":2,"is_infected":false,"is_active":true}},
      {"player_id":3,"status":"DANGER","hearts":2,"is_infected":false,"is_active":true,"before":{"status":"NORMAL","hearts":2,"is_infected":false,"is_active":true}},
      {"player_id":4,"status":"NORMAL","hearts":3,"is_infected":false,"is_active":true,"before":{"status":"SAFE","hearts":3,"is_infected":false,"is_active":true}}
    ]'::jsonb;
    v_res13 := jsonb_build_array(
        jsonb_build_object('match_id',v_m13a,'points_a',50,'points_b',40,'winner_id',1,'winner_method','FPL_POINTS','tiebreak',null),
        jsonb_build_object('match_id',v_m13b,'points_a',30,'points_b',35,'winner_id',4,'winner_method','FPL_POINTS','tiebreak',null));
    v_tok := public.create_gameweek_preview_token(jsonb_build_object(
        'gameweek_id',v_gw13,'results',v_res13,'player_updates',v_upd13,
        'fpl_final',true,'fpl_data_checked',true,'fpl_stale',false,
        'fpl_mapping','{}'::jsonb,'snapshot_meta',v_meta,'fixtures',v_fix14,'bye_player_id',null));
    v_r := public.apply_gameweek(v_gw13,v_res13,v_upd13,true,true,false,v_tok,'{}'::jsonb,v_meta,v_fix14,null);
    if v_r->>'decision' <> 'APPLIED' then
        raise exception 'T32_FAIL: GW13 expected APPLIED, got %', v_r;
    end if;
    select id into v_gw14 from public.gameweeks where gw_number=14;
    if v_gw14 is null then raise exception 'T32_FAIL: GW14 not created immediately'; end if;
    if (select count(*) from public.matches where gameweek_id=v_gw14) <> 2 then
        raise exception 'T32_FAIL: GW14 fixtures != 2';
    end if;

    -- 5) GW14 completes and never creates GW15.
    select id into v_m14a from public.matches where gameweek_id=v_gw14 and least(player_a_id,player_b_id)=1 and greatest(player_a_id,player_b_id)=4;
    select id into v_m14b from public.matches where gameweek_id=v_gw14 and least(player_a_id,player_b_id)=2 and greatest(player_a_id,player_b_id)=3;
    v_upd14 := '[
      {"player_id":1,"status":"DANGER","hearts":3,"is_infected":false,"is_active":true,"before":{"status":"NORMAL","hearts":3,"is_infected":false,"is_active":true}},
      {"player_id":2,"status":"DANGER","hearts":1,"is_infected":false,"is_active":true,"before":{"status":"DANGER","hearts":2,"is_infected":false,"is_active":true}},
      {"player_id":3,"status":"DANGER","hearts":2,"is_infected":false,"is_active":true,"before":{"status":"DANGER","hearts":2,"is_infected":false,"is_active":true}},
      {"player_id":4,"status":"DANGER","hearts":3,"is_infected":false,"is_active":true,"before":{"status":"NORMAL","hearts":3,"is_infected":false,"is_active":true}}
    ]'::jsonb;
    v_res14 := jsonb_build_array(
        jsonb_build_object('match_id',v_m14a,'points_a',50,'points_b',40,'winner_id',1,'winner_method','FPL_POINTS','tiebreak',null),
        jsonb_build_object('match_id',v_m14b,'points_a',30,'points_b',35,'winner_id',3,'winner_method','FPL_POINTS','tiebreak',null));
    v_tok := public.create_gameweek_preview_token(jsonb_build_object(
        'gameweek_id',v_gw14,'results',v_res14,'player_updates',v_upd14,
        'fpl_final',true,'fpl_data_checked',true,'fpl_stale',false,
        'fpl_mapping','{}'::jsonb,'snapshot_meta',v_meta,'fixtures',null,'bye_player_id',null));
    v_r := public.apply_gameweek(v_gw14,v_res14,v_upd14,true,true,false,v_tok,'{}'::jsonb,v_meta,null,null);
    if v_r->>'decision' <> 'APPLIED' then
        raise exception 'T32_FAIL: GW14 expected APPLIED, got %', v_r;
    end if;
    if (v_r->>'next_gameweek_created')::boolean is not false then
        raise exception 'T32_FAIL: GW14 reported next_gameweek_created=true';
    end if;
    if exists (select 1 from public.gameweeks where gw_number=15) then
        raise exception 'T32_FAIL: GW15 was created';
    end if;

    -- Hearts/infection/status sanity (rules unchanged): GW14 hearts 3/1/1/3, none infected.
    if (select hearts from public.players where id=2) <> 1
       or (select hearts from public.players where id=3) <> 2
       or exists (select 1 from public.players where is_infected) then
        raise exception 'T32_FAIL: hearts/infection rules changed';
    end if;
end $$;
\echo 'T32 PASS: GW12->GW13->GW14 immediate; no GW15; idempotent; NOT_FINAL blocked; hearts/infection intact.'