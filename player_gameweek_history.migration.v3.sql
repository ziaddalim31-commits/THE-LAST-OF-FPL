-- =============================================================================
-- THE LAST OF FPL — Reviewed minimal-risk migration (v3)
-- File: player_gameweek_history.migration.v3.sql
-- -----------------------------------------------------------------------------
-- Provenance:
--   Derived from the audited working-tree implementation in
--   player_gameweek_history.sql (the 535-line audited rewrite). That file is
--   UNCOMMITTED and was not approved as a unit, so this separate, commented,
--   preflight-guarded migration is provided instead. The original file is left
--   untouched.
--
-- v3 changes vs v2 (only these; function bodies and tournament rules unchanged):
--   * Section 1.4: attname array comparison now casts elements explicitly to text:
--       array_agg(a.attname::text order by a.attname::text)
--         = ARRAY['gameweek_id','player_id']::text[]
--   * Section 2: both EXACT single-column UNIQUE (gw_number) existence checks now
--     also require `and not c.condeferrable`, so a deferrable constraint (which
--     cannot be used by ON CONFLICT (gw_number)) is not accepted.
--
-- Transaction note (v3 — explicit atomic wrapper):
--   The entire executable body is now wrapped in an explicit BEGIN ... COMMIT so
--   that the whole migration is ONE transaction regardless of the client. The
--   Supabase SQL Editor runs in autocommit and does NOT wrap scripts itself, so
--   without this wrapper each top-level statement would commit independently and
--   a late failure (e.g. in Section 4) would leave Sections 1-3 already applied.
--   With BEGIN/COMMIT: any unhandled RAISE EXCEPTION aborts the transaction and
--   the server rolls back ALL DDL/DML (PostgreSQL DDL is transactional). Nothing
--   in this file is non-transactional (no CREATE DATABASE / VACUUM / CREATE INDEX
--   CONCURRENTLY / ALTER TYPE ADD VALUE), so the wrapper is safe.
--   Residual client caveat: if a client already opened its own transaction, the
--   BEGIN is a harmless "already in transaction" notice and the COMMIT would close
--   that outer transaction early; the Supabase SQL Editor does not do this.
--
-- What this migration does:
--   * Ensures the player_gameweek_history table/columns/constraints/index/RLS.
--   * Ensures matches.winner_method / matches.tiebreak exist.
--   * Ensures gameweeks.gw_number is NOT NULL and unique (guarded, exact).
--   * (Re)creates confirm_gameweek_results and save_gameweek_fixtures with the
--     full audited validation, atomic-save logic, and security hardening.
--   * confirm_gameweek_results creates the NEXT pending gameweek at runtime
--     (GW12 -> GW13, GW13 -> GW14) and NEVER creates GW15 (v_gw_number < 14).
--
-- What this migration does NOT do (by design):
--   * It does NOT insert GW12, GW13, or GW14. GW13/GW14 are created only after
--     a successful confirmation of the previous gameweek.
--   * It does NOT modify or delete any existing gameweek, match, bye, player,
--     or history row.
--   * It does NOT touch GW12 (id 14, PENDING) or its already-saved fixtures.
--
-- Safety:
--   * Idempotent: every DDL is guarded (IF NOT EXISTS / pg_constraint checks).
--   * Read-only preflight (Section 0) fails safely if assumptions are not met.
--   * No validation is removed for brevity; nothing is omitted unless it is
--     provably already satisfied (see the reasoning notes at the bottom).
-- =============================================================================


-- =============================================================================
-- ATOMIC TRANSACTION WRAPPER (v3)
-- Every statement below runs inside this single transaction. Any unhandled
-- exception aborts it and rolls back ALL changes (DDL + function definitions).
-- =============================================================================
begin;


-- =============================================================================
-- SECTION 0 — PREFLIGHT (read-only; raises on unmet assumptions)
-- Ensures the structural + data assumptions this migration relies on. Runs no
-- writes. If any critical assumption is false, the migration aborts before any
-- DDL/DML is applied.
-- =============================================================================
do $$
begin
    -- 0.1 Required tables must exist.
    if to_regclass('public.players') is null then
        raise exception 'PREFLIGHT_MISSING_TABLE: public.players';
    end if;
    if to_regclass('public.gameweeks') is null then
        raise exception 'PREFLIGHT_MISSING_TABLE: public.gameweeks';
    end if;
    if to_regclass('public.matches') is null then
        raise exception 'PREFLIGHT_MISSING_TABLE: public.matches';
    end if;
    if to_regclass('public.gameweek_byes') is null then
        raise exception 'PREFLIGHT_MISSING_TABLE: public.gameweek_byes';
    end if;

    -- 0.2 Required columns must exist (the functions depend on them).
    if not exists (
        select 1 from information_schema.columns
        where table_schema='public' and table_name='players'
          and column_name in ('status','hearts','is_infected','is_active')
        group by table_name having count(*) = 4
    ) then
        raise exception 'PREFLIGHT_PLAYERS_COLUMNS_MISSING: need status, hearts, is_infected, is_active';
    end if;
    if not exists (
        select 1 from information_schema.columns
        where table_schema='public' and table_name='gameweeks'
          and column_name in ('gw_number','chapter','status')
        group by table_name having count(*) = 3
    ) then
        raise exception 'PREFLIGHT_GAMEWEEKS_COLUMNS_MISSING: need gw_number, chapter, status';
    end if;
    if not exists (
        select 1 from information_schema.columns
        where table_schema='public' and table_name='matches'
          and column_name in ('gameweek_id','player_a_id','player_b_id','status')
        group by table_name having count(*) = 4
    ) then
        raise exception 'PREFLIGHT_MATCHES_COLUMNS_MISSING: need gameweek_id, player_a_id, player_b_id, status';
    end if;
    if not exists (
        select 1 from information_schema.columns
        where table_schema='public' and table_name='gameweek_byes'
          and column_name in ('gameweek_id','player_id')
        group by table_name having count(*) = 2
    ) then
        raise exception 'PREFLIGHT_GAMEWEEK_BYES_COLUMNS_MISSING: need gameweek_id, player_id';
    end if;

    -- 0.3 GW12 must currently be the pending target (do not create GW13/14 now).
    if not exists (
        select 1 from public.gameweeks
        where gw_number = 12 and upper(status) = 'PENDING'
    ) then
        raise exception 'PREFLIGHT_GW12_NOT_PENDING: expected gw_number=12 to be PENDING';
    end if;

    -- 0.4 GW12 must already have fixtures (so this migration never re-creates them).
    --     Informational only: absence is not fatal, but is reported.
    if not exists (select 1 from public.matches where gameweek_id = (select id from public.gameweeks where gw_number = 12))
       and not exists (select 1 from public.gameweek_byes where gameweek_id = (select id from public.gameweeks where gw_number = 12)) then
        raise notice 'PREFLIGHT_GW12_NO_FIXTURES: GW12 has no saved matches/bye (expected to already exist)';
    end if;

    -- 0.5 Chapter II ends at GW14: warn (do not fail) if a GW15 already exists.
    if exists (select 1 from public.gameweeks where gw_number = 15) then
        raise notice 'PREFLIGHT_GW15_EXISTS: a GW15 row already exists; this migration will not create or modify it';
    end if;
