-- ============================================================================
-- THE LAST OF FPL — Chapter III: THE FOREST
-- Migration 1: Foundation schema (DRAFT FOR REVIEW ONLY — v3)
--
-- IMPORTANT:
--   * This file has NOT been executed against Production.
--   * It does NOT create GW15, seed players, create fixtures, or assign challenges.
--   * It deliberately leaves Chapter II tables and constraints untouched.
--   * RPCs and controlled initialization belong to a later migration.
--
-- Project-specific assumptions to verify before execution:
--   * public.players.id and public.gameweeks.id are bigint primary keys.
--   * public.gameweeks has chapter, gw_number, and status columns.
--   * Chapter III gameweeks will use chapter = 'CHAPTER III — THE FOREST' and numbers 15..22.
--   * Supabase roles anon, authenticated, and service_role exist.
-- ============================================================================

begin;

-- ---------------------------------------------------------------------------
-- 0. Namespace constants are stored as checked text values, not custom enums,
--    so future rule revisions do not require enum alteration.
-- ---------------------------------------------------------------------------

-- ---------------------------------------------------------------------------
-- 1. Current per-player state for Chapter III.
--    Exactly 14 rows will be initialized later through an approved operation.
-- ---------------------------------------------------------------------------
create table public.chapter_player_state (
    id bigint generated always as identity primary key,
    chapter_key text not null default 'CHAPTER_III_FOREST'
        check (chapter_key = 'CHAPTER_III_FOREST'),
    player_id bigint not null references public.players(id) on delete restrict,

    -- Immutable cohort marker: true only for the nine players entering infected.
    entered_infected boolean not null,

    survival_status text not null
        check (survival_status in ('STABLE', 'CRITICAL')),
    infection_status text not null
        check (infection_status in ('CLEAN', 'INFECTED', 'MUTATED')),

    hearts smallint not null default 0 check (hearts between 0 and 3),
    medkits smallint not null default 0 check (medkits between 0 and 2),
    antidotes smallint not null default 0 check (antidotes between 0 and 1),
    pending_antidotes integer not null default 0 check (pending_antidotes >= 0),

    -- Kept independent: CRITICAL players may recover hearts without exiting CRITICAL.
    critical_h2h_wins smallint not null default 0 check (critical_h2h_wins between 0 and 3),
    win_streak_wins smallint not null default 0 check (win_streak_wins >= 0),
    consecutive_losses smallint not null default 0 check (consecutive_losses between 0 and 1),

    -- Baseline FPL points used only to seed GW15 TOP 7 / BOTTOM 7.
    -- NULL until the approved initialization imports the verified GW14 values.
    initial_gw14_fpl_points integer check (initial_gw14_fpl_points is null or initial_gw14_fpl_points >= 0),

    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now(),

    constraint chapter_player_state_player_unique unique (chapter_key, player_id),
    constraint chapter_player_state_status_hearts_ck check (
        (survival_status = 'CRITICAL') or (survival_status = 'STABLE' and hearts > 0)
    ),
    constraint chapter_player_state_infection_cohort_ck check (
        (entered_infected = true and infection_status in ('INFECTED', 'MUTATED', 'CLEAN'))
        or (entered_infected = false and infection_status = 'CLEAN')
    )
);

create index chapter_player_state_ranking_idx
    on public.chapter_player_state (chapter_key, player_id);

