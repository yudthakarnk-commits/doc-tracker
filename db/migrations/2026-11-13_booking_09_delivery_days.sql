-- ══════════════════════════════════════════════════════════════════════════
-- 2026-11-13 — DOC Booking 9: regular delivery days, Planning moves
-- customers onto Kota's extra production days
--
-- STATUS: NOT YET APPLIED — needs files 01–08. Safe to re-run.
--
-- Why
--   The owner's rules: nobody books chicks on a Sunday, and customers
--   normally book Mon, Tue, Thu or Fri, the days the broiler hatcheries
--   produce. Only Kota (GP) may have chicks on other days (Wednesday,
--   Saturday, now and then a Sunday). When it does, Planning moves a
--   customer to collect on that day; sales never books it directly.
--
--   Delivery day
--     A weekday on which at least one active broiler hatchery has a
--     standard figure in hatchery_schedule. It is read from the schedule,
--     not hard-coded, so an admin's schedule change moves it. Today: Mon,
--     Tue, Thu, Fri. is_delivery_day() is the one SQL definition; the page
--     has the one JS mirror.
--
--   Production day
--     A delivery day, or a date whose set date (D − 21) has a forecast with
--     broiler chicks above 0 at any hatchery. Kota's odd Sunday is entered
--     as an exceptional forecast on that set date, not as a schedule row.
--
--   Where each rule bites
--     _booking_build refuses a new or changed delivery date that is not a
--     delivery day, for every role, so submit_booking and edit_booking both
--     follow it. A booking already on another day (placed there by Planning,
--     or made before this rule) stays editable as long as its date does not
--     change. There is no table CHECK, because Planning legitimately puts
--     bookings on Kota's extra days.
--
--     reschedule_booking is how Planning does that: it moves a pending or
--     confirmed booking to any date from today on that has production. It
--     skips the 23/28-day windows (the move is agreed with the customer) and
--     changes delivery_date only; status, is_late, lead_at_booking and the
--     booking reference, which carries the original date, stay as they were.
--     The old allocation belonged to the old date, so it is replaced or
--     cleared.
--
-- RPC added
--   reschedule_booking(p_id text, p_date date, p_allocations jsonb, p_reason text)
--     p_allocations NULL clears the allocation; otherwise
--     [{"hatchery":"Kota","qty":35000}, ...] summing to the booking qty.
-- Helpers added (callable by signed-in users)
--   is_delivery_day(d date), has_production(d date)
-- ══════════════════════════════════════════════════════════════════════════


-- ── UP ────────────────────────────────────────────────────────────────────

BEGIN;

CREATE OR REPLACE FUNCTION public.is_delivery_day(d date)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT EXISTS (
    SELECT 1
    FROM public.hatchery_schedule s
    JOIN public.hatcheries h ON h.name = s.hatchery_name
    WHERE s.dow = extract(dow FROM d)::int
      AND s.nominal IS NOT NULL
      AND h.hatchery_type <> 'gp'
      AND h.active);
$$;

-- 'Mon, Tue, Thu, Fri': the same rule as is_delivery_day, for error messages.
CREATE OR REPLACE FUNCTION public._delivery_days_text()
RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT coalesce(string_agg(
           (ARRAY['Sun', 'Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat'])[x.dow + 1], ', '
           ORDER BY (x.dow + 6) % 7),
         'none set up')
  FROM (SELECT DISTINCT s.dow
        FROM public.hatchery_schedule s
        JOIN public.hatcheries h ON h.name = s.hatchery_name
        WHERE s.nominal IS NOT NULL AND h.hatchery_type <> 'gp' AND h.active) x;
$$;

CREATE OR REPLACE FUNCTION public.has_production(d date)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT public.is_delivery_day(d)
      OR EXISTS (SELECT 1 FROM public.v_forecast_daily v
                 WHERE v.set_date = d - 21 AND v.broiler_chicks > 0 AND NOT v.no_set);
$$;


-- ── _booking_build: file 06's version plus the delivery-day check ─────────

CREATE OR REPLACE FUNCTION public._booking_build(base public.bookings, payload jsonb)
RETURNS public.bookings
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  r     public.bookings;
  bad   text;
  h     jsonb;
  birds numeric;