end
$$;


-- =============================================================================
-- SECTION 1 — player_gameweek_history: table, columns, constraints, index, RLS
-- All statements are idempotent. Existing rows are never modified or deleted.
-- =============================================================================

-- 1.1 Fresh-install table definition (no-op if the table already exists).
create table if not exists public.player_gameweek_history (
    id bigint generated by default as identity primary key,
    gameweek_id bigint not null references public.gameweeks(id) on delete restrict,
    player_id bigint not null references public.players(id) on delete restrict,
    status_before text not null,
    status_after text not null,
    hearts_before integer not null check (hearts_before between 0 and 3),
    hearts_after integer not null check (hearts_after between 0 and 3),
    infected_before boolean not null,
    infected_after boolean not null,
    active_before boolean not null,
    active_after boolean not null,
    created_at timestamptz not null default now(),
    constraint player_gameweek_history_status_before_check
        check (status_before in ('SAFE', 'NORMAL', 'DANGER', 'ELIMINATED')),
    constraint player_gameweek_history_status_after_check
        check (status_after in ('SAFE', 'NORMAL', 'DANGER', 'ELIMINATED')),
    constraint player_gameweek_history_unique_player_gw
        unique (gameweek_id, player_id)
);

-- 1.2 Upgrade path: add snapshot columns to a pre-existing table if missing.
alter table public.player_gameweek_history
    add column if not exists status_before text,
    add column if not exists status_after text,
    add column if not exists hearts_before integer,
    add column if not exists hearts_after integer,
    add column if not exists infected_before boolean,
    add column if not exists infected_after boolean,
    add column if not exists active_before boolean,
    add column if not exists active_after boolean,
    add column if not exists created_at timestamptz not null default now();

-- 1.3 Legacy columns: some older installs have status/hearts as NOT NULL. They
--     are not written by new snapshot inserts, so relax them only when present.
do $$
begin
    if exists (select 1 from information_schema.columns where table_schema='public' and table_name='player_gameweek_history' and column_name='status') then
        execute 'alter table public.player_gameweek_history alter column status drop not null';
    end if;
    if exists (select 1 from information_schema.columns where table_schema='public' and table_name='player_gameweek_history' and column_name='hearts') then
        execute 'alter table public.player_gameweek_history alter column hearts drop not null';
    end if;
end
$$;

-- 1.4 Snapshot constraints on upgraded tables (guarded; NOT VALID so existing
--     legacy rows are not scanned). The unique constraint is added only when no
--     EXACT two-column unique (gameweek_id, player_id) exists and no duplicate
--     rows are present. A wider key (e.g. + created_at) is NOT treated as equal.
do $$
begin
    if not exists (select 1 from pg_constraint where conname='player_gameweek_history_status_before_check' and conrelid='public.player_gameweek_history'::regclass) then
        alter table public.player_gameweek_history add constraint player_gameweek_history_status_before_check check (status_before in ('SAFE','NORMAL','DANGER','ELIMINATED')) not valid;
    end if;
    if not exists (select 1 from pg_constraint where conname='player_gameweek_history_status_after_check' and conrelid='public.player_gameweek_history'::regclass) then
        alter table public.player_gameweek_history add constraint player_gameweek_history_status_after_check check (status_after in ('SAFE','NORMAL','DANGER','ELIMINATED')) not valid;
    end if;
    if not exists (
        select 1 from pg_constraint c
        where c.conrelid='public.player_gameweek_history'::regclass
          and c.contype='u'
          and array_length(c.conkey,1) = 2
          and (select array_agg(a.attname::text order by a.attname::text)
               from pg_attribute a
               where a.attrelid=c.conrelid and a.attnum = any(c.conkey)) = ARRAY['gameweek_id','player_id']::text[]
    ) then
        if not exists (select gameweek_id, player_id from public.player_gameweek_history group by gameweek_id, player_id having count(*) > 1) then
            alter table public.player_gameweek_history add constraint player_gameweek_history_unique_player_gw unique (gameweek_id, player_id);
        else
            raise exception 'DUPLICATE_HISTORY_ROWS: cannot add unique constraint';
        end if;
    end if;