-- ---------------------------------------------------------------------------
-- 2. Final per-player, per-gameweek snapshot.
--    Exactly one final row per player per GW; only inserted by finalization RPC.
-- ---------------------------------------------------------------------------
create table public.chapter_player_gameweek_history (
    id bigint generated always as identity primary key,
    chapter_key text not null default 'CHAPTER_III_FOREST'
        check (chapter_key = 'CHAPTER_III_FOREST'),
    player_id bigint not null,
    gameweek_id bigint not null references public.gameweeks(id) on delete restrict,
    gw_number smallint not null check (gw_number between 15 and 22),

    survival_status text not null check (survival_status in ('STABLE', 'CRITICAL')),
    infection_status text not null check (infection_status in ('CLEAN', 'INFECTED', 'MUTATED')),
    entered_infected boolean not null,
    hearts smallint not null check (hearts between 0 and 3),
    medkits smallint not null check (medkits between 0 and 2),
    antidotes smallint not null check (antidotes between 0 and 1),
    pending_antidotes integer not null check (pending_antidotes >= 0),
    critical_h2h_wins smallint not null check (critical_h2h_wins between 0 and 3),
    win_streak_wins integer not null check (win_streak_wins >= 0),
    consecutive_losses smallint not null check (consecutive_losses between 0 and 1),
    survival_points_total integer not null default 0 check (survival_points_total >= 0),

    snapshot_at timestamptz not null default now(),
    created_at timestamptz not null default now(),

    constraint chapter_player_gameweek_history_state_fk
        foreign key (chapter_key, player_id)
        references public.chapter_player_state (chapter_key, player_id)
        on delete restrict,
    constraint chapter_player_gameweek_history_unique
        unique (chapter_key, player_id, gameweek_id),
    constraint chapter_player_gameweek_history_status_hearts_ck check (
        survival_status = 'CRITICAL' or (survival_status = 'STABLE' and hearts > 0)
    ),
    constraint chapter_player_gameweek_history_cohort_ck check (
        (entered_infected = true) or infection_status = 'CLEAN'
    )
);

create index chapter_player_gameweek_history_gw_idx
    on public.chapter_player_gameweek_history (chapter_key, gameweek_id, player_id);

-- ---------------------------------------------------------------------------
-- 3. Append-only resource audit ledger.
--    Inventory changes are performed atomically by trusted server-side RPCs.
-- ---------------------------------------------------------------------------
create table public.player_resource_transactions (
    id bigint generated always as identity primary key,
    chapter_key text not null default 'CHAPTER_III_FOREST'
        check (chapter_key = 'CHAPTER_III_FOREST'),
    player_id bigint not null references public.players(id) on delete restrict,
    gameweek_id bigint references public.gameweeks(id) on delete restrict,

    resource_type text not null check (resource_type in ('MEDKIT', 'ANTIDOTE')),
    transaction_type text not null check (transaction_type in (
        'EARNED', 'USED', 'PENDING_EARNED', 'PENDING_PROMOTED', 'CORRECTION'
    )),
    -- ACTUAL is usable inventory; PENDING is the Antidote queue.
    -- Promotion is represented by two linked rows: PENDING_PROMOTED (PENDING decrease)
    -- and EARNED (ACTUAL increase). Quantity is always positive.
    inventory_bucket text not null check (inventory_bucket in ('ACTUAL', 'PENDING')),
    quantity integer not null check (quantity > 0),
    inventory_direction text not null check (inventory_direction in ('INCREASE', 'DECREASE')),
    source_type text not null check (source_type in (
        'H2H_STREAK', 'FOREST_CHALLENGE', 'ADMIN_CORRECTION', 'SYSTEM'
    )),
    source_id bigint,
    reason text,

    idempotency_key text not null unique,
    related_transaction_id bigint references public.player_resource_transactions(id) on delete restrict,
    actor_user_id uuid references auth.users(id) on delete set null,
    actor_label text,
    metadata jsonb not null default '{}'::jsonb,
    created_at timestamptz not null default now(),

    constraint player_resource_transactions_state_fk
        foreign key (chapter_key, player_id)
        references public.chapter_player_state (chapter_key, player_id) on delete restrict,
    constraint player_resource_transactions_pending_antidote_ck check (
        transaction_type not in ('PENDING_EARNED', 'PENDING_PROMOTED')
        or (resource_type = 'ANTIDOTE' and inventory_bucket = 'PENDING')
    ),
    constraint player_resource_transactions_type_bucket_direction_ck check (
        (transaction_type = 'EARNED' and inventory_bucket = 'ACTUAL' and inventory_direction = 'INCREASE')
        or (transaction_type = 'USED' and inventory_bucket = 'ACTUAL' and inventory_direction = 'DECREASE')
        or (transaction_type = 'PENDING_EARNED' and inventory_bucket = 'PENDING' and inventory_direction = 'INCREASE')
        or (transaction_type = 'PENDING_PROMOTED' and inventory_bucket = 'PENDING' and inventory_direction = 'DECREASE')
        or (transaction_type = 'CORRECTION' and source_type = 'ADMIN_CORRECTION'
            and (resource_type = 'ANTIDOTE' or inventory_bucket = 'ACTUAL'))
    ),
    constraint player_resource_transactions_medkit_bucket_ck check (
        resource_type <> 'MEDKIT' or inventory_bucket = 'ACTUAL'
    )
);

