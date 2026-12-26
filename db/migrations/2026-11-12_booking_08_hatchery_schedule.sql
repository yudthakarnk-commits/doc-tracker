-- ══════════════════════════════════════════════════════════════════════════
-- 2026-11-12 — DOC Booking 8: per-weekday hatchery production schedule
--
-- STATUS: NOT YET APPLIED — needs files 01–07. Safe to re-run.
--
-- Why
--   A hatchery's standard output is not one number per day. The owner's
--   figures:
--     Chengkau    150,000 / day                 Mon Tue Thu Fri
--     Kluang       48,000 Mon & Thu, 96,000 Tue & Fri
--     Sg. Sayong   68,000 / day                 Mon Tue Thu Fri
--     K.Kangsar   100,000 / day                 Mon Tue Thu Fri
--     Kota        by-product chicks Mon–Sat, no standard figure
--     Nobody produces on Sunday.
--   Delivery date = hatch date = set date + 21, so a set date and its
--   delivery date fall on the same weekday and one schedule serves both.
--
--   hatchery_schedule holds one row per (hatchery, weekday) the hatchery
--   produces on; no row means no production that weekday. nominal NULL means
--   it produces but has no standard figure, so only a forecast gives it
--   supply (Kota). dow follows extract(dow): 0 = Sunday … 6 = Saturday.
--
--   supply_daily keeps its signature and columns. For delivery date D and
--   active hatchery H:
--     forecast for set date D − 21 exists → its broiler chicks, 'forecast'
--       (also on a weekday H does not normally produce: the forecast wins)
--     H produces on dow(D)                → coalesce(nominal, 0), 'nominal'
--     otherwise                           → 0, 'closed'
--
--   hatcheries.nominal_daily_capacity is superseded and nothing reads it any
--   more. The column stays so this file is additive; drop it in a later
--   clean-up once no deployed page or report selects it.
--
--   The table joins the realtime publication so an admin's schedule edit
--   reaches open pages.
-- ══════════════════════════════════════════════════════════════════════════


-- ── UP ────────────────────────────────────────────────────────────────────

BEGIN;

CREATE TABLE IF NOT EXISTS public.hatchery_schedule (
  hatchery_name text NOT NULL
                REFERENCES public.hatcheries(name) ON UPDATE CASCADE ON DELETE CASCADE,
  dow           smallint NOT NULL CHECK (dow BETWEEN 0 AND 6),
  nominal       integer CHECK (nominal >= 0),
  PRIMARY KEY (hatchery_name, dow)
);

-- DO UPDATE so a re-run restores the owner's figures after an edit.
INSERT INTO public.hatchery_schedule (hatchery_name, dow, nominal)
SELECT s.hatchery_name, s.dow, s.nominal
FROM (VALUES
  ('Chengkau',   1, 150000), ('Chengkau',   2, 150000), ('Chengkau',   4, 150000), ('Chengkau',   5, 150000),
  ('Kluang',     1,  48000), ('Kluang',     2,  96000), ('Kluang',     4,  48000), ('Kluang',     5,  96000),
  ('Sg. Sayong', 1,  68000), ('Sg. Sayong', 2,  68000), ('Sg. Sayong', 4,  68000), ('Sg. Sayong', 5,  68000),
  ('K.Kangsar',  1, 100000), ('K.Kangsar',  2, 100000), ('K.Kangsar',  4, 100000), ('K.Kangsar',  5, 100000),
  ('Kota', 1, NULL), ('Kota', 2, NULL), ('Kota', 3, NULL),
  ('Kota', 4, NULL), ('Kota', 5, NULL), ('Kota', 6, NULL)
) AS s(hatchery_name, dow, nominal)
ON CONFLICT (hatchery_name, dow) DO UPDATE SET nominal = excluded.nominal;

ALTER TABLE public.hatchery_schedule ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "Authenticated read hatchery_schedule" ON public.hatchery_schedule;
DROP POLICY IF EXISTS "Admin insert hatchery_schedule"       ON public.hatchery_schedule;
DROP POLICY IF EXISTS "Admin update hatchery_schedule"       ON public.hatchery_schedule;
DROP POLICY IF EXISTS "Admin delete hatchery_schedule"       ON public.hatchery_schedule;
CREATE POLICY "Authenticated read hatchery_schedule"
  ON public.hatchery_schedule FOR SELECT TO authenticated
  USING (true);
CREATE POLICY "Admin insert hatchery_schedule"
  ON public.hatchery_schedule FOR INSERT TO authenticated
  WITH CHECK (public.has_booking_role('admin'));
CREATE POLICY "Admin update hatchery_schedule"
  ON public.hatchery_schedule FOR UPDATE TO authenticated
  USING (public.has_booking_role('admin'))
  WITH CHECK (public.has_booking_role('admin'));
CREATE POLICY "Admin delete hatchery_schedule"
  ON public.hatchery_schedule FOR DELETE TO authenticated
  USING (public.has_booking_role('admin'));