end
$$;

-- 1.5 Snapshot NOT NULL + range constraints (guarded; NOT VALID).
do $$
begin
    if exists (select 1 from information_schema.columns where table_schema='public' and table_name='player_gameweek_history' and column_name='status_before' and is_nullable='YES') and not exists (select 1 from pg_constraint where conname='player_gameweek_history_status_before_not_null' and conrelid='public.player_gameweek_history'::regclass) then
        alter table public.player_gameweek_history add constraint player_gameweek_history_status_before_not_null check (status_before is not null) not valid;
    end if;
    if exists (select 1 from information_schema.columns where table_schema='public' and table_name='player_gameweek_history' and column_name='status_after' and is_nullable='YES') and not exists (select 1 from pg_constraint where conname='player_gameweek_history_status_after_not_null' and conrelid='public.player_gameweek_history'::regclass) then
        alter table public.player_gameweek_history add constraint player_gameweek_history_status_after_not_null check (status_after is not null) not valid;
    end if;
    if exists (select 1 from information_schema.columns where table_schema='public' and table_name='player_gameweek_history' and column_name='hearts_before' and is_nullable='YES') and not exists (select 1 from pg_constraint where conname='player_gameweek_history_hearts_before_not_null' and conrelid='public.player_gameweek_history'::regclass) then
        alter table public.player_gameweek_history add constraint player_gameweek_history_hearts_before_not_null check (hearts_before is not null) not valid;
    end if;
    if exists (select 1 from information_schema.columns where table_schema='public' and table_name='player_gameweek_history' and column_name='hearts_after' and is_nullable='YES') and not exists (select 1 from pg_constraint where conname='player_gameweek_history_hearts_after_not_null' and conrelid='public.player_gameweek_history'::regclass) then
        alter table public.player_gameweek_history add constraint player_gameweek_history_hearts_after_not_null check (hearts_after is not null) not valid;
    end if;
    if exists (select 1 from information_schema.columns where table_schema='public' and table_name='player_gameweek_history' and column_name='infected_before' and is_nullable='YES') and not exists (select 1 from pg_constraint where conname='player_gameweek_history_infected_before_not_null' and conrelid='public.player_gameweek_history'::regclass) then
        alter table public.player_gameweek_history add constraint player_gameweek_history_infected_before_not_null check (infected_before is not null) not valid;
    end if;
    if exists (select 1 from information_schema.columns where table_schema='public' and table_name='player_gameweek_history' and column_name='infected_after' and is_nullable='YES') and not exists (select 1 from pg_constraint where conname='player_gameweek_history_infected_after_not_null' and conrelid='public.player_gameweek_history'::regclass) then
        alter table public.player_gameweek_history add constraint player_gameweek_history_infected_after_not_null check (infected_after is not null) not valid;
    end if;
    if exists (select 1 from information_schema.columns where table_schema='public' and table_name='player_gameweek_history' and column_name='active_before' and is_nullable='YES') and not exists (select 1 from pg_constraint where conname='player_gameweek_history_active_before_not_null' and conrelid='public.player_gameweek_history'::regclass) then
        alter table public.player_gameweek_history add constraint player_gameweek_history_active_before_not_null check (active_before is not null) not valid;
    end if;
    if exists (select 1 from information_schema.columns where table_schema='public' and table_name='player_gameweek_history' and column_name='active_after' and is_nullable='YES') and not exists (select 1 from pg_constraint where conname='player_gameweek_history_active_after_not_null' and conrelid='public.player_gameweek_history'::regclass) then
        alter table public.player_gameweek_history add constraint player_gameweek_history_active_after_not_null check (active_after is not null) not valid;
    end if;
    if not exists (select 1 from pg_constraint where conname='player_gameweek_history_hearts_before_range' and conrelid='public.player_gameweek_history'::regclass) then
        alter table public.player_gameweek_history add constraint player_gameweek_history_hearts_before_range check (hearts_before between 0 and 3) not valid;
    end if;
    if not exists (select 1 from pg_constraint where conname='player_gameweek_history_hearts_after_range' and conrelid='public.player_gameweek_history'::regclass) then
        alter table public.player_gameweek_history add constraint player_gameweek_history_hearts_after_range check (hearts_after between 0 and 3) not valid;
    end if;
end
$$;

-- 1.6 Index + RLS (idempotent). RLS is enabled; no policies are added/changed
--     here (the existing "Public can read player history" anon SELECT policy is
--     left intact).
create index if not exists idx_player_gameweek_history_player on public.player_gameweek_history (player_id, gameweek_id);
alter table public.player_gameweek_history enable row level security;