create index player_resource_transactions_player_time_idx
    on public.player_resource_transactions (chapter_key, player_id, created_at desc);
create index player_resource_transactions_gameweek_idx
    on public.player_resource_transactions (gameweek_id, player_id);

-- ---------------------------------------------------------------------------
-- 4. Challenge catalogue. Rewards are configured here, never supplied freely
--    by a participant result request.
-- ---------------------------------------------------------------------------
create table public.forest_challenges (
    id bigint generated always as identity primary key,
    challenge_code text not null unique,
    title text not null,
    description text not null,
    challenge_type text not null check (challenge_type in ('ALL_SURVIVORS', 'INFECTED_ONLY')),
    reward_medkits smallint not null default 0 check (reward_medkits between 0 and 2),
    reward_antidotes smallint not null default 0 check (reward_antidotes between 0 and 1),
    reward_achievement_points smallint not null default 2 check (reward_achievement_points = 2),
    reward_competitive_win_points smallint not null default 3 check (reward_competitive_win_points = 3),
    is_active boolean not null default true,
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now()
);

-- ---------------------------------------------------------------------------
-- 5. Preassigned challenge per GW. UNIQUE(gameweek_id) enforces at most one
--    challenge assignment in each GW. No assignments are seeded by this file.
-- ---------------------------------------------------------------------------
create table public.forest_challenge_assignments (
    id bigint generated always as identity primary key,
    chapter_key text not null default 'CHAPTER_III_FOREST'
        check (chapter_key = 'CHAPTER_III_FOREST'),
    gameweek_id bigint not null references public.gameweeks(id) on delete restrict,
    challenge_id bigint not null references public.forest_challenges(id) on delete restrict,
    opens_at timestamptz,
    deadline_at timestamptz,
    assigned_by uuid references auth.users(id) on delete set null,
    created_at timestamptz not null default now(),

    constraint forest_challenge_assignments_one_per_gw unique (gameweek_id),
    constraint forest_challenge_assignments_id_gw_unique unique (id, gameweek_id),
    constraint forest_challenge_assignments_window_ck check (
        opens_at is null or deadline_at is null or deadline_at > opens_at
    )
);

create index forest_challenge_assignments_challenge_idx
    on public.forest_challenge_assignments (challenge_id, gameweek_id);

-- ---------------------------------------------------------------------------
-- 6. Participant challenge entries and outcomes.
--    UNIQUE(player_id, gameweek_id) enforces one challenge entry per player/GW.
--    Eligibility status is frozen at entry time (INFECTED_ONLY Option A).
-- ---------------------------------------------------------------------------
create table public.forest_challenge_entries (
    id bigint generated always as identity primary key,
    chapter_key text not null default 'CHAPTER_III_FOREST'
        check (chapter_key = 'CHAPTER_III_FOREST'),
    assignment_id bigint not null,
    gameweek_id bigint not null references public.gameweeks(id) on delete restrict,
    player_id bigint not null references public.players(id) on delete restrict,

    eligibility_status_at_entry text not null
        check (eligibility_status_at_entry in ('CLEAN', 'INFECTED', 'MUTATED')),
    entered_at timestamptz not null default now(),
    entry_status text not null default 'REGISTERED'
        check (entry_status in ('REGISTERED', 'ACHIEVED', 'FAILED', 'DISQUALIFIED')),
    achieved boolean not null default false,
    competitive_win boolean not null default false,
    result_recorded_at timestamptz,
    result_recorded_by uuid references auth.users(id) on delete set null,
    result_notes text,
    idempotency_key text not null unique,
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now(),

    constraint forest_challenge_entries_assignment_gw_fk
        foreign key (assignment_id, gameweek_id)
        references public.forest_challenge_assignments (id, gameweek_id)
        on delete restrict,
    constraint forest_challenge_entries_state_fk
        foreign key (chapter_key, player_id)
        references public.chapter_player_state (chapter_key, player_id) on delete restrict,
    constraint forest_challenge_entries_one_per_player_gw
        unique (chapter_key, player_id, gameweek_id),
    constraint forest_challenge_entries_result_ck check (
        (entry_status = 'ACHIEVED' and achieved = true)
        or (entry_status <> 'ACHIEVED' and achieved = false)
    ),
    constraint forest_challenge_entries_competitive_ck check (
        competitive_win = false or achieved = true
    )
);

