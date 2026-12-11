-- Chapter III Forest challenge catalog seed (12 challenges).
-- Source: verified TEST catalog export (P30.1, owner-authorized read-only
-- inspection of project ruzkvvrjvjakueskscak, 2026-12-10). Values are
-- copied exactly; descriptions are NOT rewritten.
--
-- Idempotent and non-destructive: INSERT ... ON CONFLICT DO NOTHING on
-- challenge_code. Existing rows are never overwritten; assignments,
-- entries, and historical records are untouched. No table/RPC/trigger/
-- policy changes.
--
-- TEST ONLY as committed. Do not apply to Production without an explicit
-- owner decision and a separate production verification (the Production
-- catalog, if any, is out of scope for this seed).

insert into public.forest_challenges (
    challenge_code,
    title,
    description,
    challenge_type,
    reward_medkits,
    reward_antidotes,
    reward_achievement_points,
    reward_competitive_win_points,
    reward_bonus_points,
    is_active
) values (
    ('THE_PERFECT_HUNT', 'THE PERFECT HUNT', 'At least one starting XI player scores 10 or more FPL points.', 'ALL_SURVIVORS', 0, 0, 2, 3, 4, true),
    ('THE_INFECTED_ASSIST', 'THE INFECTED ASSIST', 'The Vice-Captain contributes to a goal with a goal or an assist.', 'INFECTED_ONLY', 1, 0, 2, 3, 0, true),
    ('THE_DOUBLE_CLEANSE', 'THE DOUBLE CLEANSE', 'The starting goalkeeper and at least one starting defender achieve a Clean Sheet.', 'ALL_SURVIVORS', 1, 0, 2, 3, 0, true),
    ('THE_PLAYMAKER', 'THE PLAYMAKER', 'At least one starting XI player records one or more assists.', 'ALL_SURVIVORS', 0, 0, 2, 3, 2, true),
    ('THE_CAPTAINS_DOMINANCE', 'THE CAPTAIN''S DOMINANCE', 'The captain scores at least 14 FPL points.', 'ALL_SURVIVORS', 1, 0, 2, 3, 0, true),
    ('INFECTED_HUNT', 'INFECTED HUNT', 'At least one starting XI player scores 12 or more FPL points.', 'INFECTED_ONLY', 0, 0, 2, 3, 4, true),
    ('THE_BENCH_OF_LEGENDS', 'THE BENCH OF LEGENDS', 'All four bench players score at least 7 FPL points each.', 'ALL_SURVIVORS', 0, 1, 2, 3, 0, true),
    ('THE_BLOODLINE', 'THE BLOODLINE', 'At least one defender contributes to a goal with a goal or an assist.', 'INFECTED_ONLY', 0, 0, 2, 3, 4, true),
    ('THE_LAST_STAND', 'THE LAST STAND', 'The starting XI total reaches 70 or more FPL points.', 'ALL_SURVIVORS', 1, 0, 2, 3, 0, true),
    ('THE_PENALTY_HUNTER', 'THE PENALTY HUNTER', 'A starting XI player successfully scores a penalty.', 'ALL_SURVIVORS', 0, 0, 2, 3, 4, true),
    ('THE_DOUBLE_IMPACT', 'THE DOUBLE IMPACT', 'At least one starting XI player scores 15 or more FPL points.', 'ALL_SURVIVORS', 0, 1, 2, 3, 0, true),
    ('THE_FINAL_PREDATOR', 'THE FINAL PREDATOR', 'The eligible participant with the highest total FPL points wins this challenge.', 'INFECTED_ONLY', 1, 1, 2, 3, 0, true)
)
on conflict (challenge_code) do nothing;
