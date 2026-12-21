-- ============================================================================
-- Admin overview polish: extend get_platform_telemetry with wider windows
-- ============================================================================
--  Adds three additive jsonb keys used by the dashboard overview cards:
--    shoes_retired_30d / shoes_retired_total  — Data Engine Feed card window
--    total_activities_7d                       — 7-day baseline for Syncs (24h)
--  Return type (jsonb) is unchanged, so CREATE OR REPLACE suffices — no DROP.
--  All #16 guards preserved: SECURITY DEFINER, search_path, admin check,
--  anon/public EXECUTE revoked, authenticated re-granted below.
-- ============================================================================

CREATE OR REPLACE FUNCTION public.get_platform_telemetry()
RETURNS jsonb
LANGUAGE plpgsql STABLE
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF auth.uid() IS DISTINCT FROM '2160b14e-6684-4b15-b333-0490955a2557'::uuid THEN
    RAISE insufficient_privilege;
  END IF;

  RETURN (
    SELECT jsonb_build_object(

    -- ── Core metrics ─────────────────────────────────────────────────────────
    'total_users',
      (SELECT COUNT(*) FROM users),

    'strava_connected',
      (SELECT COUNT(*)
         FROM users
        WHERE strava_tokens IS NOT NULL
          AND strava_athlete_id IS NOT NULL),

    'healthkit_connected',
      (SELECT COUNT(*)
         FROM users
        WHERE sync_source = 'healthkit'),

    'sync_source_breakdown',
      (SELECT jsonb_build_object(
         'strava',    COUNT(*) FILTER (WHERE sync_source = 'strava'    OR (sync_source IS NULL AND strava_tokens IS NOT NULL)),
         'healthkit', COUNT(*) FILTER (WHERE sync_source = 'healthkit'),
         'manual',    COUNT(*) FILTER (WHERE sync_source = 'manual'),
         'none',      COUNT(*) FILTER (WHERE sync_source IS NULL AND strava_tokens IS NULL)
       )
       FROM users),

    'total_active_lockers',
      (SELECT COUNT(DISTINCT user_id)
         FROM user_gear_items
        WHERE is_retired = FALSE
          AND is_active  = TRUE),

    'shoes_retired_24h',
      (SELECT COUNT(*)
         FROM user_gear_items
        WHERE is_retired = TRUE
          AND COALESCE(retired_at, updated_at) >= NOW() - INTERVAL '24 hours'),

    'shoes_retired_30d',
      (SELECT COUNT(*)
         FROM user_gear_items
        WHERE is_retired = TRUE
          AND COALESCE(retired_at, updated_at) >= NOW() - INTERVAL '30 days'),

    'shoes_retired_total',
      (SELECT COUNT(*)
         FROM user_gear_items
        WHERE is_retired = TRUE),

    'total_activities_24h',
      (SELECT COUNT(*)
         FROM user_activities
        WHERE created_at >= NOW() - INTERVAL '24 hours'),

    'total_activities_7d',
      (SELECT COUNT(*)
         FROM user_activities
        WHERE created_at >= NOW() - INTERVAL '7 days'),

    'healthkit_activities_24h',
      (SELECT COUNT(*)
         FROM user_activities
        WHERE healthkit_activity_id IS NOT NULL
          AND created_at >= NOW() - INTERVAL '24 hours'),

    'healthkit_activities_total',
      (SELECT COUNT(*)
         FROM user_activities
        WHERE healthkit_activity_id IS NOT NULL),

    -- ── Trend deltas ────────────────────────────────────────────────────────
    'users_24h',
      (SELECT COUNT(*)
         FROM users
        WHERE created_at >= NOW() - INTERVAL '24 hours'),

    'lockers_24h',
      (SELECT COUNT(DISTINCT user_id)
         FROM user_gear_items
        WHERE created_at >= NOW() - INTERVAL '24 hours'),

    -- ── Revenue pipeline ────────────────────────────────────────────────────
    'high_intent_shoes',
      (SELECT COUNT(*)
         FROM user_gear_items
        WHERE is_retired = FALSE
          AND is_active  = TRUE
          AND (current_distance::numeric / NULLIF(max_distance_limit, 0)) >= 0.90),

    'affiliate_clicks_24h',
      (SELECT COUNT(*)
         FROM outbound_affiliate_clicks
        WHERE created_at >= NOW() - INTERVAL '24 hours'),

    'avg_shoes_per_locker',
      (SELECT ROUND(
          COUNT(*)::numeric
          / NULLIF(COUNT(DISTINCT user_id), 0),
          1
        )
         FROM user_gear_items
        WHERE is_retired = FALSE
          AND is_active  = TRUE),

    -- ── Engagement & Retention ─────────────────────────────────────────
    'dau',
      (SELECT COUNT(DISTINCT user_id)
         FROM user_activities
        WHERE created_at >= NOW() - INTERVAL '24 hours'),

    -- Rolling 7-day signup cohort on calendar dates [today-13, today-7],
    -- matching the final day of get_daily_retention; retained = share with
    -- activity on days 1-7 after signup (day-0 onboarding excluded).
    'retention_7d',
      (SELECT COALESCE(
        ROUND(
          (COUNT(*) FILTER (WHERE EXISTS (
             SELECT 1
             FROM user_activities a
             WHERE a.user_id = u.id
               AND a.created_at::date >  u.created_at::date
               AND a.created_at::date <= u.created_at::date + 7
          )))::numeric
          / NULLIF(COUNT(*), 0)
          * 100,
          0
        ),
        0
      )
       FROM users u
       WHERE u.created_at >= (CURRENT_DATE - 13)::timestamptz
         AND u.created_at <  (CURRENT_DATE - 6)::timestamptz),

    -- ── Activity & Data Quality ───────────────────────────────────────
    'orphan_activities',
      (SELECT COUNT(*)
         FROM user_activities
        WHERE gear_id IS NULL
          AND type IN ('Run', 'TrailRun', 'VirtualRun', 'Race', 'Hike')),

    'total_km_7d',
      (SELECT COALESCE(ROUND((SUM(distance) / 1000)::numeric, 1), 0)
         FROM user_activities
        WHERE created_at >= NOW() - INTERVAL '7 days'),

    'avg_distance_per_run',
      (SELECT COALESCE(ROUND((AVG(distance) / 1000)::numeric, 1), 0)
         FROM user_activities
        WHERE type IN ('Run', 'TrailRun', 'VirtualRun', 'Race')
          AND created_at >= NOW() - INTERVAL '7 days'),

    -- ── Product Intelligence ──────────────────────────────────────────
    'top_shoe_models',
      (SELECT jsonb_agg(model_data)
         FROM (
           SELECT jsonb_build_object(
             'brand', m.brand_name,
             'model', m.model_name,
             'active_lockers', COUNT(DISTINCT g.user_id)
           ) AS model_data
           FROM user_gear_items g
           JOIN master_shoe_products m ON g.master_product_id = m.id
           WHERE g.is_retired = FALSE
             AND g.is_active = TRUE
           GROUP BY m.id, m.brand_name, m.model_name
           ORDER BY COUNT(DISTINCT g.user_id) DESC
           LIMIT 5
         ) top_models),

    'brand_distribution',
      (SELECT jsonb_agg(brand_data)
         FROM (
           SELECT jsonb_build_object(
             'brand', m.brand_name,
             'count', COUNT(DISTINCT g.id)
           ) AS brand_data
           FROM user_gear_items g
           JOIN master_shoe_products m ON g.master_product_id = m.id
           WHERE g.is_retired = FALSE
             AND g.is_active = TRUE
           GROUP BY m.brand_name
           ORDER BY COUNT(DISTINCT g.id) DESC
           LIMIT 5
         ) brand_stats),

    -- ── AI Usage Telemetry ───────────────────────────────────────────
    'ai_calls_24h',
      (SELECT COUNT(*)
         FROM ai_telemetry_logs
        WHERE created_at >= NOW() - INTERVAL '24 hours'),

    'ai_calls_7d',
      (SELECT COUNT(*)
         FROM ai_telemetry_logs
        WHERE created_at >= NOW() - INTERVAL '7 days'),

    'ai_tokens_24h',
      (SELECT COALESCE(SUM(total_tokens), 0)
         FROM ai_telemetry_logs
        WHERE created_at >= NOW() - INTERVAL '24 hours'),

    'ai_errors_24h',
      (SELECT COUNT(*)
         FROM ai_telemetry_logs
        WHERE success = FALSE
          AND created_at >= NOW() - INTERVAL '24 hours')

    )
  );