create index forest_challenge_entries_assignment_idx
    on public.forest_challenge_entries (assignment_id, entry_status);
create index forest_challenge_entries_player_idx
    on public.forest_challenge_entries (chapter_key, player_id, gameweek_id);

-- ---------------------------------------------------------------------------
-- 7. Append-only Survival Points ledger. Zero-point losses are intentionally
--    not stored. Achievement (+2) and competitive win (+3) remain separate rows.
-- ---------------------------------------------------------------------------
create table public.survival_points_ledger (
    id bigint generated always as identity primary key,
    chapter_key text not null default 'CHAPTER_III_FOREST'
        check (chapter_key = 'CHAPTER_III_FOREST'),
    player_id bigint not null references public.players(id) on delete restrict,
    gameweek_id bigint references public.gameweeks(id) on delete restrict,

    event_type text not null check (event_type in (
        'H2H_WIN', 'H2H_DRAW', 'CHALLENGE_ACHIEVEMENT',
        'CHALLENGE_COMPETITIVE_WIN', 'EXCESS_MEDKIT', 'ADMIN_CORRECTION'
    )),
    -- Normal events are fixed positive awards; admin corrections may be +/- but not zero.
    points integer not null check (points <> 0),
    source_table text,
    source_id bigint,
    idempotency_key text not null unique,
    actor_user_id uuid references auth.users(id) on delete set null,
    actor_label text,
    metadata jsonb not null default '{}'::jsonb,
    created_at timestamptz not null default now(),

    constraint survival_points_ledger_state_fk
        foreign key (chapter_key, player_id)
        references public.chapter_player_state (chapter_key, player_id) on delete restrict,
    constraint survival_points_ledger_event_points_ck check (
        (event_type = 'H2H_WIN' and points = 3)
        or (event_type = 'H2H_DRAW' and points = 1)
        or (event_type = 'CHALLENGE_ACHIEVEMENT' and points = 2)
        or (event_type = 'CHALLENGE_COMPETITIVE_WIN' and points = 3)
        or (event_type = 'EXCESS_MEDKIT' and points = 4)
        or (event_type = 'ADMIN_CORRECTION' and points <> 0)
    )
);

create index survival_points_ledger_player_idx
    on public.survival_points_ledger (chapter_key, player_id, created_at);
create index survival_points_ledger_gw_idx
    on public.survival_points_ledger (gameweek_id, player_id);

