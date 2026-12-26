-- ══════════════════════════════════════════════════════════════════════════
-- 2026-11-10 — DOC Booking phase 1 tests (STAGING ONLY)
--
-- Run top to bottom in the Supabase SQL editor of the STAGING project, after
-- migrations 2026-11-10_booking_01 … _05, 2026-11-12_booking_06 … _08 and
-- 2026-11-13_booking_09. Everything happens inside one
-- transaction that is rolled back, so nothing is left behind.
--
-- Result
--   Pass: the last result shows 'ALL TESTS PASSED'.
--   Fail: the editor stops on an error starting with "FAIL <what>". Run
--   ROLLBACK; before anything else in that tab.
--
-- Test users
--   Five throwaway users are inserted into auth.users with fixed ids
--   (aaaaaaaa-0000-4000-8000-00000000000N, emails @example.invalid) and given
--   profiles rows, rather than borrowing real staging accounts, so the roles
--   are exactly what each test needs. If an auth trigger already creates a
--   profiles row on signup, the profiles insert below updates it instead.
--   If profiles has other NOT NULL columns on staging, add them there.
--
--   auth.uid() is switched between users by setting request.jwt.claims
--   (pg_temp.as_user). Most calls run as postgres with those claims, which
--   exercises the functions' own role checks; the RLS section switches to
--   the authenticated and anon roles to prove clients cannot write directly.
--
-- Dates
--   The 2026-11-27 boundary is tested with booking_window's pinned ref.
--   Bookings may only be made on delivery days (Mon, Tue, Thu, Fri), so every
--   booking date comes from pg_temp.dday(n), the first delivery day on or
--   after today+n, and lead assertions use that date's real lead. A delivery
--   day is never more than 2 days after any date, so dday(40) is open,
--   dday(23) lands in the 23–27 late window and dday(10) is closed, on any
--   day the script runs. Schedule and off-day tests pick their weekday with
--   pg_temp.next_dow, 40+ days out so the set dates stay clear of the
--   forecast tests' dates.
-- ══════════════════════════════════════════════════════════════════════════

BEGIN;

-- ── helpers ───────────────────────────────────────────────────────────────

