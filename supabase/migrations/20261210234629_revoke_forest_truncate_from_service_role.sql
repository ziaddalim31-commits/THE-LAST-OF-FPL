REVOKE TRUNCATE ON TABLE
  public.chapter_gameweek_finalizations,
  public.chapter_h2h_pairing_runs,
  public.chapter_player_gameweek_fpl_tiebreaks,
  public.chapter_player_gameweek_history,
  public.chapter_player_state,
  public.chapter_ranking_tie_resolutions,
  public.chapter_survival_rankings,
  public.forest_challenge_assignments,
  public.forest_challenge_entries,
  public.forest_challenges,
  public.player_resource_transactions,
  public.survival_points_ledger
FROM service_role;