-- ---------------------------------------------------------------------------
-- 8. Gameweek treatment/finalization state machine.
--    Rows are created later by the trusted workflow; no GW is created here.
-- ---------------------------------------------------------------------------
create table public.chapter_gameweek_finalizations (
    id bigint generated always as identity primary key,
    chapter_key text not null default 'CHAPTER_III_FOREST'
        check (chapter_key = 'CHAPTER_III_FOREST'),
    gameweek_id bigint not null unique references public.gameweeks(id) on delete restrict,
    expected_player_count smallint not null default 14 check (expected_player_count = 14),
    status text not null default 'OPEN'
        check (status in ('OPEN', 'TREATMENT_CLOSED', 'SNAPSHOTTED')),

    h2h_confirmed_at timestamptz,
    challenges_processed_at timestamptz,
    treatment_closed_at timestamptz,
    snapshot_at timestamptz,
    idempotency_key text not null unique,
    closed_by uuid references auth.users(id) on delete set null,
    finalized_by uuid references auth.users(id) on delete set null,
    metadata jsonb not null default '{}'::jsonb,
    created_at timestamptz not null default now(),
    updated_at timestamptz not null default now(),

    constraint chapter_gameweek_finalizations_state_dates_ck check (
        (status = 'OPEN' and treatment_closed_at is null and snapshot_at is null)
        or (status = 'TREATMENT_CLOSED' and treatment_closed_at is not null and snapshot_at is null)
        or (status = 'SNAPSHOTTED' and treatment_closed_at is not null and snapshot_at is not null)
    )
);

-- ---------------------------------------------------------------------------
-- 9. Append-only protection for audit ledgers.
--    Corrections must be new compensating rows, never edits/deletes.
-- ---------------------------------------------------------------------------
create or replace function public.forest_reject_ledger_mutation()
returns trigger
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
begin
    raise exception 'FOREST_LEDGER_APPEND_ONLY: corrections must be recorded as new transactions';
end;
$$;

create trigger trg_resource_transactions_append_only
before update or delete on public.player_resource_transactions
for each row execute function public.forest_reject_ledger_mutation();

create trigger trg_survival_points_append_only
before update or delete on public.survival_points_ledger
for each row execute function public.forest_reject_ledger_mutation();

-- ---------------------------------------------------------------------------
-- 10. Cross-table integrity guards.
--      These guards verify that any referenced gameweek is truly part of
--      Chapter III (exact stored chapter label) and falls within GW15..GW22.
--      They do not create or modify gameweeks.
-- ---------------------------------------------------------------------------
create or replace function public.forest_assert_chapter_iii_gameweek()
returns trigger
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
    v_chapter text;
    v_gw smallint;
begin
    select g.chapter, g.gw_number
      into v_chapter, v_gw
      from public.gameweeks g
     where g.id = new.gameweek_id;

    if not found then
        raise exception 'FOREST_GAMEWEEK_NOT_FOUND';
    end if;

    if v_chapter <> 'CHAPTER III — THE FOREST' or v_gw not between 15 and 22 then
        raise exception 'FOREST_INVALID_GAMEWEEK: expected CHAPTER III — THE FOREST, GW15..GW22';
    end if;

    if tg_table_name = 'chapter_player_gameweek_history' and new.gw_number <> v_gw then
        raise exception 'FOREST_GW_NUMBER_MISMATCH';
    end if;

    return new;
end;
$$;

create trigger trg_forest_history_gameweek_guard
before insert or update on public.chapter_player_gameweek_history
for each row execute function public.forest_assert_chapter_iii_gameweek();

create trigger trg_forest_resource_gameweek_guard
before insert or update on public.player_resource_transactions
for each row when (new.gameweek_id is not null)
execute function public.forest_assert_chapter_iii_gameweek();

create trigger trg_forest_assignment_gameweek_guard
before insert or update on public.forest_challenge_assignments
for each row execute function public.forest_assert_chapter_iii_gameweek();

create trigger trg_forest_entry_gameweek_guard
before insert or update on public.forest_challenge_entries
for each row execute function public.forest_assert_chapter_iii_gameweek();

create trigger trg_forest_points_gameweek_guard
before insert or update on public.survival_points_ledger
for each row when (new.gameweek_id is not null)
execute function public.forest_assert_chapter_iii_gameweek();

create trigger trg_forest_finalization_gameweek_guard
before insert or update on public.chapter_gameweek_finalizations
for each row execute function public.forest_assert_chapter_iii_gameweek();

-- The original cohort flag is immutable after initialization.
create or replace function public.forest_guard_immutable_cohort()
returns trigger
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
begin
    if new.entered_infected is distinct from old.entered_infected then
        raise exception 'FOREST_COHORT_IMMUTABLE';
    end if;
    return new;
