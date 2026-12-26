-- ══════════════════════════════════════════════════════════════════════════
-- 2026-11-10 — DOC Booking 5/5: read views, supply function and RLS policies
--
-- STATUS: NOT YET APPLIED — needs files 01–04. Apply files 01 → 05 in order.
--
-- Why
--   The page reads capacity and demand from here instead of recomputing it,
--   so the calendar, the Planning board and the approval queue cannot drift
--   apart on how forecast chicks become supply.
--
--   v_forecast_daily  one row per forecast (hatchery, set date) with broiler
--                     and PS chicks and broiler chicks by breed.
--   supply_daily()    broiler supply per delivery date and hatchery. This is
--                     a function over a date range, not a view, because a
--                     day with no forecast still needs a row (nominal
--                     capacity), and a view cannot invent dates without an
--                     unbounded calendar.
--   v_booked_daily    booked chicks per delivery date, allocated hatchery
--                     (NULL = not allocated yet), breed and customer type.
--
--   All three run with the caller's rights (security_invoker), so they show
--   exactly what the tables' SELECT policies allow.
--
-- RLS
--   Every signed-in user may read every booking table: sales need the
--   capacity picture, and the brief gives read access to all roles.
--   bookings, booking_allocations, booking_log, booking_sends, forecasts,
--   forecast_lines and forecast_revisions get NO insert/update/delete policy
--   on purpose: the RPCs in file 04 are the only writers.
--
--   The exceptions are plain settings with no business rule behind them:
--   hatcheries (admin edits nominal capacity), hatchery_contacts and
--   app_settings (Planning edits owners and the CC list), and
--   forecast_reminders (the page logs a manual reminder it has just sent).
-- ══════════════════════════════════════════════════════════════════════════


-- ── UP ────────────────────────────────────────────────────────────────────

BEGIN;

-- ── views ─────────────────────────────────────────────────────────────────

CREATE OR REPLACE VIEW public.v_forecast_daily
WITH (security_invoker = on) AS
SELECT f.hatchery_name,
       h.hatchery_type,
       f.set_date,
       f.set_date + 21                         AS hatch_date,
       f.no_set,
       coalesce(t.broiler, 0)::int             AS broiler_chicks,
       coalesce(t.ps, 0)::int                  AS ps_chicks,
       coalesce(t.by_breed, '{}'::jsonb)       AS broiler_by_breed,
       f.late_entry,
       f.updated_at
FROM public.forecasts f
JOIN public.hatcheries h ON h.name = f.hatchery_name
LEFT JOIN LATERAL (
  SELECT sum(s.broiler)                        AS broiler,
         sum(s.ps)                             AS ps,
         jsonb_object_agg(fl.breed, s.broiler) AS by_breed
  FROM public.forecast_lines fl
  CROSS JOIN LATERAL public.forecast_line_split(fl.eggs_set, fl.hatch_pct, fl.byproduct_pct, h.hatchery_type) s
  WHERE fl.forecast_id = f.id
) t ON true;

CREATE OR REPLACE VIEW public.v_booked_daily
WITH (security_invoker = on) AS
SELECT b.delivery_date,
       a.hatchery_name,
       b.breed,
       b.cust_type,
       sum(coalesce(a.qty, b.qty))::int AS qty,
       count(DISTINCT b.id)::int        AS bookings
FROM public.bookings b
LEFT JOIN public.booking_allocations a ON a.booking_id = b.id
WHERE b.status IN ('pending', 'change_pending', 'approved')
GROUP BY b.delivery_date, a.hatchery_name, b.breed, b.cust_type;

-- Supply for delivery date D at hatchery H: the forecast for set date D − 21
-- when one exists (Kota: by-product only, already so in broiler_chicks),
-- otherwise H's nominal daily capacity. A "no egg setting" forecast is a
-- forecast of 0, not a fallback to nominal.
CREATE OR REPLACE FUNCTION public.supply_daily(from_date date, to_date date)
RETURNS TABLE (delivery_date date, hatchery_name text, hatchery_type text,
               supply integer, source text, no_set boolean)
LANGUAGE sql STABLE SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
  SELECT d::date,
         h.name,
         h.hatchery_type,
         coalesce(v.broiler_chicks, h.nominal_daily_capacity),
         CASE WHEN v.hatchery_name IS NULL THEN 'nominal' ELSE 'forecast' END,
         coalesce(v.no_set, false)
  FROM generate_series(from_date::timestamp, to_date::timestamp, interval '1 day') AS d
  CROSS JOIN public.hatcheries h
  LEFT JOIN public.v_forecast_daily v
         ON v.hatchery_name = h.name AND v.set_date = d::date - 21
  WHERE h.active
  ORDER BY d, h.sort_order NULLS LAST, h.name;
$$;