END;
$$;

-- ── Privileges (re-applied) ─────────────────────────────────────────────
REVOKE EXECUTE ON FUNCTION public.get_platform_telemetry() FROM anon, public;
GRANT  EXECUTE ON FUNCTION public.get_platform_telemetry() TO authenticated, service_role;

-- ── Fix: 'skipped' webhooks are not failed syncs ────────────────────────
--  The #18 version counted every non-'ok' status as failed. Skipped events
--  (e.g. non-run or duplicate webhook aspects) are routine, so only genuine
--  'error' rows count as failed. DROP first: migrations are applied by hand,
--  so the legacy integer-hour shape may still be present, and CREATE OR
--  REPLACE cannot change a function's return type.
DROP FUNCTION IF EXISTS public.get_hourly_sync_health();

CREATE FUNCTION public.get_hourly_sync_health()
RETURNS TABLE (
  bucket_hour timestamptz,
  success bigint,
  failed bigint
)
LANGUAGE plpgsql STABLE
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF auth.uid() IS DISTINCT FROM '2160b14e-6684-4b15-b333-0490955a2557'::uuid THEN
    RAISE insufficient_privilege;
  END IF;

  RETURN QUERY
  WITH hours AS (
    SELECT generate_series(
      date_trunc('hour', NOW()) - INTERVAL '23 hours',
      date_trunc('hour', NOW()),
      '1 hour'::interval
    ) AS h
  ),
  window_logs AS (
    SELECT
      date_trunc('hour', created_at) AS h,
      CASE WHEN status = 'ok' THEN 1 ELSE 0 END AS is_success,
      CASE WHEN status = 'error' THEN 1 ELSE 0 END AS is_failed
    FROM public.strava_webhook_logs
    WHERE created_at >= date_trunc('hour', NOW()) - INTERVAL '23 hours'
  )
  SELECT
    hours.h AS bucket_hour,
    COALESCE(SUM(w.is_success), 0)::bigint AS success,
    COALESCE(SUM(w.is_failed), 0)::bigint AS failed
  FROM hours
  LEFT JOIN window_logs w ON w.h = hours.h
  GROUP BY hours.h
  ORDER BY hours.h;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.get_hourly_sync_health() FROM anon, public;
GRANT  EXECUTE ON FUNCTION public.get_hourly_sync_health() TO authenticated, service_role;