end;
$$;

create trigger trg_forest_immutable_cohort
before update of entered_infected on public.chapter_player_state
for each row execute function public.forest_guard_immutable_cohort();

-- Validate the infection eligibility snapshot against the player's actual
-- state at the moment an entry is inserted. Later infection changes do not
-- invalidate a successfully registered INFECTED_ONLY entry.
create or replace function public.forest_validate_challenge_entry()
returns trigger
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
declare
    v_challenge_type text;
    v_current_infection text;
begin
    if tg_op = 'UPDATE' then
        if new.chapter_key is distinct from old.chapter_key
           or new.assignment_id is distinct from old.assignment_id
           or new.gameweek_id is distinct from old.gameweek_id
           or new.player_id is distinct from old.player_id
           or new.eligibility_status_at_entry is distinct from old.eligibility_status_at_entry
           or new.entered_at is distinct from old.entered_at then
            raise exception 'FOREST_ENTRY_IDENTITY_IMMUTABLE';
        end if;
        return new;
    end if;

    select c.challenge_type
      into v_challenge_type
      from public.forest_challenge_assignments a
      join public.forest_challenges c on c.id = a.challenge_id
     where a.id = new.assignment_id
       and a.gameweek_id = new.gameweek_id
       and a.chapter_key = new.chapter_key;

    if not found then
        raise exception 'FOREST_CHALLENGE_ASSIGNMENT_INVALID';
    end if;

    select s.infection_status
      into v_current_infection
      from public.chapter_player_state s
     where s.chapter_key = new.chapter_key
       and s.player_id = new.player_id;

    if not found then
        raise exception 'FOREST_PLAYER_STATE_NOT_FOUND';
    end if;

    if new.eligibility_status_at_entry <> v_current_infection then
        raise exception 'FOREST_ENTRY_STATUS_MISMATCH';
    end if;

    if v_challenge_type = 'INFECTED_ONLY' and v_current_infection not in ('INFECTED', 'MUTATED') then
        raise exception 'FOREST_CHALLENGE_INELIGIBLE';
    end if;

    return new;
end;
$$;

create trigger trg_forest_validate_challenge_entry
before insert or update on public.forest_challenge_entries
for each row execute function public.forest_validate_challenge_entry();

-- Assignment identity cannot be changed after participant registrations exist.
create or replace function public.forest_guard_assignment_identity()
returns trigger
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
begin
    if new.chapter_key is distinct from old.chapter_key
       or new.gameweek_id is distinct from old.gameweek_id
       or new.challenge_id is distinct from old.challenge_id then
        if exists (select 1 from public.forest_challenge_entries e where e.assignment_id = old.id) then
            raise exception 'FOREST_ASSIGNMENT_IMMUTABLE_AFTER_ENTRY';
        end if;
    end if;
    return new;
end;
$$;

create trigger trg_forest_assignment_identity
before update on public.forest_challenge_assignments
for each row execute function public.forest_guard_assignment_identity();

-- Challenge eligibility type cannot be changed after the challenge is assigned.
create or replace function public.forest_guard_challenge_type()
returns trigger
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
begin
    if new.challenge_type is distinct from old.challenge_type
       and exists (select 1 from public.forest_challenge_assignments a where a.challenge_id = old.id) then
        raise exception 'FOREST_CHALLENGE_TYPE_IMMUTABLE_AFTER_ASSIGNMENT';
    end if;
    return new;
end;
$$;

create trigger trg_forest_challenge_type
before update of challenge_type on public.forest_challenges
for each row execute function public.forest_guard_challenge_type();

-- Finalization can only move forward: OPEN -> TREATMENT_CLOSED -> SNAPSHOTTED.
create or replace function public.forest_guard_finalization_transition()
returns trigger
language plpgsql
security invoker
set search_path = pg_catalog, public
as $$
begin
    if new.chapter_key is distinct from old.chapter_key
       or new.gameweek_id is distinct from old.gameweek_id
       or new.expected_player_count is distinct from old.expected_player_count then
        raise exception 'FOREST_FINALIZATION_IDENTITY_IMMUTABLE';
    end if;

    if new.status is distinct from old.status then
        if not ((old.status = 'OPEN' and new.status = 'TREATMENT_CLOSED')
             or (old.status = 'TREATMENT_CLOSED' and new.status = 'SNAPSHOTTED')) then
            raise exception 'FOREST_INVALID_FINALIZATION_TRANSITION';
        end if;
    end if;
    return new;