-- =============================================================================
-- SECTION 2 — gameweeks.gw_number integrity (guarded, exact)
-- Fails safely on NULL/duplicate gw_number; adds NOT NULL + an EXACT single-column
-- unique (gw_number) only if valid; then asserts that exact unique exists before
-- ON CONFLICT (gw_number) is relied upon. Deferrable constraints are NOT accepted
-- (they cannot be used by ON CONFLICT (gw_number)).
-- =============================================================================
do $$
begin
    if exists (select 1 from public.gameweeks where gw_number is null) then
        raise exception 'NULL_GAMEWEEK_NUMBERS_EXIST';
    end if;
    if exists (select gw_number from public.gameweeks group by gw_number having count(*) > 1) then
        raise exception 'DUPLICATE_GAMEWEEK_NUMBERS: %',
            (select string_agg(gw_number::text, ', ' order by gw_number)
             from (select gw_number from public.gameweeks group by gw_number having count(*) > 1) d);
    end if;
    if not exists (select 1 from public.gameweeks where gw_number is null) then
        alter table public.gameweeks alter column gw_number set not null;
    end if;
    if not exists (
        select 1 from pg_constraint c
        where c.conrelid='public.gameweeks'::regclass
          and c.contype='u'
          and not c.condeferrable
          and array_length(c.conkey,1) = 1
          and (select a.attname from pg_attribute a
               where a.attrelid=c.conrelid and a.attnum=c.conkey[1]) = 'gw_number'
    ) then
        alter table public.gameweeks add constraint gameweeks_gw_number_unique unique (gw_number);
    end if;

    -- Prerequisite for ON CONFLICT (gw_number): an EXACT, non-deferrable
    -- single-column unique constraint on gw_number must now exist. Abort safely
    -- if it does not.
    if not exists (
        select 1 from pg_constraint c
        where c.conrelid='public.gameweeks'::regclass
          and c.contype='u'
          and not c.condeferrable
          and array_length(c.conkey,1) = 1
          and (select a.attname from pg_attribute a
               where a.attrelid=c.conrelid and a.attnum=c.conkey[1]) = 'gw_number'
    ) then
        raise exception 'GW_NUMBER_UNIQUE_MISSING: required for ON CONFLICT (gw_number)';
    end if;
end
$$;


-- =============================================================================
-- SECTION 3 — matches.winner_method / matches.tiebreak (idempotent)
-- =============================================================================
alter table public.matches
    add column if not exists winner_method text,
    add column if not exists tiebreak jsonb;