CREATE FUNCTION pg_temp.ok(cond boolean, label text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  IF NOT coalesce(cond, false) THEN
    RAISE EXCEPTION 'FAIL %', label;
  END IF;
END;
$$;

CREATE FUNCTION pg_temp.expect_error(stmt text, pattern text, label text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE stmt;
  EXCEPTION WHEN others THEN
    IF SQLERRM ILIKE pattern THEN
      RETURN;
    END IF;
    RAISE EXCEPTION 'FAIL %: expected an error like "%", got "%"', label, pattern, SQLERRM;
  END;
  RAISE EXCEPTION 'FAIL %: expected an error, none was raised', label;
END;
$$;

CREATE TEMP TABLE t_users (
  k        text PRIMARY KEY,
  id       uuid NOT NULL,
  email    text NOT NULL,
  name     text NOT NULL,
  roles    text[] NOT NULL,
  hatchery text
) ON COMMIT DROP;

INSERT INTO t_users VALUES
  ('sales1',   'aaaaaaaa-0000-4000-8000-000000000001', 'booking-test-sales1@example.invalid',   'Test Sales 1', '{sales}',    NULL),
  ('sales2',   'aaaaaaaa-0000-4000-8000-000000000002', 'booking-test-sales2@example.invalid',   'Test Sales 2', '{sales}',    NULL),
  ('planner',  'aaaaaaaa-0000-4000-8000-000000000003', 'booking-test-planner@example.invalid',  'Test Planner', '{planner}',  NULL),
  ('approver', 'aaaaaaaa-0000-4000-8000-000000000004', 'booking-test-approver@example.invalid', 'Test Approver','{approver}', NULL),
  ('kluang',   'aaaaaaaa-0000-4000-8000-000000000005', 'booking-test-kluang@example.invalid',   'Test Kluang',  '{hatchery}', 'Kluang');

CREATE FUNCTION pg_temp.uid(p_k text) RETURNS uuid
LANGUAGE sql AS $$ SELECT id FROM t_users WHERE k = p_k $$;

CREATE FUNCTION pg_temp.as_user(p_k text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
  v uuid := (SELECT id FROM t_users WHERE k = p_k);
BEGIN
  IF v IS NULL THEN
    RAISE EXCEPTION 'FAIL test setup: no user %', p_k;
  END IF;
  PERFORM set_config('request.jwt.claim.sub', v::text, true);
  PERFORM set_config('request.jwt.claims',
    json_build_object('sub', v, 'role', 'authenticated')::text, true);
END;
$$;

CREATE FUNCTION pg_temp.payload(p_delivery date, p_breed text DEFAULT 'ROSS',
                                p_cust text DEFAULT 'Customer') RETURNS jsonb
LANGUAGE sql AS $$
  SELECT jsonb_build_object(
    'farm_name', 'Test Farm A', 'farm_code', 'TST-001', 'location', 'Kluang, Johor',
    'cust_type', p_cust, 'region', 'Southern', 'contact', 'Mr Test',
    'phone', '012-3456789', 'email', 'farm@example.com', 'sales_rep', 'Test Sales 1',
    'po_ref', 'PO-1', 'delivery_date', p_delivery, 'slot', 'Morning (06:00–10:00)',
    'houses', '[{"name":"H1","birds":20000},{"name":"H2","birds":15000}]'::jsonb,
    'breed', p_breed, 'sex', 'No Sexing',
    'vaccines', jsonb_build_array('ND-IB'), 'note', 'phase 1 test');
$$;

-- First date on weekday p_dow (0 = Sunday) at least p_min days after today.
CREATE FUNCTION pg_temp.next_dow(p_dow int, p_min int) RETURNS date
LANGUAGE sql AS $$
  SELECT public.today_myt() + p_min
         + (p_dow - extract(dow FROM public.today_myt() + p_min)::int + 7) % 7
$$;

-- First delivery day at least p_min days after today.
CREATE FUNCTION pg_temp.dday(p_min int) RETURNS date
LANGUAGE sql AS $$
  SELECT min(d::date)
  FROM generate_series((public.today_myt() + p_min)::timestamp,
                       (public.today_myt() + p_min + 6)::timestamp, interval '1 day') AS d
  WHERE public.is_delivery_day(d::date)
$$;

CREATE TEMP TABLE t_ref (k text PRIMARY KEY, id text NOT NULL) ON COMMIT DROP;

CREATE FUNCTION pg_temp.ref(p_k text) RETURNS text
LANGUAGE sql AS $$ SELECT id FROM t_ref WHERE k = p_k $$;

CREATE FUNCTION pg_temp.bk(p_k text) RETURNS public.bookings
LANGUAGE sql AS $$ SELECT b.* FROM public.bookings b WHERE b.id = (SELECT id FROM t_ref WHERE k = p_k) $$;


-- ── test users (no claims set yet, so the profiles guard lets this through)

INSERT INTO auth.users (instance_id, id, aud, role, email,
                        raw_app_meta_data, raw_user_meta_data, created_at, updated_at)
SELECT '00000000-0000-0000-0000-000000000000', u.id, 'authenticated', 'authenticated', u.email,
       '{"provider":"email","providers":["email"]}'::jsonb,
       jsonb_build_object('name', u.name, 'full_name', u.name), now(), now()
FROM t_users u
ON CONFLICT (id) DO NOTHING;

INSERT INTO public.profiles (id, name, email, role, booking_roles, hatchery_name)
SELECT u.id, u.name, u.email, 'user', u.roles, u.hatchery
FROM t_users u
ON CONFLICT (id) DO UPDATE
SET name = excluded.name, email = excluded.email, role = excluded.role,
    booking_roles = excluded.booking_roles, hatchery_name = excluded.hatchery_name;

-- Staging may already hold forecasts on the dates used below; clear them so
-- the "first save" behaviour is what gets tested (rolled back at the end).
DELETE FROM public.forecasts
WHERE (hatchery_name, set_date) IN (
  ('Kluang', public.today_myt() + 20), ('Kluang', public.today_myt() + 3),
  ('Kluang', public.today_myt() + 22), ('Kluang', public.today_myt() + 24),
  ('Kota',   public.today_myt() + 20),
  ('Chengkau', public.today_myt() + 20));
DELETE FROM public.forecasts
WHERE set_date IN (SELECT pg_temp.next_dow(x, 50) - 21 FROM generate_series(0, 6) AS x)
   OR set_date = pg_temp.next_dow(0, 57) - 21
   OR set_date = pg_temp.next_dow(0, 64) - 21;


-- ── company week ──────────────────────────────────────────────────────────

SELECT pg_temp.ok(public.company_week_no('2026-12-06') = 50, 'week: Sun 2026-12-06 is week 50');
SELECT pg_temp.ok(public.company_week_no('2026-12-12') = 50, 'week: Sat 2026-12-12 is week 50');
SELECT pg_temp.ok(public.company_week_no('2026-11-15') = 47, 'week: Sun 2026-11-15 is week 47');
SELECT pg_temp.ok(public.company_week_no('2026-11-21') = 47, 'week: Sat 2026-11-21 is week 47');
SELECT pg_temp.ok(public.company_week_no('2026-11-14') = 46, 'week: Sat 2026-11-14 closes week 46');
SELECT pg_temp.ok(public.company_week_start('2026-12-09') = '2026-12-06', 'week: Wed 2026-12-09 starts on Sun 2026-12-06');
SELECT pg_temp.ok(public.company_week_no('2026-12-06') - public.company_week_no('2026-11-15') = 3,
                     'week: eggs set in week 47 hatch in week 50');


-- ── booking window, 2026-11-27 boundary ───────────────────────────────────

SELECT pg_temp.ok(public.booking_window('2026-11-27', '2026-10-30') = 'open',   'window: 28 days (2026-10-30) is open');
SELECT pg_temp.ok(public.booking_window('2026-11-27', '2026-10-31') = 'late',   'window: 27 days (2026-10-31) is late');
SELECT pg_temp.ok(public.booking_window('2026-11-27', '2026-11-04') = 'late',   'window: 23 days (2026-11-04) is late');
SELECT pg_temp.ok(public.booking_window('2026-11-27', '2026-11-05') = 'closed', 'window: 22 days (2026-11-05) is closed');
SELECT pg_temp.ok(public.booking_window('2026-11-27', '2026-11-27') = 'closed', 'window: delivery day itself is closed');
SELECT pg_temp.ok(public.booking_window('2026-11-27', '2026-11-28') = 'past',   'window: after delivery is past');
SELECT pg_temp.ok(public.booking_window(public.today_myt() + 28) = 'open',      'window: default ref is today_myt()');
SELECT pg_temp.ok(public.today_myt() = (now() AT TIME ZONE 'Asia/Kuala_Lumpur')::date, 'today_myt is the Malaysian date');


-- ── submit ────────────────────────────────────────────────────────────────

SELECT pg_temp.as_user('sales1');

DO $t$
DECLARE
  d    date := pg_temp.dday(40);
  v_id text;
  b    public.bookings;
BEGIN
  v_id := public.submit_booking(pg_temp.payload(d));
  INSERT INTO t_ref VALUES ('open', v_id);
  b := pg_temp.bk('open');

  PERFORM pg_temp.ok(v_id ~ ('^DOC-' || to_char(d, 'YYMMDD') || '-[A-Z0-9]{4}$'),
                        'submit open: reference is DOC-<delivery YYMMDD>-XXXX');
  PERFORM pg_temp.ok(b.status = 'pending',  'submit open: status pending');
  PERFORM pg_temp.ok(NOT b.is_late,         'submit open: not late');
  PERFORM pg_temp.ok(b.qty = 35000,         'submit open: qty is the sum of house birds');
  PERFORM pg_temp.ok(b.lead_at_booking = d - public.today_myt(), 'submit open: lead_at_booking is the days to delivery');
  PERFORM pg_temp.ok(b.created_by = pg_temp.uid('sales1'), 'submit open: created_by is the caller');
  PERFORM pg_temp.ok(b.flex_before = 1 AND b.flex_after = 2 AND b.tol_plus = 2 AND b.tol_minus = 2,
                        'submit open: omitted flex/tolerance take the table defaults');
  PERFORM pg_temp.ok((SELECT count(*) FROM public.booking_log WHERE booking_id = v_id) = 1,
                        'submit open: one log row');
END
$t$;

SELECT pg_temp.expect_error(
  format('SELECT public.submit_booking(%L::jsonb)', pg_temp.payload(pg_temp.dday(23))),
  '%enter a reason for this late booking%',
  'submit late without a reason is refused');

SELECT pg_temp.expect_error(
  format('SELECT public.submit_booking(%L::jsonb)',
         pg_temp.payload(pg_temp.dday(10)) || '{"late_reason":"urgent"}'),
  '%bookings close 23 days before delivery%',
  'submit inside 23 days is refused even with a reason');

SELECT pg_temp.expect_error(
  format('SELECT public.submit_booking(%L::jsonb)', pg_temp.payload(pg_temp.dday(40)) - 'phone'),
  'Phone is required%',
  'submit without phone is refused');

SELECT pg_temp.expect_error(
  format('SELECT public.submit_booking(%L::jsonb)',
         pg_temp.payload(pg_temp.dday(40)) || '{"vaccines":[]}'),
  'At least one hatchery vaccine is required%',
  'submit without vaccines is refused');

SELECT pg_temp.expect_error(
  format('SELECT public.submit_booking(%L::jsonb)',
         pg_temp.payload(pg_temp.dday(40)) || '{"deliveryDate":"2027-01-01"}'),
  'Unknown booking field(s): deliveryDate%',
  'submit with a misspelt field is refused');

SELECT pg_temp.expect_error(
  format('SELECT public.submit_booking(%L::jsonb)',
         pg_temp.payload(pg_temp.dday(40), 'ROSS', 'Contract farm') || '{"sex":"Sexing"}'),
  'Contract farm bookings are Prefer Sexing only%',
  'contract farm booking with Sexing is refused');

SELECT pg_temp.expect_error(
  format('SELECT public.submit_booking(%L::jsonb)',
         pg_temp.payload(pg_temp.dday(40)) || '{"sex":"Prefer Sexing"}'),
  'Prefer Sexing is for contract farms only: Customer bookings are Sexing or No Sexing%',
  'customer booking with Prefer Sexing is refused');

SELECT pg_temp.expect_error(
  format('SELECT public.submit_booking(%L::jsonb)',
         pg_temp.payload(pg_temp.dday(40)) || '{"sex":"Mixed (as hatched)"}'),
  'Sex is required (Sexing, No Sexing or Prefer Sexing)%',
  'a retired sex value is refused');

SELECT pg_temp.expect_error(
  format('SELECT public.submit_booking(%L::jsonb)', pg_temp.payload(pg_temp.next_dow(0, 40))),
  'No delivery on Sunday %: customers book on regular delivery days (Mon, Tue, Thu, Fri)%',
  'submit on a Sunday is refused, naming the delivery days');

SELECT pg_temp.expect_error(
  format('SELECT public.submit_booking(%L::jsonb)', pg_temp.payload(pg_temp.next_dow(6, 40))),
  'No delivery on Saturday %',
  'submit on a Saturday is refused');

SELECT pg_temp.expect_error(
  format('SELECT public.submit_booking(%L::jsonb)', pg_temp.payload(pg_temp.next_dow(3, 40))),
  'No delivery on Wednesday %',
  'submit on a Wednesday (a Kota-only day) is refused');

DO $t$
DECLARE
  v_id text := public.submit_booking(
    pg_temp.payload(pg_temp.dday(40), 'ROSS', 'Contract farm') || '{"sex":"Prefer Sexing"}');
BEGIN
  PERFORM pg_temp.ok((SELECT cust_type = 'Contract farm' AND sex = 'Prefer Sexing'
                      FROM public.bookings WHERE id = v_id),
                     'contract farm booking with Prefer Sexing is saved');
END
$t$;

DO $t$
DECLARE
  d    date := pg_temp.dday(23);
  v_id text;
  b    public.bookings;
BEGIN
  PERFORM pg_temp.ok(d - public.today_myt() BETWEEN 23 AND 27, 'test setup: dday(23) is inside the late window');
  v_id := public.submit_booking(pg_temp.payload(d) || '{"late_reason":"Farm moved its placement"}');
  INSERT INTO t_ref VALUES ('late', v_id);
  b := pg_temp.bk('late');
  PERFORM pg_temp.ok(b.status = 'pending', 'submit late: status pending');
  PERFORM pg_temp.ok(b.is_late,            'submit late: is_late');
  PERFORM pg_temp.ok(b.late_reason = 'Farm moved its placement', 'submit late: reason stored');
  PERFORM pg_temp.ok(b.lead_at_booking = d - public.today_myt(), 'submit late: lead_at_booking is the days to delivery');
END
$t$;

SELECT pg_temp.as_user('kluang');
SELECT pg_temp.expect_error(
  format('SELECT public.submit_booking(%L::jsonb)', pg_temp.payload(pg_temp.dday(40))),
  '%not allowed to create bookings%',
  'a hatchery-only user cannot create bookings');

SELECT pg_temp.as_user('planner');
SELECT pg_temp.expect_error(
  format('SELECT public.submit_booking(%L::jsonb)', pg_temp.payload(pg_temp.next_dow(0, 40))),
  'No delivery on Sunday %',
  'a planner cannot submit on a Sunday either');


-- ── standard approval, allocation split, open edit ────────────────────────

SELECT pg_temp.as_user('planner');

SELECT pg_temp.expect_error(
  format('SELECT public.decide_booking(%L, true, NULL, %L::jsonb)', pg_temp.ref('open'),
         '[{"hatchery":"Kluang","qty":20000},{"hatchery":"Kota","qty":5000}]'),
  'Allocated 25000 chicks but the booking is for 35000%',
  'allocation that does not sum to qty is refused');

SELECT pg_temp.ok((pg_temp.bk('open')).status = 'pending', 'refused allocation leaves the booking pending');

SELECT public.decide_booking(pg_temp.ref('open'), true, 'ok',
  '[{"hatchery":"Kluang","qty":30000},{"hatchery":"Kota","qty":5000}]'::jsonb);

DO $t$
BEGIN
  PERFORM pg_temp.ok((pg_temp.bk('open')).status = 'approved', 'planner approves a standard booking');
  PERFORM pg_temp.ok((pg_temp.bk('open')).approved_by = pg_temp.uid('planner'), 'approved_by is the planner');
  PERFORM pg_temp.ok(
    (SELECT jsonb_object_agg(hatchery_name, qty) FROM public.booking_allocations
     WHERE booking_id = pg_temp.ref('open')) = '{"Kluang":30000,"Kota":5000}'::jsonb,
    'split allocation stored as two rows');
END
$t$;

SELECT pg_temp.as_user('sales2');
SELECT pg_temp.expect_error(
  format('SELECT public.edit_booking(%L, %L::jsonb, NULL)', pg_temp.ref('open'), '{"slot":"Night (after 20:00)"}'),
  'You can only change bookings you created%',
  'sales cannot edit another rep''s booking');
SELECT pg_temp.expect_error(
  format('SELECT public.cancel_booking(%L, %L)', pg_temp.ref('open'), 'not mine'),
  'You can only change bookings you created%',
  'sales cannot cancel another rep''s booking');

SELECT pg_temp.as_user('sales1');

SELECT pg_temp.expect_error(
  format('SELECT public.edit_booking(%L, %L::jsonb, NULL)', pg_temp.ref('open'), '{"slot":"Morning (06:00–10:00)"}'),
  'No changes%',
  'an edit that changes nothing is refused');

DO $t$
DECLARE
  n_log bigint := (SELECT count(*) FROM public.booking_log WHERE booking_id = pg_temp.ref('open'));
  b     public.bookings;
BEGIN
  PERFORM public.edit_booking(pg_temp.ref('open'),
    '{"slot":"Night (after 20:00)","houses":[{"name":"H1","birds":30000}]}'::jsonb, NULL);
  b := pg_temp.bk('open');
  PERFORM pg_temp.ok(b.status = 'pending',            'edit open: approved booking goes back to pending');
  PERFORM pg_temp.ok(b.slot = 'Night (after 20:00)',  'edit open: slot applied');
  PERFORM pg_temp.ok(b.qty = 30000,                   'edit open: qty recomputed from houses');
  PERFORM pg_temp.ok(b.change_request IS NULL,        'edit open: no change request');
  PERFORM pg_temp.ok(
    (SELECT count(*) FROM public.booking_log WHERE booking_id = pg_temp.ref('open')) = n_log + 2,
    'edit open: change logged, plus the cleared allocation');
  PERFORM pg_temp.ok(EXISTS (
    SELECT 1 FROM public.booking_log WHERE booking_id = pg_temp.ref('open')
      AND text = 'Changed Time, Houses, Quantity → awaiting re-confirmation'),
    'edit open: log names the changed fields');
  PERFORM pg_temp.ok(NOT EXISTS (
    SELECT 1 FROM public.booking_allocations WHERE booking_id = pg_temp.ref('open')),
    'edit open: qty change clears the allocation');
END
$t$;

SELECT pg_temp.expect_error(
  format('SELECT public.edit_booking(%L, %L::jsonb, NULL)', pg_temp.ref('open'),
         jsonb_build_object('delivery_date', pg_temp.next_dow(6, 40))),
  'No delivery on Saturday %',
  'an edit moving a booking to a Saturday is refused');


-- ── moving an open booking into the late window ───────────────────────────

DO $t$
DECLARE
  v_id text;
  b    public.bookings;
BEGIN
  v_id := public.submit_booking(pg_temp.payload(pg_temp.dday(35)));
  INSERT INTO t_ref VALUES ('move', v_id);
  PERFORM public.edit_booking(v_id,
    jsonb_build_object('delivery_date', pg_temp.dday(23)), 'Farm asked for earlier chicks');
  b := pg_temp.bk('move');
  PERFORM pg_temp.ok(b.status = 'change_pending', 'edit to a late date: change_pending');
  PERFORM pg_temp.ok((b.change_request ->> 'lead')::int = pg_temp.dday(23) - public.today_myt(),
                     'edit to a late date: effective lead is the smaller (the new date''s)');
  PERFORM pg_temp.ok(b.delivery_date = pg_temp.dday(35), 'edit to a late date: date not applied yet');
END
$t$;

SELECT pg_temp.expect_error(
  format('SELECT public.edit_booking(%L, %L::jsonb, %L)', pg_temp.ref('open'),
         jsonb_build_object('delivery_date', pg_temp.dday(15)), 'too late'),
  '%changes close 23 days before delivery%',
  'edit to a closed date is refused');


-- ── late booking: planner vs approver ─────────────────────────────────────

SELECT pg_temp.as_user('planner');
SELECT pg_temp.expect_error(
  format('SELECT public.decide_booking(%L, true, NULL)', pg_temp.ref('late')),
  'Late bookings and late change requests need an authorised approver%',
  'planner cannot approve a late booking');
SELECT pg_temp.ok((pg_temp.bk('late')).status = 'pending', 'late booking still pending after planner attempt');

SELECT pg_temp.as_user('approver');
SELECT public.decide_booking(pg_temp.ref('late'), true, NULL,
  '[{"hatchery":"Kluang","qty":20000},{"hatchery":"Chengkau","qty":15000}]'::jsonb);
SELECT pg_temp.ok((pg_temp.bk('late')).status = 'approved', 'approver approves a late booking');


-- ── late change request, rejected: booking untouched ──────────────────────

CREATE TEMP TABLE t_snap ON COMMIT DROP AS
SELECT to_jsonb(b) AS row_json,
       (SELECT jsonb_object_agg(hatchery_name, qty) FROM public.booking_allocations
        WHERE booking_id = b.id) AS alloc_json
FROM public.bookings b WHERE b.id = pg_temp.ref('late');

SELECT pg_temp.as_user('sales1');

SELECT pg_temp.expect_error(
  format('SELECT public.edit_booking(%L, %L::jsonb, NULL)', pg_temp.ref('late'), '{"slot":"Afternoon (14:00–18:00)"}'),
  '%enter a reason for the change request%',
  'late edit without a reason is refused');

DO $t$
DECLARE
  b public.bookings;
BEGIN
  PERFORM public.edit_booking(pg_temp.ref('late'),
    '{"slot":"Afternoon (14:00–18:00)","tol_plus":5}'::jsonb, 'Truck not available in the morning');
  b := pg_temp.bk('late');
  PERFORM pg_temp.ok(b.status = 'change_pending',                    'edit late: change_pending');
  PERFORM pg_temp.ok(b.change_request ->> 'type' = 'edit',           'edit late: request type edit');
  PERFORM pg_temp.ok(b.change_request ->> 'prev_status' = 'approved', 'edit late: prev_status kept');
  PERFORM pg_temp.ok(b.change_request -> 'fields' = '["slot","tol_plus"]'::jsonb, 'edit late: changed fields recorded');
  PERFORM pg_temp.ok(b.change_request -> 'data' ->> 'slot' = 'Afternoon (14:00–18:00)', 'edit late: requested value parked');
  PERFORM pg_temp.ok(b.change_request ->> 'reason' = 'Truck not available in the morning', 'edit late: reason stored');
  PERFORM pg_temp.ok(b.slot = 'Morning (06:00–10:00)' AND b.tol_plus = 2, 'edit late: real columns not touched yet');
END
$t$;

SELECT pg_temp.as_user('planner');
SELECT pg_temp.expect_error(
  format('SELECT public.decide_booking(%L, false, %L)', pg_temp.ref('late'), 'no'),
  'Late bookings and late change requests need an authorised approver%',
  'planner cannot decide a late change request');

SELECT pg_temp.as_user('approver');
SELECT pg_temp.expect_error(
  format('SELECT public.decide_booking(%L, false, NULL)', pg_temp.ref('late')),
  'Enter the rejection reason in the note%',
  'reject without a note is refused');

SELECT public.decide_booking(pg_temp.ref('late'), false, 'Morning slot is fixed');

DO $t$
DECLARE
  now_row   jsonb := (SELECT to_jsonb(b) FROM public.bookings b WHERE b.id = pg_temp.ref('late'));
  was_row   jsonb := (SELECT row_json FROM t_snap);
  k         text;
BEGIN
  FOR k IN SELECT jsonb_object_keys(was_row) LOOP
    PERFORM pg_temp.ok(now_row -> k IS NOT DISTINCT FROM was_row -> k,
                          format('reject late change: column %s unchanged', k));
  END LOOP;
  PERFORM pg_temp.ok(now_row = was_row, 'reject late change: whole row identical to before the request');
  PERFORM pg_temp.ok(
    (SELECT jsonb_object_agg(hatchery_name, qty) FROM public.booking_allocations
     WHERE booking_id = pg_temp.ref('late')) = (SELECT alloc_json FROM t_snap),
    'reject late change: allocation unchanged');
  PERFORM pg_temp.ok(EXISTS (
    SELECT 1 FROM public.booking_log WHERE booking_id = pg_temp.ref('late')
      AND text = 'Rejected change · Morning slot is fixed (original booking kept)'),
    'reject late change: logged');
END
$t$;


-- ── late change request, approved: values applied ─────────────────────────

SELECT pg_temp.as_user('sales1');
SELECT public.edit_booking(pg_temp.ref('late'),
  '{"houses":[{"name":"H1","birds":20000},{"name":"H2","birds":10000}]}'::jsonb, 'House 2 not ready');

SELECT pg_temp.as_user('approver');
SELECT public.decide_booking(pg_temp.ref('late'), true, NULL);

DO $t$
DECLARE
  b public.bookings := pg_temp.bk('late');
BEGIN
  PERFORM pg_temp.ok(b.status = 'approved',     'approve late change: approved');
  PERFORM pg_temp.ok(b.qty = 30000,             'approve late change: new quantity applied');
  PERFORM pg_temp.ok(b.change_request IS NULL,  'approve late change: request cleared');
  PERFORM pg_temp.ok(NOT EXISTS (
    SELECT 1 FROM public.booking_allocations WHERE booking_id = b.id),
    'approve late change: allocation that no longer sums to qty is cleared');
END
$t$;


-- ── cancellations ─────────────────────────────────────────────────────────

SELECT pg_temp.as_user('sales1');

DO $t$
DECLARE
  v_id text;
BEGIN
  v_id := public.submit_booking(pg_temp.payload(pg_temp.dday(45)));
  INSERT INTO t_ref VALUES ('cancel_open', v_id);
END
$t$;

SELECT pg_temp.expect_error(
  format('SELECT public.cancel_booking(%L, NULL)', pg_temp.ref('cancel_open')),
  'Enter a reason for the cancellation%',
  'cancel without a reason is refused');

SELECT public.cancel_booking(pg_temp.ref('cancel_open'), 'Farm closed for cleaning');
SELECT pg_temp.ok((pg_temp.bk('cancel_open')).status = 'cancelled', 'cancel open: cancelled immediately');
SELECT pg_temp.ok((pg_temp.bk('cancel_open')).change_request IS NULL, 'cancel open: no change request');

SELECT pg_temp.expect_error(
  format('SELECT public.edit_booking(%L, %L::jsonb, NULL)', pg_temp.ref('cancel_open'), '{"slot":"Night (after 20:00)"}'),
  'Booking % is cancelled and cannot be changed%',
  'a cancelled booking cannot be edited');

SELECT public.cancel_booking(pg_temp.ref('late'), 'Customer cancelled the flock');
DO $t$
DECLARE
  b public.bookings := pg_temp.bk('late');
BEGIN
  PERFORM pg_temp.ok(b.status = 'change_pending',                     'cancel late: change_pending');
  PERFORM pg_temp.ok(b.change_request ->> 'type' = 'cancel',          'cancel late: request type cancel');
  PERFORM pg_temp.ok(b.change_request ->> 'prev_status' = 'approved', 'cancel late: prev_status kept');
END
$t$;

SELECT pg_temp.as_user('approver');
SELECT public.decide_booking(pg_temp.ref('late'), true, 'Agreed');
SELECT pg_temp.ok((pg_temp.bk('late')).status = 'cancelled', 'approve late cancellation: cancelled');

-- The date move parked earlier is rejected: back to pending, date unchanged.
SELECT public.decide_booking(pg_temp.ref('move'), false, 'No capacity on that date');
SELECT pg_temp.ok((pg_temp.bk('move')).status = 'pending', 'reject date move: back to pending');
SELECT pg_temp.ok((pg_temp.bk('move')).delivery_date = pg_temp.dday(35), 'reject date move: original date kept');


-- ── booked quantity view ──────────────────────────────────────────────────

SELECT pg_temp.as_user('sales1');

DO $t$
DECLARE
  d       date := pg_temp.dday(50);
  before_unalloc integer;
  before_kluang  integer;
  v_id    text;
BEGIN
  SELECT coalesce(sum(qty), 0) INTO before_unalloc FROM public.v_booked_daily
  WHERE delivery_date = d AND hatchery_name IS NULL AND breed = 'INDIAN' AND cust_type = 'Own farm';
  SELECT coalesce(sum(qty), 0) INTO before_kluang FROM public.v_booked_daily
  WHERE delivery_date = d AND hatchery_name = 'Kluang' AND breed = 'INDIAN' AND cust_type = 'Own farm';

  v_id := public.submit_booking(pg_temp.payload(d, 'INDIAN', 'Own farm'));
  PERFORM pg_temp.ok(
    (SELECT coalesce(sum(qty), 0) FROM public.v_booked_daily
     WHERE delivery_date = d AND hatchery_name IS NULL AND breed = 'INDIAN' AND cust_type = 'Own farm')
    = before_unalloc + 35000,
    'v_booked_daily: pending unallocated booking counted with no hatchery');

  PERFORM pg_temp.as_user('planner');
  PERFORM public.decide_booking(v_id, true, NULL,
    '[{"hatchery":"Kluang","qty":20000},{"hatchery":"Chengkau","qty":15000}]'::jsonb);
  PERFORM pg_temp.ok(
    (SELECT coalesce(sum(qty), 0) FROM public.v_booked_daily
     WHERE delivery_date = d AND hatchery_name = 'Kluang' AND breed = 'INDIAN' AND cust_type = 'Own farm')
    = before_kluang + 20000,
    'v_booked_daily: allocated part counted under its hatchery');
  PERFORM pg_temp.ok(
    (SELECT coalesce(sum(qty), 0) FROM public.v_booked_daily
     WHERE delivery_date = d AND hatchery_name IS NULL AND breed = 'INDIAN' AND cust_type = 'Own farm')
    = before_unalloc,
    'v_booked_daily: allocated booking no longer counted as unallocated');
END
$t$;


-- ── forecasts ─────────────────────────────────────────────────────────────

SELECT pg_temp.as_user('kluang');

SELECT pg_temp.expect_error(
  format('SELECT public.upsert_forecast(%L, %L::date, false, %L::jsonb, NULL, %L)',
         'Chengkau', public.today_myt() + 20, '[{"breed":"ROSS","eggs_set":10000,"hatch_pct":85}]', 'Test Kluang'),
  'You can only enter forecasts for your own hatchery%',
  'hatchery user cannot enter another hatchery''s forecast');

DO $t$
DECLARE
  v_id bigint;
  f    public.forecasts;
BEGIN
  v_id := public.upsert_forecast('Kluang', public.today_myt() + 20, false,
            '[{"breed":"ROSS","eggs_set":10000,"hatch_pct":85}]'::jsonb, NULL, 'Test Kluang');
  SELECT * INTO f FROM public.forecasts WHERE id = v_id;
  PERFORM pg_temp.ok(f.hatchery_name = 'Kluang' AND f.entered_by = pg_temp.uid('kluang'),
                        'forecast own hatchery: saved');
  PERFORM pg_temp.ok(NOT f.late_entry, 'forecast 20 days ahead: not a late entry');
  PERFORM pg_temp.ok(
    (SELECT broiler = 8500 AND ps = 0 AND lead = 20 AND NOT no_set
     FROM public.forecast_revisions WHERE forecast_id = v_id),
    'forecast first save: one revision, 10000 × 85% = 8500 broiler');

  PERFORM public.upsert_forecast('Kluang', public.today_myt() + 20, false,
            '[{"breed":"ROSS","eggs_set":12000,"hatch_pct":85}]'::jsonb, 'revised', 'Test Kluang');
  PERFORM pg_temp.ok(
    (SELECT count(*) FROM public.forecast_revisions WHERE forecast_id = v_id) = 2,
    'forecast second save: revision appended');
  PERFORM pg_temp.ok(
    (SELECT broiler FROM public.forecast_revisions WHERE forecast_id = v_id
     ORDER BY id DESC LIMIT 1) = 10200,
    'forecast second save: latest revision has 10200 broiler');
  PERFORM pg_temp.ok(
    (SELECT count(*) FROM public.forecast_lines WHERE forecast_id = v_id AND eggs_set = 12000) = 1
    AND (SELECT count(*) FROM public.forecast_lines WHERE forecast_id = v_id) = 1,
    'forecast second save: lines replaced, not added');

  v_id := public.upsert_forecast('Kluang', public.today_myt() + 3, false,
            '[{"breed":"COBB","eggs_set":5000,"hatch_pct":80}]'::jsonb, NULL, 'Test Kluang');
  PERFORM pg_temp.ok((SELECT late_entry FROM public.forecasts WHERE id = v_id),
                        'forecast first saved 3 days before set date: late_entry');

  v_id := public.upsert_forecast('Kluang', public.today_myt() + 22, true, '[]'::jsonb, NULL, 'Test Kluang');
  PERFORM pg_temp.ok((SELECT no_set FROM public.forecasts WHERE id = v_id), 'forecast no egg setting saved');
END
$t$;

SELECT pg_temp.expect_error(
  format('SELECT public.upsert_forecast(%L, %L::date, false, %L::jsonb, NULL, %L)',
         'Kluang', public.today_myt() + 20, '[{"breed":"ROSS","eggs_set":1000,"hatch_pct":85,"byproduct_pct":10}]', 'Test Kluang'),
  'Unknown forecast line field(s): byproduct_pct%',
  'by-product % is no longer a forecast field');

SELECT pg_temp.expect_error(
  format('SELECT public.upsert_forecast(%L, %L::date, false, %L::jsonb, NULL, %L)',
         'Kluang', public.today_myt() + 20, '[{"breed":"ROSS","chicks":8000}]', 'Test Kluang'),
  'Expected chicks applies only to the GP hatchery: Kluang enters eggs set and hatch %%',
  'a broiler hatchery line with chicks is refused');

DO $t$
DECLARE
  v_id bigint;
BEGIN
  v_id := public.upsert_forecast('Kluang', public.today_myt() + 24, false,
            '[{"breed":"ROSS","eggs_set":10000,"hatch_pct":85,"egg_age":"Week 30–32"},
              {"breed":"ROSS","eggs_set":2000,"hatch_pct":80,"egg_age":"  "},
              {"breed":"COBB","eggs_set":1000,"hatch_pct":90}]'::jsonb, NULL, 'Test Kluang');
  PERFORM pg_temp.ok((SELECT count(*) FROM public.forecast_lines WHERE forecast_id = v_id AND breed = 'ROSS') = 2,
                     'same breed twice on one date: both lines kept');
  PERFORM pg_temp.ok(
    (SELECT array_agg(egg_age ORDER BY id) FROM public.forecast_lines WHERE forecast_id = v_id)
    IS NOT DISTINCT FROM ARRAY['Week 30–32', NULL, NULL]::text[],
    'egg_age stored as entered, blank stored as NULL, lines kept in entry order');
  PERFORM pg_temp.ok(
    (SELECT broiler_chicks = 11000 AND ps_chicks = 0 AND broiler_by_breed = '{"ROSS":10100,"COBB":900}'::jsonb
     FROM public.v_forecast_daily WHERE hatchery_name = 'Kluang' AND set_date = public.today_myt() + 24),
    'v_forecast_daily: 10000 × 85% + 2000 × 80% = 10100 ROSS summed, plus 900 COBB');
  PERFORM pg_temp.ok(
    (SELECT broiler = 11000 AND ps = 0 FROM public.forecast_revisions WHERE forecast_id = v_id),
    'revision: duplicate breed lines summed to 11000 broiler');
END
$t$;

SELECT pg_temp.as_user('sales1');
SELECT pg_temp.expect_error(
  format('SELECT public.upsert_forecast(%L, %L::date, false, %L::jsonb, NULL, %L)',
         'Kluang', public.today_myt() + 20, '[{"breed":"ROSS","eggs_set":1000,"hatch_pct":85}]', 'Test Sales 1'),
  'You can only enter forecasts for your own hatchery%',
  'sales cannot enter forecasts');

SELECT pg_temp.as_user('planner');

SELECT pg_temp.expect_error(
  format('SELECT public.upsert_forecast(%L, %L::date, false, %L::jsonb, NULL, %L)',
         'Kota', public.today_myt() + 20, '[{"breed":"COBB","eggs_set":1000,"hatch_pct":80}]', 'Test Planner'),
  'Kota is a GP hatchery: enter expected chicks only, not eggs set or hatch %%',
  'a GP line with eggs set and hatch % is refused');

SELECT pg_temp.expect_error(
  format('SELECT public.upsert_forecast(%L, %L::date, false, %L::jsonb, NULL, %L)',
         'Kota', public.today_myt() + 20, '[{"breed":"COBB","chicks":3000,"hatch_pct":80}]', 'Test Planner'),
  'Kota is a GP hatchery: enter expected chicks only, not eggs set or hatch %%',
  'a GP line with chicks plus hatch % is refused');

SELECT public.upsert_forecast('Kota', public.today_myt() + 20, false,
  '[{"breed":"COBB","chicks":3000,"egg_age":"3–7 days"}]'::jsonb, NULL, 'Test Planner');

DO $t$
DECLARE
  v public.v_forecast_daily;
BEGIN
  SELECT * INTO v FROM public.v_forecast_daily
  WHERE hatchery_name = 'Kota' AND set_date = public.today_myt() + 20;
  PERFORM pg_temp.ok(v.broiler_chicks = 3000 AND v.ps_chicks = 0,
                        'Kota: expected chicks are the broiler supply, PS 0');
  PERFORM pg_temp.ok(v.broiler_by_breed = '{"COBB":3000}'::jsonb, 'Kota: broiler by breed is the typed quantity');
  PERFORM pg_temp.ok(v.hatch_date = public.today_myt() + 41, 'hatch date = set date + 21');
  PERFORM pg_temp.ok(
    (SELECT fl.chicks = 3000 AND fl.eggs_set IS NULL AND fl.hatch_pct IS NULL AND fl.egg_age = '3–7 days'
     FROM public.forecast_lines fl JOIN public.forecasts f ON f.id = fl.forecast_id
     WHERE f.hatchery_name = 'Kota' AND f.set_date = public.today_myt() + 20),
    'Kota line stores chicks and egg_age only');
  PERFORM pg_temp.ok(
    (SELECT broiler = 3000 AND ps = 0 FROM public.forecast_revisions r
     JOIN public.forecasts f ON f.id = r.forecast_id
     WHERE f.hatchery_name = 'Kota' AND f.set_date = public.today_myt() + 20),
    'Kota revision: broiler 3000, ps 0');
END
$t$;


-- ── supply ────────────────────────────────────────────────────────────────

DO $t$
DECLARE
  d date := public.today_myt() + 41;
BEGIN
  PERFORM pg_temp.ok(
    (SELECT supply = 10200 AND source = 'forecast' FROM public.supply_daily(d, d) WHERE hatchery_name = 'Kluang'),
    'supply: Kluang uses its forecast for set date D − 21');
  PERFORM pg_temp.ok(
    (SELECT supply = 3000 AND source = 'forecast' FROM public.supply_daily(d, d) WHERE hatchery_name = 'Kota'),
    'supply: Kota counts its expected by-product chicks');
  PERFORM pg_temp.ok(
    (SELECT s.supply = coalesce(hs.nominal, 0)
            AND s.source = CASE WHEN hs.hatchery_name IS NULL THEN 'closed' ELSE 'nominal' END
     FROM public.supply_daily(d, d) s
     LEFT JOIN public.hatchery_schedule hs
            ON hs.hatchery_name = s.hatchery_name AND hs.dow = extract(dow FROM d)::int
     WHERE s.hatchery_name = 'Chengkau'),
    'supply: hatchery without a forecast falls back to its schedule for that weekday');
  PERFORM pg_temp.ok(
    (SELECT supply = 0 AND source = 'forecast' AND no_set
     FROM public.supply_daily(d + 2, d + 2) WHERE hatchery_name = 'Kluang'),
    'supply: "no egg setting" is a forecast of 0, not nominal');
  PERFORM pg_temp.ok(
    (SELECT count(*) FROM public.supply_daily(d, d + 6)) = 7 * (SELECT count(*) FROM public.hatcheries WHERE active),
    'supply: one row per day per active hatchery');
END
$t$;


-- ── production schedule ───────────────────────────────────────────────────

SELECT pg_temp.ok((SELECT count(*) FROM public.hatchery_schedule) = 22,
                  'schedule seed: 4 hatcheries × 4 days + Kota × 6 days = 22 rows');
SELECT pg_temp.ok(NOT EXISTS (SELECT 1 FROM public.hatchery_schedule WHERE dow = 0),
                  'schedule seed: no hatchery produces on Sunday');
SELECT pg_temp.ok(
  (SELECT bool_and(d.days = '{1,2,4,5}'::smallint[])
   FROM (SELECT array_agg(dow ORDER BY dow) AS days FROM public.hatchery_schedule
         WHERE hatchery_name <> 'Kota' GROUP BY hatchery_name) d),
  'schedule seed: the broiler hatcheries produce Mon, Tue, Thu, Fri only');
SELECT pg_temp.ok(
  (SELECT array_agg(dow ORDER BY dow) = '{1,2,3,4,5,6}'::smallint[] AND bool_and(nominal IS NULL)
   FROM public.hatchery_schedule WHERE hatchery_name = 'Kota'),
  'schedule seed: Kota produces Mon–Sat with no standard figure');

DO $t$
DECLARE
  mon date := pg_temp.next_dow(1, 50);
  tue date := pg_temp.next_dow(2, 50);
  wed date := pg_temp.next_dow(3, 50);
  sat date := pg_temp.next_dow(6, 50);
  sun date := pg_temp.next_dow(0, 50);
BEGIN
  PERFORM pg_temp.ok(
    (SELECT supply = 48000 AND source = 'nominal' FROM public.supply_daily(mon, mon) WHERE hatchery_name = 'Kluang'),
    'schedule: Kluang on a Monday is 48,000 standard');
  PERFORM pg_temp.ok(
    (SELECT supply = 96000 AND source = 'nominal' FROM public.supply_daily(tue, tue) WHERE hatchery_name = 'Kluang'),
    'schedule: Kluang on a Tuesday is 96,000 standard');
  PERFORM pg_temp.ok(
    (SELECT supply = 0 AND source = 'closed' FROM public.supply_daily(wed, wed) WHERE hatchery_name = 'Chengkau'),
    'schedule: Chengkau on a Wednesday is 0 closed');
  PERFORM pg_temp.ok(
    (SELECT count(*) = (SELECT count(*) FROM public.hatcheries WHERE active)
            AND bool_and(supply = 0 AND source = 'closed')
     FROM public.supply_daily(sun, sun)),
    'schedule: every hatchery is closed on a Sunday');
  PERFORM pg_temp.ok(
    (SELECT supply = 0 AND source = 'nominal' FROM public.supply_daily(sat, sat) WHERE hatchery_name = 'Kota'),
    'schedule: Kota on a Saturday is 0 nominal (forecast only, not entered)');
  PERFORM pg_temp.ok(
    (SELECT count(*) = 7 AND bool_and(n = (SELECT count(*) FROM public.hatcheries WHERE active))
     FROM (SELECT delivery_date, count(*) AS n FROM public.supply_daily(sun, sun + 6) GROUP BY delivery_date) x),
    'schedule: closed days still return one row per active hatchery');
END
$t$;


-- ── delivery days and production days ─────────────────────────────────────

DO $t$
BEGIN
  PERFORM pg_temp.ok(public.is_delivery_day(pg_temp.next_dow(1, 50)),     'delivery day: Monday');
  PERFORM pg_temp.ok(public.is_delivery_day(pg_temp.next_dow(2, 50)),     'delivery day: Tuesday');
  PERFORM pg_temp.ok(public.is_delivery_day(pg_temp.next_dow(4, 50)),     'delivery day: Thursday');
  PERFORM pg_temp.ok(public.is_delivery_day(pg_temp.next_dow(5, 50)),     'delivery day: Friday');
  PERFORM pg_temp.ok(NOT public.is_delivery_day(pg_temp.next_dow(3, 50)), 'not a delivery day: Wednesday (Kota only)');
  PERFORM pg_temp.ok(NOT public.is_delivery_day(pg_temp.next_dow(6, 50)), 'not a delivery day: Saturday (Kota only)');
  PERFORM pg_temp.ok(NOT public.is_delivery_day(pg_temp.next_dow(0, 50)), 'not a delivery day: Sunday');
  PERFORM pg_temp.ok(public.has_production(pg_temp.next_dow(1, 50)),      'production: every delivery day');
  PERFORM pg_temp.ok(NOT public.has_production(pg_temp.next_dow(3, 50)),  'production: none on a Wednesday without a forecast');
END
$t$;

SELECT pg_temp.as_user('planner');

DO $t$
DECLARE
  sun date := pg_temp.next_dow(0, 57);
BEGIN
  PERFORM public.upsert_forecast('Kluang', sun - 21, false,
            '[{"breed":"ROSS","eggs_set":10000,"hatch_pct":80}]'::jsonb, NULL, 'Test Planner');
  PERFORM pg_temp.ok(
    (SELECT supply = 8000 AND source = 'forecast' FROM public.supply_daily(sun, sun) WHERE hatchery_name = 'Kluang'),
    'schedule: a forecast on a non-production weekday still counts (8,000 forecast)');
  PERFORM pg_temp.ok(
    (SELECT supply = 0 AND source = 'closed' FROM public.supply_daily(sun, sun) WHERE hatchery_name = 'Chengkau'),
    'schedule: hatcheries without that forecast stay closed');
  PERFORM pg_temp.ok(public.has_production(sun) AND NOT public.is_delivery_day(sun),
    'production: a forecast with chicks makes a Sunday a production day, not a delivery day');
END
$t$;


-- ── allocating a confirmed booking ────────────────────────────────────────

SELECT pg_temp.as_user('sales1');

DO $t$
BEGIN
  INSERT INTO t_ref VALUES ('alloc', public.submit_booking(pg_temp.payload(pg_temp.dday(42))));
END
$t$;

SELECT pg_temp.as_user('planner');
SELECT public.decide_booking(pg_temp.ref('alloc'), true, NULL);
SELECT pg_temp.ok((pg_temp.bk('alloc')).status = 'approved'
                  AND NOT EXISTS (SELECT 1 FROM public.booking_allocations WHERE booking_id = pg_temp.ref('alloc')),
                  'allocate setup: booking approved without an allocation');

SELECT pg_temp.as_user('sales1');
SELECT pg_temp.expect_error(
  format('SELECT public.allocate_booking(%L, %L::jsonb)', pg_temp.ref('alloc'), '[{"hatchery":"Kluang","qty":35000}]'),
  'Only Planning can allocate bookings%',
  'sales cannot allocate a booking');

SELECT pg_temp.as_user('planner');

SELECT pg_temp.expect_error(
  format('SELECT public.allocate_booking(%L, NULL)', pg_temp.ref('alloc')),
  'Enter an allocation%',
  'allocate with NULL is refused');

SELECT pg_temp.expect_error(
  format('SELECT public.allocate_booking(%L, %L::jsonb)', pg_temp.ref('alloc'), '[{"hatchery":"Kluang","qty":30000}]'),
  'Allocated 30000 chicks but the booking is for 35000%',
  'allocate that does not sum to qty is refused');

SELECT pg_temp.expect_error(
  format('SELECT public.allocate_booking(%L, %L::jsonb)', pg_temp.ref('move'), '[{"hatchery":"Kluang","qty":35000}]'),
  'Only confirmed bookings can be allocated here; pending ones are allocated when approved%',
  'allocate a pending booking is refused');

DO $t$
DECLARE
  before public.bookings := pg_temp.bk('alloc');
  n_log  bigint := (SELECT count(*) FROM public.booking_log WHERE booking_id = pg_temp.ref('alloc'));
BEGIN
  PERFORM public.allocate_booking(pg_temp.ref('alloc'),
    '[{"hatchery":"Kluang","qty":30000},{"hatchery":"Chengkau","qty":5000}]'::jsonb);
  PERFORM pg_temp.ok(
    (SELECT jsonb_object_agg(hatchery_name, qty) FROM public.booking_allocations
     WHERE booking_id = pg_temp.ref('alloc')) = '{"Kluang":30000,"Chengkau":5000}'::jsonb,
    'allocate: split stored as two rows');
  PERFORM pg_temp.ok(to_jsonb(pg_temp.bk('alloc')) = to_jsonb(before),
    'allocate: booking row untouched, still approved');
  PERFORM pg_temp.ok(
    (SELECT count(*) FROM public.booking_log WHERE booking_id = pg_temp.ref('alloc')) = n_log + 1,
    'allocate: one log row');
  PERFORM pg_temp.ok(EXISTS (
    SELECT 1 FROM public.booking_log WHERE booking_id = pg_temp.ref('alloc')
      AND text = 'Allocated to Kluang 30,000 + Chengkau 5,000' AND actor = pg_temp.uid('planner')),
    'allocate: log names the split and the planner');
END
$t$;

-- has_planning_role() is planner OR approver, so an approver-only user may allocate.
SELECT pg_temp.as_user('approver');
SELECT public.allocate_booking(pg_temp.ref('alloc'), '[{"hatchery":"Kota","qty":35000}]'::jsonb);
SELECT pg_temp.ok(
  (SELECT jsonb_object_agg(hatchery_name, qty) FROM public.booking_allocations
   WHERE booking_id = pg_temp.ref('alloc')) = '{"Kota":35000}'::jsonb,
  'approver re-allocates: rows replaced');
SELECT pg_temp.ok(EXISTS (
  SELECT 1 FROM public.booking_log WHERE booking_id = pg_temp.ref('alloc')
    AND text = 'Allocated to Kota 35,000' AND actor = pg_temp.uid('approver')),
  'approver re-allocates: logged');

SELECT public.allocate_booking(pg_temp.ref('alloc'), '[]'::jsonb);
SELECT pg_temp.ok(NOT EXISTS (SELECT 1 FROM public.booking_allocations WHERE booking_id = pg_temp.ref('alloc')),
                  'allocate []: allocation cleared');
SELECT pg_temp.ok(EXISTS (SELECT 1 FROM public.booking_log WHERE booking_id = pg_temp.ref('alloc')
                            AND text = 'Allocation cleared'),
                  'allocate []: logged as Allocation cleared');
SELECT pg_temp.ok((pg_temp.bk('alloc')).status = 'approved', 'allocate []: still approved');

-- No RPC can move a booking into the past, so the date is set directly (as postgres).
UPDATE public.bookings SET delivery_date = public.today_myt() - 1 WHERE id = pg_temp.ref('alloc');
SELECT pg_temp.expect_error(
  format('SELECT public.allocate_booking(%L, %L::jsonb)', pg_temp.ref('alloc'), '[{"hatchery":"Kota","qty":35000}]'),
  'This booking has already been delivered%',
  'allocate a delivered booking is refused');


-- ── Planning moves a booking to another day ───────────────────────────────

SELECT pg_temp.as_user('sales1');

DO $t$
BEGIN
  INSERT INTO t_ref VALUES ('resched', public.submit_booking(pg_temp.payload(pg_temp.dday(40))));
END
$t$;

SELECT pg_temp.expect_error(
  format('SELECT public.reschedule_booking(%L, %L::date, NULL, %L)', pg_temp.ref('resched'), pg_temp.dday(50), 'customer asked'),
  'Only Planning can move a booking to another delivery day%',
  'sales cannot move a booking');

SELECT pg_temp.as_user('planner');
SELECT public.decide_booking(pg_temp.ref('resched'), true, NULL, '[{"hatchery":"Kluang","qty":35000}]'::jsonb);

SELECT pg_temp.expect_error(
  format('SELECT public.reschedule_booking(%L, %L::date, NULL, %L)', pg_temp.ref('resched'), pg_temp.next_dow(0, 64), 'Kota has chicks'),
  'No hatchery produces on Sunday %: enter the forecast for that day first%',
  'move to a Sunday with no forecast is refused');

SELECT pg_temp.expect_error(
  format('SELECT public.reschedule_booking(%L, %L::date, NULL, %L)', pg_temp.ref('resched'), public.today_myt() - 1, 'late'),
  'Choose a date from today on%',
  'move to a past date is refused');

SELECT pg_temp.expect_error(
  format('SELECT public.reschedule_booking(%L, %L::date, NULL, %L)', pg_temp.ref('resched'), (pg_temp.bk('resched')).delivery_date, 'same'),
  'The booking is already on that date%',
  'move to the same date is refused');

SELECT pg_temp.expect_error(
  format('SELECT public.reschedule_booking(%L, %L::date, NULL, %L)', pg_temp.ref('resched'), pg_temp.dday(50), '  '),
  'Enter the reason for the move%',
  'move without a reason is refused');

SELECT pg_temp.expect_error(
  format('SELECT public.reschedule_booking(%L, %L::date, NULL, %L)', pg_temp.ref('cancel_open'), pg_temp.dday(50), 'x'),
  'Only pending or confirmed bookings can be moved%',
  'a cancelled booking cannot be moved');

SELECT pg_temp.expect_error(
  format('SELECT public.reschedule_booking(%L, %L::date, NULL, %L)', pg_temp.ref('alloc'), pg_temp.dday(50), 'x'),
  'This booking has already been delivered%',
  'a delivered booking cannot be moved');

-- Kota's odd Sunday is an exceptional forecast on its set date, not a schedule row.
SELECT public.upsert_forecast('Kota', pg_temp.next_dow(0, 64) - 21, false,
  '[{"breed":"COBB","chicks":40000}]'::jsonb, 'Exceptional Sunday hatch', 'Test Planner');

DO $t$
DECLARE
  sun    date := pg_temp.next_dow(0, 64);
  before public.bookings := pg_temp.bk('resched');
  b      public.bookings;
BEGIN
  PERFORM public.reschedule_booking(pg_temp.ref('resched'), sun,
    '[{"hatchery":"Kota","qty":35000}]'::jsonb, 'Kota has extra chicks; customer agreed');
  b := pg_temp.bk('resched');
  PERFORM pg_temp.ok(b.delivery_date = sun, 'move to a Kota Sunday: date changed');
  PERFORM pg_temp.ok(b.status = 'approved', 'move to a Kota Sunday: still confirmed');
  PERFORM pg_temp.ok(to_jsonb(b) - 'delivery_date' = to_jsonb(before) - 'delivery_date',
    'move to a Kota Sunday: nothing but the date changed (reference, is_late, lead_at_booking kept)');
  PERFORM pg_temp.ok(
    (SELECT jsonb_object_agg(hatchery_name, qty) FROM public.booking_allocations
     WHERE booking_id = pg_temp.ref('resched')) = '{"Kota":35000}'::jsonb,
    'move to a Kota Sunday: allocation replaced by the one given');
  PERFORM pg_temp.ok(EXISTS (
    SELECT 1 FROM public.booking_log WHERE booking_id = pg_temp.ref('resched') AND actor = pg_temp.uid('planner')
      AND text = 'Moved by Planning from ' || to_char(before.delivery_date, 'Dy DD/MM/YYYY')
                 || ' to Sun ' || to_char(sun, 'DD/MM/YYYY')
                 || '. Reason: Kota has extra chicks; customer agreed · allocated to Kota 35,000'),
    'move to a Kota Sunday: log names both dates, the reason and the allocation');
END
$t$;

-- The page sends the unchanged delivery date with every edit.
SELECT pg_temp.as_user('sales1');
DO $t$
DECLARE
  sun date := pg_temp.next_dow(0, 64);
BEGIN
  PERFORM public.edit_booking(pg_temp.ref('resched'),
    jsonb_build_object('slot', 'Night (after 20:00)', 'delivery_date', sun), NULL);
  PERFORM pg_temp.ok((pg_temp.bk('resched')).slot = 'Night (after 20:00)'
                     AND (pg_temp.bk('resched')).delivery_date = sun,
    'a booking Planning put on a Sunday can still have its other fields edited');
END
$t$;

SELECT pg_temp.as_user('planner');
DO $t$
DECLARE
  sun date := pg_temp.next_dow(0, 64);
  d   date := pg_temp.dday(50);
BEGIN
  PERFORM public.reschedule_booking(pg_temp.ref('resched'), d, NULL, 'Back to a regular day');
  PERFORM pg_temp.ok((pg_temp.bk('resched')).delivery_date = d, 'move back: date changed');
  PERFORM pg_temp.ok(NOT EXISTS (SELECT 1 FROM public.booking_allocations WHERE booking_id = pg_temp.ref('resched')),
    'move without an allocation clears the old date''s allocation');
  PERFORM pg_temp.ok(EXISTS (
    SELECT 1 FROM public.booking_log WHERE booking_id = pg_temp.ref('resched')
      AND text = 'Moved by Planning from Sun ' || to_char(sun, 'DD/MM/YYYY')
                 || ' to ' || to_char(d, 'Dy DD/MM/YYYY') || '. Reason: Back to a regular day · allocation cleared'),
    'move back: log says the allocation was cleared');
END
$t$;

SELECT pg_temp.as_user('sales1');
SELECT public.edit_booking(pg_temp.ref('move'),
  jsonb_build_object('delivery_date', pg_temp.dday(23)), 'Farm asked again for earlier chicks');
SELECT pg_temp.as_user('planner');
SELECT pg_temp.expect_error(
  format('SELECT public.reschedule_booking(%L, %L::date, NULL, %L)', pg_temp.ref('move'), pg_temp.dday(50), 'x'),
  'Decide the pending change request first%',
  'a booking with a change request waiting cannot be moved');


-- ── profiles guard ────────────────────────────────────────────────────────

SELECT pg_temp.as_user('sales1');
SELECT pg_temp.expect_error(
  format('UPDATE public.profiles SET booking_roles = %L WHERE id = %L', '{admin}', pg_temp.uid('sales1')),
  'Only an admin can change booking roles or a hatchery%',
  'a user cannot grant themselves booking roles');
SELECT pg_temp.ok(
  (SELECT booking_roles FROM public.profiles WHERE id = pg_temp.uid('sales1')) = '{sales}',
  'booking roles unchanged after the attempt');


-- ── RLS and grants: clients cannot write booking tables directly ───────────
-- Runs as the real client roles. Plain set_config and literal ids here,
-- because the pg_temp helpers are not guaranteed to be callable after SET ROLE.

SELECT set_config('request.jwt.claim.sub', 'aaaaaaaa-0000-4000-8000-000000000003', true);
SELECT set_config('request.jwt.claims',
  '{"sub":"aaaaaaaa-0000-4000-8000-000000000003","role":"authenticated"}', true);
SET LOCAL ROLE authenticated;

DO $t$
DECLARE
  n bigint;
BEGIN
  IF (SELECT count(*) FROM public.bookings WHERE farm_name = 'Test Farm A') = 0 THEN
    RAISE EXCEPTION 'FAIL rls: authenticated cannot read bookings';
  END IF;

  BEGIN
    INSERT INTO public.bookings (id, farm_name, cust_type, region, phone, sales_rep, delivery_date,
                                 slot, houses, qty, breed, sex, vaccines, status, lead_at_booking, created_by)
    VALUES ('DOC-991231-ZZZZ', 'Direct Farm', 'Customer', 'Central', '0', 'x', '2099-12-31',
            'Morning (06:00–10:00)', '[{"name":"H1","birds":1}]', 1, 'ROSS', 'Sexing', '{ND}', 'approved', 99,
            'aaaaaaaa-0000-4000-8000-000000000003');
    RAISE EXCEPTION 'FAIL rls: direct INSERT into bookings succeeded';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  UPDATE public.bookings SET status = 'approved' WHERE farm_name = 'Test Farm A';
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 0 THEN
    RAISE EXCEPTION 'FAIL rls: direct UPDATE of bookings changed % rows', n;
  END IF;

  DELETE FROM public.booking_log WHERE booking_id IN (SELECT id FROM public.bookings WHERE farm_name = 'Test Farm A');
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 0 THEN
    RAISE EXCEPTION 'FAIL rls: direct DELETE from booking_log removed % rows', n;
  END IF;

  BEGIN
    INSERT INTO public.booking_allocations (booking_id, hatchery_name, qty)
    SELECT id, 'Kota', 1 FROM public.bookings WHERE farm_name = 'Test Farm A' LIMIT 1;
    RAISE EXCEPTION 'FAIL rls: direct INSERT into booking_allocations succeeded';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  BEGIN
    INSERT INTO public.forecasts (hatchery_name, set_date, entered_by_name, entered_by)
    VALUES ('Kluang', '2099-12-31', 'x', 'aaaaaaaa-0000-4000-8000-000000000003');
    RAISE EXCEPTION 'FAIL rls: direct INSERT into forecasts succeeded';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  -- Planning may edit contacts and settings directly.
  INSERT INTO public.hatchery_contacts (hatchery_name, owner_name) VALUES ('Kota', 'Test Owner')
  ON CONFLICT (hatchery_name) DO UPDATE SET owner_name = excluded.owner_name;

  -- The schedule is admin-only, but every signed-in user reads it through supply_daily.
  IF (SELECT count(*) FROM public.supply_daily('2099-12-06', '2099-12-12') WHERE source = 'nominal') = 0 THEN
    RAISE EXCEPTION 'FAIL rls: authenticated cannot read hatchery_schedule through supply_daily';
  END IF;

  BEGIN
    INSERT INTO public.hatchery_schedule (hatchery_name, dow, nominal) VALUES ('Chengkau', 0, 1);
    RAISE EXCEPTION 'FAIL rls: planner inserted a hatchery_schedule row';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;

  UPDATE public.hatchery_schedule SET nominal = 1 WHERE hatchery_name = 'Kluang';
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 0 THEN
    RAISE EXCEPTION 'FAIL rls: planner updated % hatchery_schedule rows', n;
  END IF;

  DELETE FROM public.hatchery_schedule WHERE hatchery_name = 'Kluang';
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n <> 0 THEN
    RAISE EXCEPTION 'FAIL rls: planner deleted % hatchery_schedule rows', n;
  END IF;

  -- The RPCs themselves are callable as authenticated.
  IF public.booking_window('2026-11-27', '2026-10-30') <> 'open' THEN
    RAISE EXCEPTION 'FAIL grants: authenticated cannot call booking_window';
  END IF;
  -- 2026-12-07 is a Monday.
  IF NOT public.is_delivery_day('2026-12-07') OR NOT public.has_production('2026-12-07') THEN
    RAISE EXCEPTION 'FAIL grants: authenticated cannot call is_delivery_day / has_production';
  END IF;
END
$t$;

-- A sales user may not edit contacts.
SELECT set_config('request.jwt.claim.sub', 'aaaaaaaa-0000-4000-8000-000000000001', true);
SELECT set_config('request.jwt.claims',
  '{"sub":"aaaaaaaa-0000-4000-8000-000000000001","role":"authenticated"}', true);

DO $t$
BEGIN
  BEGIN
    INSERT INTO public.hatchery_contacts (hatchery_name, owner_name) VALUES ('Chengkau', 'Sales Owner');
    RAISE EXCEPTION 'FAIL rls: sales inserted a hatchery contact';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    INSERT INTO public.hatchery_schedule (hatchery_name, dow, nominal) VALUES ('Chengkau', 3, 1);
    RAISE EXCEPTION 'FAIL rls: sales inserted a hatchery_schedule row';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END
$t$;

RESET ROLE;
SET LOCAL ROLE anon;

DO $t$
BEGIN
  BEGIN
    PERFORM public.submit_booking('{}'::jsonb);
    RAISE EXCEPTION 'FAIL grants: anon could call submit_booking';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    PERFORM public.allocate_booking('DOC-991231-ZZZZ', '[]'::jsonb);
    RAISE EXCEPTION 'FAIL grants: anon could call allocate_booking';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    PERFORM public.reschedule_booking('DOC-991231-ZZZZ', '2099-12-31', NULL, 'x');
    RAISE EXCEPTION 'FAIL grants: anon could call reschedule_booking';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END
$t$;

RESET ROLE;

ROLLBACK;

-- Reached only if every check above passed (the editor stops at the first error).
SELECT 'ALL TESTS PASSED' AS result;
