-- Read-only daily numbers for the local analytics dashboard (analytics/). Safe to re-run.
-- Only the service role can call it; it never writes.
-- "Active" = a session was created or refreshed that day (the app refreshes its token while open).
-- DEV campus sample data (school 'dev', @popupdev.test accounts) is left out.

CREATE OR REPLACE FUNCTION public.analytics_daily(p_days INTEGER DEFAULT 14, p_tz TEXT DEFAULT 'America/Los_Angeles')
RETURNS TABLE (
  day             DATE,
  active_users    BIGINT,
  new_users       BIGINT,
  listings        BIGINT,
  payments_paid   BIGINT,
  paid_cents      BIGINT
)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, auth, pg_temp
AS $$
  WITH days AS (
    SELECT generate_series(
      (now() AT TIME ZONE p_tz)::date - (p_days - 1),
      (now() AT TIME ZONE p_tz)::date,
      interval '1 day'
    )::date AS day
  ),
  real_users AS (
    SELECT id, created_at FROM auth.users WHERE coalesce(email, '') NOT ILIKE '%@popupdev.test'
  ),
  touches AS (
    -- A session row only keeps its first and latest refresh, so today is exact but past days undercount.
    SELECT s.user_id, (s.created_at AT TIME ZONE 'UTC' AT TIME ZONE p_tz)::date AS day FROM auth.sessions s
    UNION
    SELECT s.user_id, (coalesce(s.refreshed_at, s.updated_at) AT TIME ZONE 'UTC' AT TIME ZONE p_tz)::date FROM auth.sessions s
  )
  SELECT
    d.day,
    (SELECT count(DISTINCT t.user_id) FROM touches t JOIN real_users u ON u.id = t.user_id WHERE t.day = d.day),
    (SELECT count(*) FROM real_users u WHERE (u.created_at AT TIME ZONE p_tz)::date = d.day),
    (SELECT count(*) FROM products p WHERE (p.created_at AT TIME ZONE p_tz)::date = d.day AND coalesce(p.school, '') <> 'dev'),
    (SELECT count(*) FROM payment_sessions ps WHERE ps.status = 'paid' AND (ps.updated_at AT TIME ZONE p_tz)::date = d.day),
    (SELECT coalesce(sum(ps.amount_cents), 0) FROM payment_sessions ps WHERE ps.status = 'paid' AND (ps.updated_at AT TIME ZONE p_tz)::date = d.day)
  FROM days d
  ORDER BY d.day;
$$;

REVOKE ALL ON FUNCTION public.analytics_daily(INTEGER, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.analytics_daily(INTEGER, TEXT) TO service_role;