BEGIN
  IF payload IS NULL OR jsonb_typeof(payload) <> 'object' THEN
    RAISE EXCEPTION 'Booking data must be a JSON object';
  END IF;

  SELECT string_agg(k, ', ') INTO bad
  FROM jsonb_object_keys(payload) AS k
  WHERE k <> ALL (public._booking_editable_fields()) AND k <> 'qty';
  IF bad IS NOT NULL THEN
    RAISE EXCEPTION 'Unknown booking field(s): %', bad;
  END IF;

  -- qty is always derived from houses, never taken from the client.
  r := jsonb_populate_record(base, payload - 'qty');

  r.farm_name := nullif(btrim(r.farm_name), '');
  r.farm_code := nullif(btrim(r.farm_code), '');
  r.location  := nullif(btrim(r.location),  '');
  r.contact   := nullif(btrim(r.contact),   '');
  r.phone     := nullif(btrim(r.phone),     '');
  r.email     := nullif(btrim(r.email),     '');
  r.sales_rep := nullif(btrim(r.sales_rep), '');
  r.po_ref    := nullif(btrim(r.po_ref),    '');
  r.note      := nullif(btrim(r.note),      '');
  r.vaccines  := ARRAY(SELECT btrim(v) FROM unnest(r.vaccines) AS v
                       WHERE coalesce(btrim(v), '') <> '');

  IF r.farm_name IS NULL THEN
    RAISE EXCEPTION 'Farm is required';
  END IF;
  IF r.cust_type IS NULL OR r.cust_type NOT IN ('Customer', 'Contract farm', 'Own farm') THEN
    RAISE EXCEPTION 'Customer type is required (Customer, Contract farm or Own farm)';
  END IF;
  IF r.region IS NULL OR r.region NOT IN ('Northern', 'Central', 'Southern', 'East Coast', 'East Malaysia') THEN
    RAISE EXCEPTION 'Region is required (Northern, Central, Southern, East Coast or East Malaysia)';
  END IF;
  IF r.phone IS NULL THEN
    RAISE EXCEPTION 'Phone is required';
  END IF;
  IF r.email IS NOT NULL AND r.email !~ '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' THEN
    RAISE EXCEPTION 'Email address is not valid: %', r.email;
  END IF;
  IF r.sales_rep IS NULL THEN
    RAISE EXCEPTION 'Sales rep is required';
  END IF;
  IF r.delivery_date IS NULL THEN
    RAISE EXCEPTION 'Delivery date is required';
  END IF;
  -- Only a new or changed date is checked: a booking Planning moved onto an
  -- extra production day must stay editable in its other fields.
  IF base.delivery_date IS DISTINCT FROM r.delivery_date
     AND NOT public.is_delivery_day(r.delivery_date) THEN
    RAISE EXCEPTION 'No delivery on %: customers book on regular delivery days (%)',
      to_char(r.delivery_date, 'FMDay DD/MM/YYYY'), public._delivery_days_text();
  END IF;
  IF r.slot IS NULL OR r.slot NOT IN ('Morning (06:00–10:00)', 'Late morning (10:00–14:00)',
                                       'Afternoon (14:00–18:00)', 'Night (after 20:00)') THEN
    RAISE EXCEPTION 'Delivery time slot is required';
  END IF;
  IF r.flex_before IS NULL OR r.flex_before NOT BETWEEN 0 AND 7
     OR r.flex_after IS NULL OR r.flex_after NOT BETWEEN 0 AND 7 THEN
    RAISE EXCEPTION 'Date flexibility must be 0 to 7 days each way';
  END IF;
  IF r.tol_plus IS NULL OR r.tol_plus NOT BETWEEN 0 AND 20
     OR r.tol_minus IS NULL OR r.tol_minus NOT BETWEEN 0 AND 20 THEN
    RAISE EXCEPTION 'Accepted variance must be 0 to 20 %%';
  END IF;
  IF r.breed IS NULL OR NOT EXISTS (SELECT 1 FROM public.breeds WHERE code = r.breed AND active) THEN
    RAISE EXCEPTION 'Breed is required (unknown breed: %)', coalesce(r.breed, 'none');
  END IF;
  IF r.sex IS NULL OR r.sex NOT IN ('Sexing', 'No Sexing', 'Prefer Sexing') THEN
    RAISE EXCEPTION 'Sex is required (Sexing, No Sexing or Prefer Sexing)';
  END IF;
  IF r.cust_type = 'Contract farm' AND r.sex <> 'Prefer Sexing' THEN
    RAISE EXCEPTION 'Contract farm bookings are Prefer Sexing only';
  END IF;
  IF r.cust_type <> 'Contract farm' AND r.sex = 'Prefer Sexing' THEN
    RAISE EXCEPTION 'Prefer Sexing is for contract farms only: % bookings are Sexing or No Sexing', r.cust_type;
  END IF;
  IF cardinality(r.vaccines) = 0 THEN
    RAISE EXCEPTION 'At least one hatchery vaccine is required';
  END IF;

  IF r.houses IS NULL OR jsonb_typeof(r.houses) <> 'array' OR jsonb_array_length(r.houses) = 0 THEN
    RAISE EXCEPTION 'At least one house is required';
  END IF;
  FOR h IN SELECT e FROM jsonb_array_elements(r.houses) AS e LOOP
    birds := CASE WHEN jsonb_typeof(h -> 'birds') = 'number' THEN (h ->> 'birds')::numeric END;
    IF coalesce(jsonb_typeof(h -> 'name'), '') <> 'string' OR btrim(h ->> 'name') = ''
       OR birds IS NULL OR birds <= 0 OR birds <> trunc(birds) THEN
      RAISE EXCEPTION 'Each house needs a name and a whole number of birds above 0';
    END IF;
  END LOOP;

  r.qty := (SELECT sum((e ->> 'birds')::numeric)::int FROM jsonb_array_elements(r.houses) AS e);
  RETURN r;
END;
$$;


