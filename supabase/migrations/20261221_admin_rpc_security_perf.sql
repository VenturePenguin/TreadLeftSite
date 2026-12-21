-- ═══════════════════════════════════════════════════════════════
-- Admin RPC security hardening + performance rewrite
--
-- 1. All four admin RPCs become SECURITY DEFINER with an explicit
--    admin authorization guard (same uid check as the "Admin read"
--    RLS policies) and are revoked from anon/public.
--    NOTE: get_platform_telemetry previously had NO admin check and
--    was executable by anon — a live data exposure. Fixed here.
-- 2. get_daily_growth rewritten set-based (single-pass daily CTEs +
--    cumulative window sums, half-open timestamp ranges) instead of
--    30 x 3 correlated scans with index-defeating ::date casts —
--    the old shape blew the 8s authenticated statement_timeout.
-- 3. Retention redefined as a rolling 7-day signup cohort measuring
--    activity on days 1-7 after signup (day-0 onboarding excluded).
-- 4. Plain created_at indexes for the scanned tables.
-- ═══════════════════════════════════════════════════════════════

-- ── Indexes ─────────────────────────────────────────────────────
CREATE INDEX IF NOT EXISTS idx_users_created_at ON public.users (created_at);
CREATE INDEX IF NOT EXISTS idx_user_gear_items_created_at ON public.user_gear_items (created_at);
CREATE INDEX IF NOT EXISTS idx_user_activities_created_at ON public.user_activities (created_at);