end;
$$;

create trigger trg_forest_finalization_transition
before update on public.chapter_gameweek_finalizations
for each row execute function public.forest_guard_finalization_transition();

-- ---------------------------------------------------------------------------
-- 11. RLS and privileges.
--     No browser-role access is granted in this foundation migration.
--     Admin operations will be exposed only through verified server routes/RPCs.
-- ---------------------------------------------------------------------------
alter table public.chapter_player_state enable row level security;
alter table public.chapter_player_gameweek_history enable row level security;
alter table public.player_resource_transactions enable row level security;
alter table public.forest_challenges enable row level security;
alter table public.forest_challenge_assignments enable row level security;
alter table public.forest_challenge_entries enable row level security;
alter table public.survival_points_ledger enable row level security;
alter table public.chapter_gameweek_finalizations enable row level security;

revoke all on table
    public.chapter_player_state,
    public.chapter_player_gameweek_history,
    public.player_resource_transactions,
    public.forest_challenges,
    public.forest_challenge_assignments,
    public.forest_challenge_entries,
    public.survival_points_ledger,
    public.chapter_gameweek_finalizations
from public, anon, authenticated;

grant select, insert, update, delete on table
    public.chapter_player_state,
    public.chapter_player_gameweek_history,
    public.player_resource_transactions,
    public.forest_challenges,
    public.forest_challenge_assignments,
    public.forest_challenge_entries,
    public.survival_points_ledger,
    public.chapter_gameweek_finalizations
to service_role;

grant usage, select on sequence
    public.chapter_player_state_id_seq,
    public.chapter_player_gameweek_history_id_seq,
    public.player_resource_transactions_id_seq,
    public.forest_challenges_id_seq,
    public.forest_challenge_assignments_id_seq,
    public.forest_challenge_entries_id_seq,
    public.survival_points_ledger_id_seq,
    public.chapter_gameweek_finalizations_id_seq
to service_role;

-- The trigger function is not an application API. Trigger invocation does not
-- require granting direct EXECUTE to browser roles.
revoke all on function public.forest_reject_ledger_mutation() from public, anon, authenticated;
revoke all on function public.forest_assert_chapter_iii_gameweek() from public, anon, authenticated;
revoke all on function public.forest_guard_immutable_cohort() from public, anon, authenticated;
revoke all on function public.forest_validate_challenge_entry() from public, anon, authenticated;
revoke all on function public.forest_guard_assignment_identity() from public, anon, authenticated;
revoke all on function public.forest_guard_challenge_type() from public, anon, authenticated;
revoke all on function public.forest_guard_finalization_transition() from public, anon, authenticated;

commit;

-- ============================================================================
-- REVIEW CHECKLIST (not executable SQL)
-- 1. Confirm the exact chapter label used by the product remains
--    'CHAPTER III — THE FOREST' before running this migration.
-- 2. Confirm player identity types and exact 14-player cohort before initialization.
-- 3. Confirm actor identity/email handling in Vercel admin routes.
-- 4. Review read-only presentation via a server API or carefully scoped SELECT policies.
-- 5. Migration 2 RPCs must repeat authorization and state-transition validation;
--    triggers are integrity guards, not a substitute for trusted admin APIs.
-- 6. Validate migration against a disposable/staging database before Production.
-- 7. PENDING_PROMOTED must be paired with an EARNED/ACTUAL increase row in the same RPC transaction.
-- 8. Verify exact 14-player cohort completeness in the finalization RPC, not only row count.
-- 9. Generate the timestamped migration filename with Supabase CLI only after
--    explicit authorization for repository implementation.
-- ============================================================================