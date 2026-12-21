-- ═══════════════════════════════════════════════════════════════
-- Admin chart enhancements: richer RPC shapes for dashboard charts
--
-- 1. get_daily_growth gains per-day new_users / new_lockers columns
--    (accurate even for day 1 of the window — computed from data,
--    not diffed client-side).
-- 2. get_daily_retention gains cohort_size / retained_count and
--    returns NULL retention when the cohort is empty (distinct from
--    genuine 0% churn).
-- 3. get_hourly_sync_health switches from fixed calendar-day hours
--    to a rolling trailing 24h window of bucket_hour timestamps
--    (oldest → newest, ending at the current UTC hour).
--
-- Signatures change, so functions are DROPped and recreated.
-- All security guards from 20261221_admin_rpc_security_perf.sql are
-- preserved: SECURITY DEFINER, search_path, admin check, and
-- authenticated-only EXECUTE.
-- ═══════════════════════════════════════════════════════════════

-- ── 1. Daily Growth ─────────────────────────────────────────────
DROP FUNCTION IF EXISTS public.get_daily_growth(integer);

CREATE FUNCTION public.get_daily_growth(days integer DEFAULT 30)
RETURNS TABLE (
  date date,
  total_users bigint,
  total_lockers bigint,
  dau bigint,
  new_users bigint,
  new_lockers bigint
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
    -- First-ever gear date anchors the locker's true start; requiring at least one
    -- active item keeps retired users out. Filtering to active-only rows here would
    -- re-date replacement shoes and count existing lockers as new.
    SELECT g.user_id, MIN(g.created_at)::date AS first_day
    FROM public.user_gear_items g
    GROUP BY g.user_id
    HAVING bool_or(g.is_active)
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
    COALESCE(a.c, 0) AS dau,
    COALESCE(s.c, 0) AS new_users,
    COALESCE(gd.c, 0) AS new_lockers
  FROM date_series ds
  LEFT JOIN signups s    ON s.d  = ds.d
  LEFT JOIN gear_daily gd ON gd.d = ds.d
  LEFT JOIN daily_dau a  ON a.d  = ds.d
  ORDER BY ds.d;
END;
$$;

-- ── 2. Daily Retention — adds cohort stats, NULL when empty ─────
DROP FUNCTION IF EXISTS public.get_daily_retention(integer);

CREATE FUNCTION public.get_daily_retention(days integer DEFAULT 30)
RETURNS TABLE (
  date date,
  retention_7d numeric,
  cohort_size bigint,
  retained_count bigint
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
    pd.d AS date,
    CASE
      WHEN pd.cohort_size = 0 THEN NULL
      ELSE ROUND(pd.retained_count::numeric / pd.cohort_size * 100, 1)
    END AS retention_7d,
    pd.cohort_size,
    pd.retained_count
  FROM per_day pd
  ORDER BY pd.d;
END;
$$;

-- ── 3. Hourly Sync Health — rolling trailing 24h ────────────────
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
      CASE WHEN status != 'ok' THEN 1 ELSE 0 END AS is_failed
    FROM public.strava_webhook_logs
    WHERE created_at >= date_trunc('hour', NOW()) - INTERVAL '23 hours'
  )
  SELECT
    hours.h AS bucket_hour,
    COALESCE(SUM(wl.is_success), 0) AS success,
    COALESCE(SUM(wl.is_failed), 0) AS failed
  FROM hours
  LEFT JOIN window_logs wl ON wl.h = hours.h
  GROUP BY hours.h
  ORDER BY hours.h;
END;
$$;

-- ── Privileges: authenticated admins only ───────────────────────
REVOKE EXECUTE ON FUNCTION public.get_daily_growth(integer)    FROM anon, public;
REVOKE EXECUTE ON FUNCTION public.get_daily_retention(integer) FROM anon, public;
REVOKE EXECUTE ON FUNCTION public.get_hourly_sync_health()     FROM anon, public;

GRANT EXECUTE ON FUNCTION public.get_daily_growth(integer)    TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_daily_retention(integer) TO authenticated, service_role;
GRANT EXECUTE ON FUNCTION public.get_hourly_sync_health()     TO authenticated, service_role;