-- =============================================================================
-- SECTION 4 — confirm_gameweek_results (atomic confirm + history + next GW)
-- Full audited validation. Creates the next pending GW at runtime; the
-- `v_gw_number < 14` guard guarantees GW14 never creates GW15.
-- =============================================================================
create or replace function public.confirm_gameweek_results(
    p_gameweek_id bigint, p_results jsonb, p_player_updates jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog
as $$
declare
    v_gw_number integer;
    v_gw_chapter text;
    v_gameweek_status text;
    v_match_count integer;
    v_result_count integer;
    v_player_count integer;
    v_expected_player_count integer;
    v_history_count integer;
begin
    if jsonb_typeof(p_results) is distinct from 'array'
       or jsonb_typeof(p_player_updates) is distinct from 'array' then
        raise exception 'INVALID_CONFIRMATION_PAYLOAD';
    end if;

    if exists (
        select 1 from jsonb_array_elements(p_results) with ordinality as e(elem, ord)
        where case when jsonb_typeof(e.elem) is distinct from 'object' then true
                   when not (e.elem ? 'match_id' and e.elem ? 'points_a' and e.elem ? 'points_b' and e.elem ? 'winner_id' and e.elem ? 'winner_method') then true
                   when jsonb_typeof(e.elem->'match_id') is distinct from 'number' then true
                   when (e.elem->>'match_id')::numeric is distinct from trunc((e.elem->>'match_id')::numeric) then true
                   when (e.elem->>'match_id')::numeric <= 0 then true
                   when (e.elem->>'match_id')::numeric > 9223372036854775807::numeric then true
                   when jsonb_typeof(e.elem->'points_a') is distinct from 'number' then true
                   when (e.elem->>'points_a')::numeric is distinct from trunc((e.elem->>'points_a')::numeric) then true
                   when (e.elem->>'points_a')::numeric < 0 then true
                   when (e.elem->>'points_a')::numeric > 2147483647::numeric then true
                   when jsonb_typeof(e.elem->'points_b') is distinct from 'number' then true
                   when (e.elem->>'points_b')::numeric is distinct from trunc((e.elem->>'points_b')::numeric) then true
                   when (e.elem->>'points_b')::numeric < 0 then true
                   when (e.elem->>'points_b')::numeric > 2147483647::numeric then true
                   when jsonb_typeof(e.elem->'winner_id') is distinct from 'number' then true
                   when (e.elem->>'winner_id')::numeric is distinct from trunc((e.elem->>'winner_id')::numeric) then true
                   when (e.elem->>'winner_id')::numeric <= 0 then true
                   when (e.elem->>'winner_id')::numeric > 9223372036854775807::numeric then true
                   when jsonb_typeof(e.elem->'winner_method') is distinct from 'string' then true
                   when e.elem->>'winner_method' is null then true
                   when e.elem ? 'tiebreak' and nullif(e.elem->'tiebreak', 'null'::jsonb) is not null
                        and jsonb_typeof(e.elem->'tiebreak') is distinct from 'object' then true
                   else false end
    ) then
        raise exception 'INVALID_MATCH_RESULT_PAYLOAD';
    end if;

    if exists (
        select 1 from jsonb_array_elements(p_player_updates) with ordinality as e(elem, ord)
        where case when jsonb_typeof(e.elem) is distinct from 'object' then true
                   when not (e.elem ? 'player_id' and e.elem ? 'status' and e.elem ? 'hearts' and e.elem ? 'is_infected' and e.elem ? 'is_active' and e.elem ? 'before') then true
                   when jsonb_typeof(e.elem->'player_id') is distinct from 'number' then true
                   when (e.elem->>'player_id')::numeric is distinct from trunc((e.elem->>'player_id')::numeric) then true
                   when (e.elem->>'player_id')::numeric <= 0 then true
                   when (e.elem->>'player_id')::numeric > 9223372036854775807::numeric then true
                   when jsonb_typeof(e.elem->'status') is distinct from 'string' then true
                   when (e.elem->>'status') not in ('SAFE','NORMAL','DANGER') then true
                   when jsonb_typeof(e.elem->'hearts') is distinct from 'number' then true
                   when (e.elem->>'hearts')::numeric is distinct from trunc((e.elem->>'hearts')::numeric) then true
                   when (e.elem->>'hearts')::numeric < 0 then true
                   when (e.elem->>'hearts')::numeric > 3 then true
                   when jsonb_typeof(e.elem->'is_infected') is distinct from 'boolean' then true
                   when jsonb_typeof(e.elem->'is_active') is distinct from 'boolean' then true
                   when jsonb_typeof(e.elem->'before') is distinct from 'object' then true
                   when not (e.elem->'before' ? 'status' and e.elem->'before' ? 'hearts' and e.elem->'before' ? 'is_infected' and e.elem->'before' ? 'is_active') then true
                   when jsonb_typeof((e.elem->'before')->'status') is distinct from 'string' then true
                   when ((e.elem->'before')->>'status') not in ('SAFE','NORMAL','DANGER','ELIMINATED') then true
                   when jsonb_typeof((e.elem->'before')->'hearts') is distinct from 'number' then true
                   when ((e.elem->'before')->>'hearts')::numeric is distinct from trunc(((e.elem->'before')->>'hearts')::numeric) then true
                   when ((e.elem->'before')->>'hearts')::numeric < 0 then true
                   when ((e.elem->'before')->>'hearts')::numeric > 3 then true
                   when jsonb_typeof((e.elem->'before')->'is_infected') is distinct from 'boolean' then true
                   when jsonb_typeof((e.elem->'before')->'is_active') is distinct from 'boolean' then true
                   else false end
    ) then
        raise exception 'INVALID_PLAYER_UPDATE_PAYLOAD';
    end if;

    select gw_number, chapter, upper(status) into v_gw_number, v_gw_chapter, v_gameweek_status
      from public.gameweeks where id = p_gameweek_id for update;

    if not found then raise exception 'GAMEWEEK_NOT_FOUND'; end if;
    if v_gw_number is null then raise exception 'GAMEWEEK_NUMBER_REQUIRED'; end if;
    if v_gameweek_status is distinct from 'PENDING' then raise exception 'GAMEWEEK_NOT_PENDING'; end if;

    perform 1 from public.players
     where id in (select player_a_id from public.matches where gameweek_id = p_gameweek_id
                  union select player_b_id from public.matches where gameweek_id = p_gameweek_id
                  union select player_id from public.gameweek_byes where gameweek_id = p_gameweek_id)
     order by id for update;

    select count(*) into v_match_count from public.matches where gameweek_id = p_gameweek_id;
    select count(*) into v_result_count from jsonb_to_recordset(p_results) as x(match_id bigint, points_a integer, points_b integer, winner_id bigint, winner_method text, tiebreak jsonb);

    if v_match_count = 0 or v_result_count <> v_match_count then
        raise exception 'RESULT_MATCH_COUNT_MISMATCH';
    end if;

    if exists (
        select 1
          from jsonb_to_recordset(p_results) as x(match_id bigint, points_a integer, points_b integer, winner_id bigint, winner_method text, tiebreak jsonb)
          left join public.matches m on m.id = x.match_id and m.gameweek_id = p_gameweek_id
         where m.id is null
            or upper(m.status) is distinct from 'PENDING'
            or x.points_a is null or x.points_a < 0
            or x.points_b is null or x.points_b < 0
            or x.winner_id is null
            or x.winner_id not in (m.player_a_id, m.player_b_id)
            or x.winner_method is null
            or (x.points_a > x.points_b and x.winner_id is distinct from m.player_a_id)
            or (x.points_a > x.points_b and x.winner_method is distinct from 'FPL_POINTS')
            or (x.points_a > x.points_b and x.tiebreak is not null)
            or (x.points_b > x.points_a and x.winner_id is distinct from m.player_b_id)
            or (x.points_b > x.points_a and x.winner_method is distinct from 'FPL_POINTS')
            or (x.points_b > x.points_a and x.tiebreak is not null)
            or (x.points_a = x.points_b and x.winner_method not in ('VICE_CAPTAIN_POINTS', 'BENCH_POINTS'))
            or (x.points_a = x.points_b and x.tiebreak is null)
            or (x.points_a = x.points_b and case when jsonb_typeof(x.tiebreak) is distinct from 'object' then true else not (x.tiebreak ? 'winner' and x.tiebreak ? 'method' and x.tiebreak ? 'values') end)
            or (x.points_a = x.points_b and case when jsonb_typeof(x.tiebreak) is distinct from 'object' then true when jsonb_typeof(x.tiebreak->'winner') is distinct from 'number' then true else (x.tiebreak->>'winner')::numeric is distinct from x.winner_id::numeric end)
            or (x.points_a = x.points_b and case when jsonb_typeof(x.tiebreak) is distinct from 'object' then true when jsonb_typeof(x.tiebreak->'method') is distinct from 'string' then true else (x.tiebreak->>'method') is distinct from x.winner_method end)
            or (x.points_a = x.points_b and case when jsonb_typeof(x.tiebreak) is distinct from 'object' then true when jsonb_typeof(x.tiebreak->'values') is distinct from 'object' then true else not ((x.tiebreak->'values') ? m.player_a_id::text and (x.tiebreak->'values') ? m.player_b_id::text) end)
            or (x.points_a = x.points_b and case when jsonb_typeof(x.tiebreak) is distinct from 'object' then true when jsonb_typeof(x.tiebreak->'values') is distinct from 'object' then true when not ((x.tiebreak->'values') ? m.player_a_id::text and (x.tiebreak->'values') ? m.player_b_id::text) then true else case when jsonb_typeof((x.tiebreak->'values')->(m.player_a_id::text)) is distinct from 'number' then true when jsonb_typeof((x.tiebreak->'values')->(m.player_b_id::text)) is distinct from 'number' then true else case when (x.tiebreak->'values'->>m.player_a_id::text)::numeric is distinct from trunc((x.tiebreak->'values'->>m.player_a_id::text)::numeric) then true when (x.tiebreak->'values'->>m.player_b_id::text)::numeric is distinct from trunc((x.tiebreak->'values'->>m.player_b_id::text)::numeric) then true else false end end end)
            or (x.points_a = x.points_b and case when jsonb_typeof(x.tiebreak) is distinct from 'object' then true when jsonb_typeof(x.tiebreak->'values') is distinct from 'object' then true when not ((x.tiebreak->'values') ? m.player_a_id::text and (x.tiebreak->'values') ? m.player_b_id::text) then true when jsonb_typeof((x.tiebreak->'values')->(m.player_a_id::text)) is distinct from 'number' then true when jsonb_typeof((x.tiebreak->'values')->(m.player_b_id::text)) is distinct from 'number' then true when (x.tiebreak->'values'->>m.player_a_id::text)::numeric is distinct from trunc((x.tiebreak->'values'->>m.player_a_id::text)::numeric) then true when (x.tiebreak->'values'->>m.player_b_id::text)::numeric is distinct from trunc((x.tiebreak->'values'->>m.player_b_id::text)::numeric) then true else case when x.winner_id = m.player_a_id then (x.tiebreak->'values'->>m.player_a_id::text)::numeric <= (x.tiebreak->'values'->>m.player_b_id::text)::numeric else (x.tiebreak->'values'->>m.player_b_id::text)::numeric <= (x.tiebreak->'values'->>m.player_a_id::text)::numeric end end)
    ) then
        raise exception 'INVALID_MATCH_RESULT';
    end if;

    if (select count(distinct match_id) from jsonb_to_recordset(p_results) as x(match_id bigint)) <> v_result_count then
        raise exception 'DUPLICATE_MATCH_RESULT';
    end if;

    select count(distinct participant_id) into v_expected_player_count
      from (select player_a_id as participant_id from public.matches where gameweek_id = p_gameweek_id
            union select player_b_id from public.matches where gameweek_id = p_gameweek_id
            union select player_id from public.gameweek_byes where gameweek_id = p_gameweek_id) participants;

    select count(*) into v_player_count
      from jsonb_to_recordset(p_player_updates) as x(player_id bigint, status text, hearts integer, is_infected boolean, is_active boolean, "before" jsonb);

    if v_player_count <> v_expected_player_count then
        raise exception 'PLAYER_UPDATE_COUNT_MISMATCH';
    end if;

    if (select count(distinct player_id) from jsonb_to_recordset(p_player_updates) as x(player_id bigint)) <> v_player_count then
        raise exception 'DUPLICATE_PLAYER_UPDATE';
    end if;

    if exists (
        select 1
          from jsonb_to_recordset(p_player_updates) as x(player_id bigint, status text, hearts integer, is_infected boolean, is_active boolean, "before" jsonb)
          left join public.players p on p.id = x.player_id
         where p.id is null
            or x.status is null or x.status not in ('SAFE','NORMAL','DANGER')
            or x.hearts is null or x.hearts < 0 or x.hearts > 3
            or x.is_infected is null or x.is_active is null
            or x."before" is null
            or jsonb_typeof(x."before") is distinct from 'object'
            or not (x."before" ? 'status' and x."before" ? 'hearts' and x."before" ? 'is_infected' and x."before" ? 'is_active')
            or case when jsonb_typeof(x."before"->'status') is distinct from 'string' then true
                   when (x."before"->>'status') not in ('SAFE','NORMAL','DANGER','ELIMINATED') then true
                   when (x."before"->>'status') is distinct from p.status then true
                   else false end
            or case when jsonb_typeof(x."before"->'hearts') is distinct from 'number' then true
                   when (x."before"->>'hearts')::numeric is distinct from trunc((x."before"->>'hearts')::numeric) then true
                   when (x."before"->>'hearts')::numeric < 0 or (x."before"->>'hearts')::numeric > 3 then true
                   when (x."before"->>'hearts')::numeric is distinct from p.hearts::numeric then true
                   else false end
            or case when jsonb_typeof(x."before"->'is_infected') is distinct from 'boolean' then true
                   when (x."before"->>'is_infected')::boolean is distinct from p.is_infected then true
                   else false end
            or case when jsonb_typeof(x."before"->'is_active') is distinct from 'boolean' then true
                   when (x."before"->>'is_active')::boolean is distinct from p.is_active then true
                   else false end
    ) then
        raise exception 'PLAYER_STATE_CHANGED_SINCE_PREVIEW';
    end if;

    if exists (
        select 1 from (select player_a_id as participant_id from public.matches where gameweek_id = p_gameweek_id
                      union select player_b_id from public.matches where gameweek_id = p_gameweek_id
                      union select player_id from public.gameweek_byes where gameweek_id = p_gameweek_id) participants
        left join jsonb_to_recordset(p_player_updates) as x(player_id bigint) on x.player_id = participants.participant_id
        where x.player_id is null
    ) then
        raise exception 'PLAYER_UPDATE_COVERAGE_INCOMPLETE';
    end if;

    insert into public.player_gameweek_history (gameweek_id, player_id, status_before, status_after, hearts_before, hearts_after, infected_before, infected_after, active_before, active_after)
    select p_gameweek_id, x.player_id,
           upper(x."before"->>'status'),
           case when x.is_active then upper(x.status) else 'ELIMINATED' end,
           (x."before"->>'hearts')::integer,
           x.hearts,
           (x."before"->>'is_infected')::boolean,
           x.is_infected,
           (x."before"->>'is_active')::boolean,
           x.is_active
      from jsonb_to_recordset(p_player_updates) as x(player_id bigint, status text, hearts integer, is_infected boolean, is_active boolean, "before" jsonb);

    get diagnostics v_history_count = row_count;
    if v_history_count <> v_player_count then
        raise exception 'HISTORY_WRITE_INCOMPLETE';
    end if;

    update public.matches m
       set points_a = x.points_a, points_b = x.points_b, winner_id = x.winner_id,
           winner_method = x.winner_method, tiebreak = x.tiebreak, status = 'COMPLETED'
      from jsonb_to_recordset(p_results) as x(match_id bigint, points_a integer, points_b integer, winner_id bigint, winner_method text, tiebreak jsonb)
     where m.id = x.match_id and m.gameweek_id = p_gameweek_id;

    update public.players p
       set status = case when x.is_active then upper(x.status) else 'ELIMINATED' end,
           hearts = x.hearts, is_infected = x.is_infected, is_active = x.is_active
      from jsonb_to_recordset(p_player_updates) as x(player_id bigint, status text, hearts integer, is_infected boolean, is_active boolean, "before" jsonb)
     where p.id = x.player_id;

    update public.gameweeks set status = 'COMPLETED' where id = p_gameweek_id and upper(status) is not distinct from 'PENDING';
    if not found then raise exception 'GAMEWEEK_CONFIRMATION_RACE'; end if;

    -- Chapter II ends at GW14. Never create GW15: the tournament stops here.
    if v_gw_number < 14 then
        insert into public.gameweeks (gw_number, chapter, status)
        select v_gw_number + 1, v_gw_chapter, 'PENDING'
        where not exists (select 1 from public.gameweeks where gw_number = v_gw_number + 1)
        on conflict (gw_number) do nothing;

        if exists (select 1 from public.gameweeks where gw_number = v_gw_number + 1
                   and (upper(status) is distinct from 'PENDING'
                        or chapter is distinct from v_gw_chapter)) then
            raise exception 'NEXT_GAMEWEEK_INCONSISTENT';
        end if;
    end if;

    return jsonb_build_object('success', true, 'gameweek_id', p_gameweek_id, 'matches_completed', v_match_count, 'players_updated', v_player_count, 'history_rows_created', v_history_count);
end;
$$;

revoke all on function public.confirm_gameweek_results(bigint, jsonb, jsonb) from public;
revoke all on function public.confirm_gameweek_results(bigint, jsonb, jsonb) from anon;
revoke all on function public.confirm_gameweek_results(bigint, jsonb, jsonb) from authenticated;
grant execute on function public.confirm_gameweek_results(bigint, jsonb, jsonb) to service_role;


-- =============================================================================
-- SECTION 5 — save_gameweek_fixtures (atomic fixture save)
-- Full audited validation; rejects an already-populated gameweek; service_role only.
-- =============================================================================
create or replace function public.save_gameweek_fixtures(
    p_gameweek_id bigint, p_fixtures jsonb, p_bye_player_id bigint default null
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog
as $$
declare
    v_gw_number integer;
    v_gw_chapter text;
    v_gw_status text;
    v_active_count integer;
    v_fixture_count integer;
    v_expected_fixtures integer;
    v_bye_count integer;
    v_inserted_count integer;
begin
    if jsonb_typeof(p_fixtures) is distinct from 'array' then
        raise exception 'INVALID_FIXTURE_PAYLOAD';
    end if;

    if exists (
        select 1 from jsonb_array_elements(p_fixtures) with ordinality as e(elem, ord)
        where case when jsonb_typeof(e.elem) is distinct from 'object' then true
                   when not (e.elem ? 'player_a_id' and e.elem ? 'player_b_id') then true
                   when jsonb_typeof(e.elem->'player_a_id') is distinct from 'number' then true
                   when (e.elem->>'player_a_id')::numeric is distinct from trunc((e.elem->>'player_a_id')::numeric) then true
                   when (e.elem->>'player_a_id')::numeric <= 0 then true
                   when (e.elem->>'player_a_id')::numeric > 9223372036854775807::numeric then true
                   when jsonb_typeof(e.elem->'player_b_id') is distinct from 'number' then true
                   when (e.elem->>'player_b_id')::numeric is distinct from trunc((e.elem->>'player_b_id')::numeric) then true
                   when (e.elem->>'player_b_id')::numeric <= 0 then true
                   when (e.elem->>'player_b_id')::numeric > 9223372036854775807::numeric then true
                   else false end
    ) then
        raise exception 'INVALID_FIXTURE_PAYLOAD';
    end if;

    select gw_number, chapter, upper(status) into v_gw_number, v_gw_chapter, v_gw_status
      from public.gameweeks where id = p_gameweek_id for update;

    if not found then raise exception 'GAMEWEEK_NOT_FOUND'; end if;
    if v_gw_number is null then raise exception 'GAMEWEEK_NUMBER_REQUIRED'; end if;
    if v_gw_status is distinct from 'PENDING' then raise exception 'GAMEWEEK_NOT_PENDING'; end if;

    if exists (select 1 from public.matches where gameweek_id = p_gameweek_id)
       or exists (select 1 from public.gameweek_byes where gameweek_id = p_gameweek_id) then
        raise exception 'FIXTURES_ALREADY_EXIST';
    end if;

    lock table public.players in share mode;

    perform 1 from public.players where is_active = true and hearts > 0 order by id for update;

    select count(*) into v_active_count from public.players where is_active = true and hearts > 0;
    select count(*) into v_fixture_count from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint);

    v_expected_fixtures := floor(v_active_count / 2.0)::integer;
    v_bye_count := case when p_bye_player_id is null then 0 else 1 end;

    if v_active_count < 2 or v_fixture_count <> v_expected_fixtures or v_bye_count <> (v_active_count % 2) then
        raise exception 'FIXTURE_ROSTER_COVERAGE_INVALID';
    end if;

    if exists (
        select 1 from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
        left join public.players a on a.id = x.player_a_id
        left join public.players b on b.id = x.player_b_id
        where x.player_a_id is null or x.player_b_id is null
           or x.player_a_id = x.player_b_id
           or a.id is null or b.id is null
           or a.hearts is null or a.hearts <= 0
           or b.hearts is null or b.hearts <= 0
           or a.is_active is distinct from true
           or b.is_active is distinct from true
    ) then
        raise exception 'FIXTURE_PLAYER_INVALID';
    end if;

    if exists (
        select 1 from (
            select least(player_a_id, player_b_id) as lo, greatest(player_a_id, player_b_id) as hi
              from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
        ) n
        group by lo, hi
        having count(*) > 1
    ) then
        raise exception 'DUPLICATE_FIXTURE';
    end if;

    if exists (
        select 1 from (
            select player_a_id as pid from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
            union all
            select player_b_id from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
        ) p
        group by pid
        having count(*) > 1
    ) then
        raise exception 'PLAYER_IN_MULTIPLE_FIXTURES';
    end if;

    if (select count(distinct player_id) from (
        select player_a_id as player_id from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
        union all
        select player_b_id from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
        union all
        select p_bye_player_id where p_bye_player_id is not null
    ) covered) <> v_active_count then
        raise exception 'FIXTURE_ROSTER_COVERAGE_INVALID';
    end if;

    if exists (
        select 1 from (
            select player_a_id as player_id from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
            union all
            select player_b_id from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
            union all
            select p_bye_player_id where p_bye_player_id is not null
        ) covered
        where covered.player_id not in (select id from public.players where is_active is true and hearts > 0)
    ) then
        raise exception 'INELIGIBLE_PLAYER_IN_FIXTURES';
    end if;

    if p_bye_player_id is not null and not exists (
        select 1 from public.players where id = p_bye_player_id and is_active is true and hearts > 0
    ) then
        raise exception 'BYE_PLAYER_NOT_ACTIVE';
    end if;

    if exists (
        select 1
          from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
          join public.matches old_match on old_match.gameweek_id <> p_gameweek_id
            and ((old_match.player_a_id = x.player_a_id and old_match.player_b_id = x.player_b_id)
              or (old_match.player_a_id = x.player_b_id and old_match.player_b_id = x.player_a_id))
          join public.gameweeks old_gw on old_gw.id = old_match.gameweek_id
         where old_gw.gw_number < v_gw_number
           and upper(trim(coalesce(old_gw.chapter,''))) = upper(trim(coalesce(v_gw_chapter,'')))
    ) then
        raise exception 'REMATCH_NOT_ALLOWED';
    end if;

    insert into public.matches (gameweek_id, player_a_id, player_b_id, status)
    select p_gameweek_id, x.player_a_id, x.player_b_id, 'PENDING'
      from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint);

    get diagnostics v_inserted_count = row_count;
    if v_inserted_count <> v_fixture_count then
        raise exception 'FIXTURE_INSERT_INCOMPLETE';
    end if;

    if p_bye_player_id is not null then
        insert into public.gameweek_byes (gameweek_id, player_id) values (p_gameweek_id, p_bye_player_id);
    end if;

    return jsonb_build_object('success', true, 'gameweek_id', p_gameweek_id, 'matches_created', v_inserted_count, 'bye_player_id', p_bye_player_id);