-- ── 1. Daily Growth ─────────────────────────────────────────────
CREATE OR REPLACE FUNCTION public.get_daily_growth(days integer DEFAULT 30)
RETURNS TABLE (
  date date,
  total_users bigint,
  total_lockers bigint,
  dau bigint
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
  WITH date_series AS (
    SELECT generate_series(
      (CURRENT_DATE - (days - 1))::date,
      CURRENT_DATE,
      '1 day'::interval
    )::date AS d
  ),
  signups AS (
    SELECT u.created_at::date AS d, COUNT(*) AS c
    FROM public.users u
    WHERE u.created_at >= (CURRENT_DATE - (days - 1))::timestamptz
      AND u.created_at <  (CURRENT_DATE + 1)::timestamptz
    GROUP BY 1
  ),
  base_users AS (
    SELECT COUNT(*) AS c FROM public.users
    WHERE created_at < (CURRENT_DATE - (days - 1))::timestamptz
  ),
  gear_first AS (
    SELECT g.user_id, MIN(g.created_at)::date AS first_day
    FROM public.user_gear_items g
    WHERE g.is_active = true
    GROUP BY g.user_id
  ),
  gear_daily AS (
    SELECT first_day AS d, COUNT(*) AS c
    FROM gear_first
    WHERE first_day >= (CURRENT_DATE - (days - 1))::date
    GROUP BY 1
  ),
  base_lockers AS (
    SELECT COUNT(*) AS c FROM gear_first
    WHERE first_day < (CURRENT_DATE - (days - 1))::date
  ),
  daily_dau AS (
    SELECT a.created_at::date AS d, COUNT(DISTINCT a.user_id) AS c
    FROM public.user_activities a
    WHERE a.created_at >= (CURRENT_DATE - (days - 1))::timestamptz
      AND a.created_at <  (CURRENT_DATE + 1)::timestamptz
    GROUP BY 1
  )
  SELECT
    ds.d AS date,
    ((SELECT c FROM base_users) + COALESCE(SUM(COALESCE(s.c, 0)) OVER (ORDER BY ds.d ROWS UNBOUNDED PRECEDING), 0))::bigint AS total_users,
    ((SELECT c FROM base_lockers) + COALESCE(SUM(COALESCE(gd.c, 0)) OVER (ORDER BY ds.d ROWS UNBOUNDED PRECEDING), 0))::bigint AS total_lockers,
    COALESCE(a.c, 0) AS dau
  FROM date_series ds
  LEFT JOIN signups s    ON s.d  = ds.d
  LEFT JOIN gear_daily gd ON gd.d = ds.d
  LEFT JOIN daily_dau a  ON a.d  = ds.d
  ORDER BY ds.d;
END;
$$;

-- ── 2. Daily Retention — rolling 7-day signup cohort ────────────
-- For each day d: cohort = users who signed up in [d-13, d-7];
-- retained = share with activity on days 1-7 after signup
-- (strictly after signup day, within 7 days of it).
CREATE OR REPLACE FUNCTION public.get_daily_retention(days integer DEFAULT 30)
RETURNS TABLE (
  date date,
  retention_7d numeric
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
  WITH date_series AS (
    SELECT generate_series(
      (CURRENT_DATE - (days - 1))::date,
      CURRENT_DATE,
      '1 day'::interval
    )::date AS d
  ),
  cohort AS (
    SELECT
      u.id,
      u.created_at::date AS signup_date,
      EXISTS (
        SELECT 1
        FROM public.user_activities ua
        WHERE ua.user_id = u.id
          AND ua.created_at::date >  u.created_at::date
          AND ua.created_at::date <= u.created_at::date + 7
      ) AS retained
    FROM public.users u
    WHERE u.created_at >= (CURRENT_DATE - days - 12)::timestamptz
      AND u.created_at <  (CURRENT_DATE - 6)::timestamptz
  ),
  per_day AS (
    SELECT
      ds.d,
      COUNT(c.id) AS cohort_size,
      COUNT(c.id) FILTER (WHERE c.retained) AS retained_count
    FROM date_series ds
    LEFT JOIN cohort c ON c.signup_date BETWEEN ds.d - 13 AND ds.d - 7
    GROUP BY ds.d
  )
  SELECT
    d AS date,
    CASE
      WHEN cohort_size = 0 THEN 0
      ELSE ROUND(retained_count::numeric / cohort_size * 100, 1)
    END AS retention_7d
  FROM per_day
  ORDER BY d;
END;
$$;

-- ── 3. Hourly Sync Health ───────────────────────────────────────
CREATE OR REPLACE FUNCTION public.get_hourly_sync_health()
RETURNS TABLE (
  hour integer,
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
    SELECT generate_series(0, 23) AS h
  ),
  today_logs AS (
    SELECT
      EXTRACT(HOUR FROM created_at)::integer AS h,
      CASE WHEN status = 'ok' THEN 1 ELSE 0 END AS is_success,
      CASE WHEN status != 'ok' THEN 1 ELSE 0 END AS is_failed
    FROM public.strava_webhook_logs
    WHERE created_at >= CURRENT_DATE
  )
  SELECT
    hours.h AS hour,
    COALESCE(SUM(tl.is_success), 0) AS success,
    COALESCE(SUM(tl.is_failed), 0) AS failed
  FROM hours
  LEFT JOIN today_logs tl ON tl.h = hours.h
  GROUP BY hours.h
  ORDER BY hours.h;
END;
$$;

-- ── 4. Platform Telemetry — add admin guard + rolling retention ─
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
          AND updated_at >= NOW() - INTERVAL '24 hours'),

    'total_activities_24h',
      (SELECT COUNT(*)
         FROM user_activities
        WHERE created_at >= NOW() - INTERVAL '24 hours'),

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

-- ── Privileges: authenticated admins only ───────────────────────
REVOKE EXECUTE ON FUNCTION public.get_daily_growth(integer)    FROM anon, public;
REVOKE EXECUTE ON FUNCTION public.get_daily_retention(integer) FROM anon, public;
REVOKE EXECUTE ON FUNCTION public.get_hourly_sync_health()     FROM anon, public;
REVOKE EXECUTE ON FUNCTION public.get_platform_telemetry()     FROM anon, public;

GRANT EXECUTE ON FUNCTION public.get_daily_growth(integer)    TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_daily_retention(integer) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_hourly_sync_health()     TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_platform_telemetry()     TO authenticated, service_role;
