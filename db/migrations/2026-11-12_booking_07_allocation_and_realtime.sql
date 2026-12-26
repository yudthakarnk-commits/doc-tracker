-- ══════════════════════════════════════════════════════════════════════════
-- 2026-11-12 — DOC Booking 7: allocate confirmed bookings, realtime feed
--
-- STATUS: NOT YET APPLIED — needs files 01–06. Safe to re-run.
--
-- Why
--   Allocating a confirmed booking
--     decide_booking only allocates while a booking waits for a decision,
--     so a booking approved without an allocation (or whose allocation was
--     cleared) could never be placed at a hatchery. allocate_booking lets
--     Planning set or replace the allocation of an approved booking without
--     touching its status. Allocation is internal planning, not a change to
--     the customer's order, so the 23/28-day windows do not apply; it is
--     open until the delivery day. Capacity is not enforced: forecasts are
--     estimates, and the page warns instead.
--
--   Realtime
--     The page refreshes itself on postgres_changes events, but a new
--     Supabase project starts with an empty supabase_realtime publication,
--     so no event ever arrived and the page showed capacity from whenever it
--     was first loaded. The booking and forecast tables are added to the
--     publication here. Realtime still applies each table's SELECT policy.
-- ══════════════════════════════════════════════════════════════════════════


-- ── UP ────────────────────────────────────────────────────────────────────

BEGIN;

-- p_allocations: [{"hatchery":"Kluang","qty":30000}, ...] replaces the
-- allocation (must sum to qty); [] clears it. NULL is refused.
CREATE OR REPLACE FUNCTION public.allocate_booking(p_id text, p_allocations jsonb)
RETURNS void
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  b       public.bookings;
  v_alloc text;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Not signed in' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF NOT public.has_planning_role() THEN
    RAISE EXCEPTION 'Only Planning can allocate bookings'
      USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT * INTO b FROM public.bookings WHERE id = p_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Booking % not found', p_id;
  END IF;
  IF b.status <> 'approved' THEN
    RAISE EXCEPTION 'Only confirmed bookings can be allocated here; pending ones are allocated when approved';
  END IF;
  IF b.delivery_date < public.today_myt() THEN
    RAISE EXCEPTION 'This booking has already been delivered';
  END IF;
  IF p_allocations IS NULL OR jsonb_typeof(p_allocations) = 'null' THEN
    RAISE EXCEPTION 'Enter an allocation';
  END IF;

  v_alloc := public._booking_set_allocations(p_id, b.qty, p_allocations);
  PERFORM public._booking_log(p_id, upper(left(v_alloc, 1)) || substr(v_alloc, 2));
END;
$$;

REVOKE ALL ON FUNCTION public.allocate_booking(text, jsonb) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.allocate_booking(text, jsonb) TO authenticated;


DO $pub$
DECLARE
  t text;
BEGIN
  -- A FOR ALL TABLES publication already carries them and refuses ADD TABLE.
  IF NOT EXISTS (SELECT 1 FROM pg_publication
                 WHERE pubname = 'supabase_realtime' AND NOT puballtables) THEN
    RETURN;
  END IF;
  FOREACH t IN ARRAY ARRAY['bookings', 'booking_allocations', 'forecasts', 'forecast_lines'] LOOP
    IF NOT EXISTS (SELECT 1 FROM pg_publication_tables
                   WHERE pubname = 'supabase_realtime' AND schemaname = 'public' AND tablename = t) THEN
      EXECUTE format('ALTER PUBLICATION supabase_realtime ADD TABLE public.%I', t);
    END IF;
  END LOOP;
END
$pub$;

COMMIT;

SELECT 'booking_07 applied' AS result;


-- ── VERIFY ────────────────────────────────────────────────────────────────
-- SELECT has_function_privilege('anon', 'public.allocate_booking(text, jsonb)', 'EXECUTE'),           -- false
--        has_function_privilege('authenticated', 'public.allocate_booking(text, jsonb)', 'EXECUTE');  -- true
-- SELECT tablename FROM pg_publication_tables
-- WHERE pubname = 'supabase_realtime' AND schemaname = 'public'
--   AND tablename IN ('bookings', 'booking_allocations', 'forecasts', 'forecast_lines');            -- 4 rows
-- The full suite: db/tests/2026-11-10_booking_phase1_tests.sql


-- ── DOWN ──────────────────────────────────────────────────────────────────
-- Allocations already saved stay. Drop from the publication only the tables
-- this file added (check pg_publication_tables first if others were there).
--
-- BEGIN;
-- DROP FUNCTION IF EXISTS public.allocate_booking(text, jsonb);
-- ALTER PUBLICATION supabase_realtime
--   DROP TABLE public.bookings, public.booking_allocations, public.forecasts, public.forecast_lines;
-- COMMIT;
