-- Two owner-only reads for the admin page (web/admin.html). No table, grant or data changes.
-- Both answer NULL to anyone who is not the owner, like every other admin_ function. The page
-- shows "Not available yet" on their panels until this is applied.

-- Crashes, hangs and freezes: per version, and the newest fifty. Breadcrumbs are left out: they
-- are diagnostics the app sends about itself, not something that went wrong for a person.
-- The app reports a crash on a later launch, so `at` is when it happened, not when it arrived.
CREATE OR REPLACE FUNCTION public.admin_crashes(p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  WITH gate AS (SELECT public.is_owner() AS ok),
  c AS (
    SELECT d.id, d.user_id, d.kind, COALESCE(d.app_version, 'unknown') AS version, d.app_build,
           d.device_model, d.os_version, d.detail, d.recent_events,
           COALESCE(d.occurred_at, d.created_at) AS at, d.created_at
    FROM public.crash_diagnostics d
    WHERE d.kind <> 'breadcrumb'
      AND d.created_at > now() - make_interval(days => LEAST(GREATEST(COALESCE(p_days, 30), 1), 365))
  )
  SELECT CASE WHEN (SELECT ok FROM gate) THEN jsonb_build_object(
    'last_7d', (SELECT count(*) FROM c WHERE created_at > now() - interval '7 days'),
    'versions', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
               'version', v.version, 'crashes', v.crashes, 'freezes', v.freezes, 'other', v.other,
               'people', v.people, 'last', v.last) ORDER BY v.last DESC)
      FROM (
        SELECT version,
               count(*) FILTER (WHERE kind = 'crash') AS crashes,
               count(*) FILTER (WHERE kind = 'freeze') AS freezes,
               count(*) FILTER (WHERE kind NOT IN ('crash', 'freeze')) AS other,
               count(DISTINCT user_id) AS people,
               max(at) AS last
        FROM c GROUP BY version
      ) v), '[]'::jsonb),
    'recent', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
               'id', r.id, 'kind', r.kind, 'version', r.version, 'build', r.app_build,
               'device', r.device_model, 'os', r.os_version, 'who', u.username,
               'detail', left(r.detail, 1000), 'at', r.at, 'events', r.recent_events)
             ORDER BY r.at DESC)
      FROM (SELECT * FROM c ORDER BY at DESC LIMIT 50) r
      LEFT JOIN public.users u ON u.id = r.user_id), '[]'::jsonb)
  ) ELSE NULL END;
$function$;
REVOKE ALL ON FUNCTION public.admin_crashes(integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_crashes(integer) TO authenticated;

-- Invite codes made by hand or by the outreach job, with their uses, and how new people got in.
-- A use is an email let in by the code, which is not yet an account.
CREATE OR REPLACE FUNCTION public.admin_codes()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  WITH gate AS (SELECT public.is_owner() AS ok)
  SELECT CASE WHEN (SELECT ok FROM gate) THEN jsonb_build_object(
    'codes', COALESCE((
      SELECT jsonb_agg(jsonb_build_object(
               'code', c.code, 'note', c.note, 'uses', c.uses, 'max_uses', c.max_uses,
               'from', c.valid_from, 'until', c.valid_until,
               'outreach', COALESCE(c.note LIKE 'outreach %', FALSE))
             ORDER BY c.valid_from DESC, c.code)
      FROM public.invite_campaigns c), '[]'::jsonb),
    'ways_in_30d', COALESCE((
      SELECT jsonb_agg(jsonb_build_object('via', w.via, 'let_in', w.let_in, 'accounts', w.accounts)
                       ORDER BY w.let_in DESC, w.via)
      FROM (
        SELECT COALESCE(ae.via, CASE WHEN ae.note = 'invite request' THEN 'request' ELSE 'other' END) AS via,
               count(*) AS let_in,
               count(*) FILTER (WHERE EXISTS (
                 SELECT 1 FROM auth.users a WHERE lower(a.email) = ae.email)) AS accounts
        FROM public.allowed_emails ae
        WHERE ae.added_at > now() - interval '30 days'
        GROUP BY 1
      ) w), '[]'::jsonb)
  ) ELSE NULL END;
$function$;
REVOKE ALL ON FUNCTION public.admin_codes() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.admin_codes() TO authenticated;