REVOKE ALL ON FUNCTION public.supply_daily(date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.supply_daily(date, date) TO authenticated;

REVOKE ALL ON public.v_forecast_daily, public.v_booked_daily FROM anon;
GRANT SELECT ON public.v_forecast_daily, public.v_booked_daily TO authenticated;


-- ── RLS ───────────────────────────────────────────────────────────────────
-- Files 01–03 already enabled RLS; repeated here so this file alone states
-- the full access picture.

ALTER TABLE public.breeds              ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.hatcheries          ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.hatchery_contacts   ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.app_settings        ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.bookings            ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.booking_allocations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.booking_log         ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.booking_sends       ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.forecasts           ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.forecast_lines      ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.forecast_revisions  ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.forecast_reminders  ENABLE ROW LEVEL SECURITY;

-- Read: every signed-in user, every table.
DO $read$
DECLARE
  t text;
BEGIN
  FOREACH t IN ARRAY ARRAY[
    'breeds', 'hatcheries', 'hatchery_contacts', 'app_settings',
    'bookings', 'booking_allocations', 'booking_log', 'booking_sends',
    'forecasts', 'forecast_lines', 'forecast_revisions', 'forecast_reminders'
  ] LOOP
    EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', 'Authenticated read ' || t, t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR SELECT TO authenticated USING (true)',
                   'Authenticated read ' || t, t);
  END LOOP;
END
$read$;

DROP POLICY IF EXISTS "Admin update hatcheries" ON public.hatcheries;
CREATE POLICY "Admin update hatcheries"
  ON public.hatcheries FOR UPDATE TO authenticated
  USING (public.has_booking_role('admin'))
  WITH CHECK (public.has_booking_role('admin'));

DROP POLICY IF EXISTS "Planning insert hatchery_contacts" ON public.hatchery_contacts;
DROP POLICY IF EXISTS "Planning update hatchery_contacts" ON public.hatchery_contacts;
CREATE POLICY "Planning insert hatchery_contacts"
  ON public.hatchery_contacts FOR INSERT TO authenticated
  WITH CHECK (public.has_planning_role());
CREATE POLICY "Planning update hatchery_contacts"
  ON public.hatchery_contacts FOR UPDATE TO authenticated
  USING (public.has_planning_role())
  WITH CHECK (public.has_planning_role());

DROP POLICY IF EXISTS "Planning insert app_settings" ON public.app_settings;
DROP POLICY IF EXISTS "Planning update app_settings" ON public.app_settings;
CREATE POLICY "Planning insert app_settings"
  ON public.app_settings FOR INSERT TO authenticated
  WITH CHECK (public.has_planning_role());
CREATE POLICY "Planning update app_settings"
  ON public.app_settings FOR UPDATE TO authenticated
  USING (public.has_planning_role())
  WITH CHECK (public.has_planning_role());

-- Manual sends only, logged as the caller. Automatic sends come from the
-- Edge Function with the service role, which bypasses RLS.
DROP POLICY IF EXISTS "Authenticated log manual forecast_reminders" ON public.forecast_reminders;
CREATE POLICY "Authenticated log manual forecast_reminders"
  ON public.forecast_reminders FOR INSERT TO authenticated
  WITH CHECK (NOT auto AND sent_by = auth.uid());

COMMIT;


-- ── VERIFY ────────────────────────────────────────────────────────────────
-- SELECT tablename, policyname, cmd FROM pg_policies
-- WHERE schemaname='public'
--   AND tablename IN ('breeds','hatcheries','hatchery_contacts','app_settings',
--                     'bookings','booking_allocations','booking_log','booking_sends',
--                     'forecasts','forecast_lines','forecast_revisions','forecast_reminders')
-- ORDER BY tablename, cmd;          -- 12 SELECT + 1 hatcheries UPDATE + 2 + 2 + 1 INSERT = 18 rows
-- SELECT * FROM public.supply_daily(public.today_myt(), public.today_myt() + 6);  -- 35 rows, all 'nominal' until forecasts exist


-- ── DOWN ──────────────────────────────────────────────────────────────────
-- Leaves RLS enabled with no policies, which closes the tables to clients
-- until they are dropped by the DOWN blocks of files 03, 02 and 01.
--
-- BEGIN;
-- DROP POLICY IF EXISTS "Authenticated log manual forecast_reminders" ON public.forecast_reminders;
-- DROP POLICY IF EXISTS "Planning update app_settings"      ON public.app_settings;
-- DROP POLICY IF EXISTS "Planning insert app_settings"      ON public.app_settings;
-- DROP POLICY IF EXISTS "Planning update hatchery_contacts" ON public.hatchery_contacts;
-- DROP POLICY IF EXISTS "Planning insert hatchery_contacts" ON public.hatchery_contacts;
-- DROP POLICY IF EXISTS "Admin update hatcheries"           ON public.hatcheries;
-- DO $read$
-- DECLARE t text;
-- BEGIN
--   FOREACH t IN ARRAY ARRAY[
--     'breeds', 'hatcheries', 'hatchery_contacts', 'app_settings',
--     'bookings', 'booking_allocations', 'booking_log', 'booking_sends',
--     'forecasts', 'forecast_lines', 'forecast_revisions', 'forecast_reminders'
--   ] LOOP
--     EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', 'Authenticated read ' || t, t);
--   END LOOP;
-- END
-- $read$;
-- DROP FUNCTION IF EXISTS public.supply_daily(date, date);
-- DROP VIEW IF EXISTS public.v_booked_daily;
-- DROP VIEW IF EXISTS public.v_forecast_daily;
-- COMMIT;