end;
$$;

revoke all on function public.save_gameweek_fixtures(bigint, jsonb, bigint) from public;
revoke all on function public.save_gameweek_fixtures(bigint, jsonb, bigint) from anon;
revoke all on function public.save_gameweek_fixtures(bigint, jsonb, bigint) from authenticated;
grant execute on function public.save_gameweek_fixtures(bigint, jsonb, bigint) to service_role;


-- =============================================================================
-- END ATOMIC TRANSACTION (v3)
-- Reached only if every statement above succeeded. If any statement raised, the
-- transaction was already aborted and this COMMIT is never executed, so the
-- server rolls back the entire migration.
-- =============================================================================
commit;


-- =============================================================================
-- REASONING NOTES — retained vs omitted
-- -----------------------------------------------------------------------------
-- RETAINED (required; not removed for brevity):
--   * Full confirm_gameweek_results validation (payload, match result, tiebreak,
--     player update, coverage, state-changed-since-preview) and history insert.
--   * Full save_gameweek_fixtures validation (payload, roster coverage, duplicate
--     fixture/participant, ineligible player, bye validity, cross-chapter rematch).
--   * GW12->GW13 and GW13->GW14 creation; v_gw_number < 14 guard (no GW15).
--   * Chapter preservation via v_gw_chapter.
--   * matches.winner_method/tiebreak; history table/columns/constraints/index/RLS.
--   * service_role-only grants; search_path = pg_catalog; security definer.
--
-- OMITTED: nothing is omitted. Every statement from the audited implementation
-- is retained because the current Production schema cannot be proven to already
-- satisfy each constraint/column without a live read (which is out of scope).
-- All retained DDL is idempotent/guarded, so re-running is safe.
--
-- NOT DONE HERE (by design): no GW12/GW13/GW14 insert; no data mutation of
-- existing gameweeks/matches/byes/players/history. GW13/GW14 appear only after a
-- successful confirm_gameweek_results call at runtime.
-- =============================================================================