CREATE OR REPLACE FUNCTION public.supply_daily(from_date date, to_date date)
RETURNS TABLE (delivery_date date, hatchery_name text, hatchery_type text,
               supply integer, source text, no_set boolean)
LANGUAGE sql STABLE SECURITY INVOKER
SET search_path = public, pg_temp
AS $$
  SELECT d::date,
         h.name,
         h.hatchery_type,
         CASE WHEN v.hatchery_name IS NOT NULL THEN v.broiler_chicks
              ELSE coalesce(s.nominal, 0) END,
         CASE WHEN v.hatchery_name IS NOT NULL THEN 'forecast'
              WHEN s.hatchery_name IS NOT NULL THEN 'nominal'
              ELSE 'closed' END,
         coalesce(v.no_set, false)
  FROM generate_series(from_date::timestamp, to_date::timestamp, interval '1 day') AS d
  CROSS JOIN public.hatcheries h
  LEFT JOIN public.v_forecast_daily v
         ON v.hatchery_name = h.name AND v.set_date = d::date - 21
  LEFT JOIN public.hatchery_schedule s
         ON s.hatchery_name = h.name AND s.dow = extract(dow FROM d)::int
  WHERE h.active
  ORDER BY d, h.sort_order NULLS LAST, h.name;
$$;

REVOKE ALL ON FUNCTION public.supply_daily(date, date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.supply_daily(date, date) TO authenticated;


DO $pub$
BEGIN
  -- A FOR ALL TABLES publication already carries it and refuses ADD TABLE.
  IF EXISTS (SELECT 1 FROM pg_publication
             WHERE pubname = 'supabase_realtime' AND NOT puballtables)
     AND NOT EXISTS (SELECT 1 FROM pg_publication_tables
                     WHERE pubname = 'supabase_realtime' AND schemaname = 'public'
                       AND tablename = 'hatchery_schedule') THEN
    ALTER PUBLICATION supabase_realtime ADD TABLE public.hatchery_schedule;
  END IF;
END
$pub$;

COMMIT;

SELECT 'booking_08 applied' AS result;


-- ── VERIFY ────────────────────────────────────────────────────────────────
-- SELECT hatchery_name, string_agg(dow || '=' || coalesce(nominal::text, 'forecast only'), ' ' ORDER BY dow)
-- FROM public.hatchery_schedule GROUP BY 1 ORDER BY 1;                  -- 5 rows, matches the table above
-- SELECT count(*), count(*) FILTER (WHERE dow = 0) FROM public.hatchery_schedule;   -- 22, 0
-- SELECT delivery_date, extract(dow FROM delivery_date) AS dow, hatchery_name, supply, source
-- FROM public.supply_daily(public.today_myt() + 30, public.today_myt() + 36);
--   -- 35 rows; Sunday all 'closed'; Wednesday only Kota 'nominal' 0; Kluang 48000 Mon/Thu, 96000 Tue/Fri
-- SELECT policyname, cmd FROM pg_policies
-- WHERE schemaname = 'public' AND tablename = 'hatchery_schedule' ORDER BY cmd;   -- DELETE, INSERT, SELECT, UPDATE
-- SELECT tablename FROM pg_publication_tables
-- WHERE pubname = 'supabase_realtime' AND tablename = 'hatchery_schedule';        -- 1 row
-- The full suite: db/tests/2026-11-10_booking_phase1_tests.sql


-- ── DOWN ──────────────────────────────────────────────────────────────────
-- Restores file 05's supply_daily (forecast, else hatcheries.nominal_daily_
-- capacity). Deploy a page that does not read hatchery_schedule first.
--
-- BEGIN;
-- CREATE OR REPLACE FUNCTION public.supply_daily(from_date date, to_date date)
-- RETURNS TABLE (delivery_date date, hatchery_name text, hatchery_type text,
--                supply integer, source text, no_set boolean)
-- LANGUAGE sql STABLE SECURITY INVOKER
-- SET search_path = public, pg_temp
-- AS $$
--   SELECT d::date, h.name, h.hatchery_type,
--          coalesce(v.broiler_chicks, h.nominal_daily_capacity),
--          CASE WHEN v.hatchery_name IS NULL THEN 'nominal' ELSE 'forecast' END,
--          coalesce(v.no_set, false)
--   FROM generate_series(from_date::timestamp, to_date::timestamp, interval '1 day') AS d
--   CROSS JOIN public.hatcheries h
--   LEFT JOIN public.v_forecast_daily v
--          ON v.hatchery_name = h.name AND v.set_date = d::date - 21
--   WHERE h.active
--   ORDER BY d, h.sort_order NULLS LAST, h.name;
-- $$;
-- ALTER PUBLICATION supabase_realtime DROP TABLE public.hatchery_schedule;   -- skip if FOR ALL TABLES
-- DROP TABLE IF EXISTS public.hatchery_schedule;
-- COMMIT;