-- ── reschedule_booking ────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.reschedule_booking(
  p_id text, p_date date, p_allocations jsonb, p_reason text)
RETURNS void
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  b        public.bookings;
  v_reason text := nullif(btrim(p_reason), '');
  v_had    boolean;
  v_alloc  text;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Not signed in' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF NOT public.has_planning_role() THEN
    RAISE EXCEPTION 'Only Planning can move a booking to another delivery day'
      USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT * INTO b FROM public.bookings WHERE id = p_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Booking % not found', p_id;
  END IF;
  IF b.change_request IS NOT NULL THEN
    RAISE EXCEPTION 'Decide the pending change request first';
  END IF;
  IF b.status NOT IN ('pending', 'approved') THEN
    RAISE EXCEPTION 'Only pending or confirmed bookings can be moved';
  END IF;
  IF b.delivery_date < public.today_myt() THEN
    RAISE EXCEPTION 'This booking has already been delivered';
  END IF;

  IF p_date IS NULL OR p_date < public.today_myt() THEN
    RAISE EXCEPTION 'Choose a date from today on';
  END IF;
  IF p_date = b.delivery_date THEN
    RAISE EXCEPTION 'The booking is already on that date';
  END IF;
  IF NOT public.has_production(p_date) THEN
    RAISE EXCEPTION 'No hatchery produces on %: enter the forecast for that day first',
      to_char(p_date, 'FMDay DD/MM/YYYY');
  END IF;
  IF v_reason IS NULL THEN
    RAISE EXCEPTION 'Enter the reason for the move';
  END IF;

  UPDATE public.bookings SET delivery_date = p_date WHERE id = p_id;

  v_had   := EXISTS (SELECT 1 FROM public.booking_allocations WHERE booking_id = p_id);
  v_alloc := public._booking_set_allocations(p_id, b.qty,
               coalesce(nullif(p_allocations, 'null'::jsonb), '[]'::jsonb));
  IF NOT v_had AND v_alloc = 'allocation cleared' THEN
    v_alloc := NULL;
  END IF;

  PERFORM public._booking_log(p_id,
    format('Moved by Planning from %s to %s. Reason: %s',
           to_char(b.delivery_date, 'Dy DD/MM/YYYY'), to_char(p_date, 'Dy DD/MM/YYYY'), v_reason)
    || coalesce(' · ' || v_alloc, ''));
END;
$$;


-- ── privileges ────────────────────────────────────────────────────────────
-- Supabase grants EXECUTE on new functions to anon and authenticated by
-- default, so both are revoked explicitly, not just PUBLIC.

REVOKE ALL ON FUNCTION
  public.is_delivery_day(date),
  public.has_production(date),
  public.reschedule_booking(text, date, jsonb, text)
FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION
  public.is_delivery_day(date),
  public.has_production(date),
  public.reschedule_booking(text, date, jsonb, text)
TO authenticated;

REVOKE ALL ON FUNCTION
  public._delivery_days_text(),
  public._booking_build(public.bookings, jsonb)
FROM PUBLIC, anon, authenticated;

COMMIT;

SELECT 'booking_09 applied' AS result;


-- ── VERIFY ────────────────────────────────────────────────────────────────
-- SELECT d::date, to_char(d, 'Dy') AS dow, public.is_delivery_day(d::date), public.has_production(d::date)
-- FROM generate_series((public.today_myt() + 30)::timestamp, (public.today_myt() + 36)::timestamp, interval '1 day') AS d;
--   -- is_delivery_day true on Mon, Tue, Thu, Fri only; has_production also true
--   -- on any day with a forecast above 0 (e.g. Kota on a Wednesday)
-- SELECT public._delivery_days_text();                                   -- Mon, Tue, Thu, Fri
-- Bookings already on a day with no production (Planning should move them):
-- SELECT id, delivery_date, to_char(delivery_date, 'Dy') AS dow, status, qty
-- FROM public.bookings
-- WHERE status IN ('pending', 'change_pending', 'approved')
--   AND delivery_date >= public.today_myt()
--   AND NOT public.has_production(delivery_date)
-- ORDER BY delivery_date;
-- SELECT has_function_privilege('anon', 'public.reschedule_booking(text, date, jsonb, text)', 'EXECUTE'),          -- false
--        has_function_privilege('authenticated', 'public.reschedule_booking(text, date, jsonb, text)', 'EXECUTE'); -- true
-- The full suite: db/tests/2026-11-10_booking_phase1_tests.sql


-- ── DOWN ──────────────────────────────────────────────────────────────────
-- Bookings already moved keep their dates. Restore _booking_build first (it
-- calls is_delivery_day): re-run its CREATE OR REPLACE block from file 06.
-- Then:
--
-- BEGIN;
-- DROP FUNCTION IF EXISTS public.reschedule_booking(text, date, jsonb, text);
-- DROP FUNCTION IF EXISTS public.has_production(date);
-- DROP FUNCTION IF EXISTS public._delivery_days_text();
-- DROP FUNCTION IF EXISTS public.is_delivery_day(date);
-- COMMIT;
