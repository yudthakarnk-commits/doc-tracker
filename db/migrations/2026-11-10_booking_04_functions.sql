-- ══════════════════════════════════════════════════════════════════════════
-- 2026-11-10 — DOC Booking 4/5: date rules and the booking / forecast RPCs
--
-- STATUS: NOT YET APPLIED — needs files 01–03. Apply files 01 → 05 in order.
--
-- Why
--   The booking rules (28-day standard window, 23–27-day late window, who
--   may approve what) are enforced here, not in the page. Clients cannot
--   write the booking or forecast tables at all (file 05 gives them SELECT
--   only), so these security definer functions are the only way in and each
--   one re-checks the window and the caller's role.
--
-- Dates
--   "Today" is always today_myt(), the date in Asia/Kuala_Lumpur. The
--   database runs in UTC, and between 00:00 and 08:00 MYT current_date is
--   still yesterday, which would shift every window boundary by a day.
--
--   Company weeks run Sunday to Saturday and are numbered with the ISO week
--   of their Monday. company_week_no() is the single SQL definition; the
--   page has the one JS mirror of it.
--
-- One list of editable fields
--   _booking_editable_fields() names the columns a booking edit can touch.
--   Building, diffing, applying and parking a change request all read that
--   list, so adding an editable column is a one-line change there.
--
-- Error messages
--   RAISE messages are written to be shown to the user as they are.
-- ══════════════════════════════════════════════════════════════════════════


-- ── UP ────────────────────────────────────────────────────────────────────

BEGIN;

-- ── dates ─────────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.today_myt()
RETURNS date
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT (now() AT TIME ZONE 'Asia/Kuala_Lumpur')::date;
$$;

CREATE OR REPLACE FUNCTION public.company_week_start(d date)
RETURNS date
LANGUAGE sql IMMUTABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT d - extract(dow FROM d)::int;
$$;

CREATE OR REPLACE FUNCTION public.company_week_no(d date)
RETURNS integer
LANGUAGE sql IMMUTABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT extract(week FROM public.company_week_start(d) + 1)::int;
$$;

CREATE OR REPLACE FUNCTION public.booking_window_for_lead(p_lead integer)
RETURNS text
LANGUAGE sql IMMUTABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT CASE
    WHEN p_lead >= 28 THEN 'open'
    WHEN p_lead >= 23 THEN 'late'
    WHEN p_lead >= 0  THEN 'closed'
    ELSE 'past'
  END;
$$;

-- ref exists so tests can pin "today"; the app always uses the default.
CREATE OR REPLACE FUNCTION public.booking_window(d date, ref date DEFAULT public.today_myt())
RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT public.booking_window_for_lead(d - ref);
$$;

CREATE OR REPLACE FUNCTION public.gen_booking_ref(delivery date)
RETURNS text
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  chars constant text := 'ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789';
  v_ref text;
BEGIN
  LOOP
    v_ref := 'DOC-' || to_char(delivery, 'YYMMDD') || '-' ||
             (SELECT string_agg(substr(chars, 1 + floor(random() * 36)::int, 1), '')
              FROM generate_series(1, 4));
    EXIT WHEN NOT EXISTS (SELECT 1 FROM public.bookings WHERE id = v_ref);
  END LOOP;
  RETURN v_ref;
END;
$$;


-- ── roles ─────────────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.has_planning_role()
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT public.has_booking_role('planner') OR public.has_booking_role('approver');
$$;


-- ── forecast arithmetic ───────────────────────────────────────────────────

-- The one place chicks are derived from eggs. Broiler hatcheries: every chick
-- is broiler. GP (Kota): only the by-product share is broiler, the rest PS.
CREATE OR REPLACE FUNCTION public.forecast_line_split(
  p_eggs_set integer, p_hatch_pct numeric, p_byproduct_pct numeric, p_hatchery_type text)
RETURNS TABLE (chicks integer, broiler integer, ps integer)
LANGUAGE sql IMMUTABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT c.chicks,
         CASE WHEN p_hatchery_type = 'gp' THEN c.byproduct ELSE c.chicks END,
         CASE WHEN p_hatchery_type = 'gp' THEN c.chicks - c.byproduct ELSE 0 END
  FROM (
    SELECT x.chicks, round(x.chicks * p_byproduct_pct / 100)::int AS byproduct
    FROM (SELECT round(p_eggs_set * p_hatch_pct / 100)::int AS chicks) x
  ) c;
$$;


-- ── booking internals (not callable by clients) ───────────────────────────

CREATE OR REPLACE FUNCTION public._booking_editable_fields()
RETURNS text[]
LANGUAGE sql IMMUTABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT ARRAY[
    'farm_name', 'farm_code', 'location', 'cust_type', 'region',
    'contact', 'phone', 'email', 'sales_rep', 'po_ref',
    'delivery_date', 'slot', 'flex_before', 'flex_after',
    'houses', 'tol_plus', 'tol_minus', 'breed', 'sex', 'vaccines', 'note'
  ]::text[];
$$;

CREATE OR REPLACE FUNCTION public._booking_field_labels(p_fields text[])
RETURNS text
LANGUAGE sql IMMUTABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT string_agg(coalesce(m ->> f, f), ', ' ORDER BY o)
  FROM unnest(p_fields) WITH ORDINALITY AS u(f, o),
       (SELECT '{"farm_name":"Farm","farm_code":"Farm code","location":"Location",
                 "cust_type":"Customer type","region":"Region","contact":"Contact",
                 "phone":"Phone","email":"Email","sales_rep":"Sales rep",
                 "po_ref":"PO / reference","delivery_date":"Delivery date","slot":"Time",
                 "flex_before":"Shift earlier","flex_after":"Shift later","houses":"Houses",
                 "qty":"Quantity","tol_plus":"+%","tol_minus":"−%","breed":"Breed",
                 "sex":"Sex","vaccines":"Vaccines","note":"Notes"}'::jsonb AS m) labels;
$$;

CREATE OR REPLACE FUNCTION public._booking_actor_name()
RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT coalesce(nullif(btrim(p.name), ''), p.email)
  FROM public.profiles p WHERE p.id = auth.uid();
$$;

CREATE OR REPLACE FUNCTION public._booking_log(p_id text, p_text text)
RETURNS void
LANGUAGE sql VOLATILE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  INSERT INTO public.booking_log (booking_id, actor, actor_name, text)
  VALUES (p_id, auth.uid(), public._booking_actor_name(), p_text);
$$;

-- Lays payload over base, validates the result and derives qty from houses.
-- Unknown keys are refused rather than ignored, so a misspelt field from the
-- page fails loudly instead of silently not saving.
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
  IF r.sex IS NULL OR r.sex NOT IN ('Mixed (as hatched)', 'Male', 'Female') THEN
    RAISE EXCEPTION 'Sex is required (Mixed (as hatched), Male or Female)';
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

CREATE OR REPLACE FUNCTION public._booking_changed_fields(a public.bookings, b public.bookings)
RETURNS text[]
LANGUAGE sql IMMUTABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT coalesce(array_agg(k ORDER BY o), '{}')
  FROM unnest(public._booking_editable_fields() || 'qty'::text) WITH ORDINALITY AS u(k, o)
  WHERE to_jsonb(a) -> k IS DISTINCT FROM to_jsonb(b) -> k;
$$;

CREATE OR REPLACE FUNCTION public._booking_fields_json(r public.bookings)
RETURNS jsonb
LANGUAGE sql IMMUTABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT jsonb_object_agg(k, to_jsonb(r) -> k)
  FROM unnest(public._booking_editable_fields() || 'qty'::text) AS k;
$$;

-- Writes the editable columns (and qty) of p_new onto the stored row. A
-- quantity change invalidates any allocation, which must sum to qty, so the
-- allocation is cleared and Planning allocates again.
CREATE OR REPLACE FUNCTION public._booking_apply(p_old public.bookings, p_new public.bookings)
RETURNS void
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  cols text;
BEGIN
  SELECT string_agg(quote_ident(c), ', ') INTO cols
  FROM unnest(public._booking_editable_fields() || 'qty'::text) AS c;

  EXECUTE format(
    'UPDATE public.bookings SET (%1$s) = (SELECT %1$s FROM jsonb_populate_record(NULL::public.bookings, $1)) WHERE id = $2',
    cols)
  USING to_jsonb(p_new), p_old.id;

  IF p_new.qty <> p_old.qty
     AND EXISTS (SELECT 1 FROM public.booking_allocations WHERE booking_id = p_old.id) THEN
    DELETE FROM public.booking_allocations WHERE booking_id = p_old.id;
    PERFORM public._booking_log(p_old.id, 'Allocation cleared: quantity changed');
  END IF;
END;
$$;

-- Replaces a booking's allocation. NULL keeps what is there; [] clears it;
-- otherwise the parts must sum exactly to p_qty. Returns a phrase for the log.
CREATE OR REPLACE FUNCTION public._booking_set_allocations(p_id text, p_qty integer, p_alloc jsonb)
RETURNS text
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  a     jsonb;
  q     numeric;
  total integer := 0;
  descr text;
BEGIN
  IF p_alloc IS NULL OR jsonb_typeof(p_alloc) = 'null' THEN
    RETURN NULL;
  END IF;
  IF jsonb_typeof(p_alloc) <> 'array' THEN
    RAISE EXCEPTION 'Allocation must be a list of {hatchery, qty}';
  END IF;

  FOR a IN SELECT e FROM jsonb_array_elements(p_alloc) AS e LOOP
    q := CASE WHEN jsonb_typeof(a -> 'qty') = 'number' THEN (a ->> 'qty')::numeric END;
    IF q IS NULL OR q <= 0 OR q <> trunc(q) THEN
      RAISE EXCEPTION 'Each allocation needs a whole quantity above 0';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.hatcheries WHERE name = a ->> 'hatchery' AND active) THEN
      RAISE EXCEPTION 'Unknown hatchery in allocation: %', coalesce(a ->> 'hatchery', 'none');
    END IF;
    total := total + q::int;
  END LOOP;

  IF (SELECT count(DISTINCT e ->> 'hatchery') FROM jsonb_array_elements(p_alloc) AS e)
     <> jsonb_array_length(p_alloc) THEN
    RAISE EXCEPTION 'A hatchery appears more than once in the allocation';
  END IF;
  IF jsonb_array_length(p_alloc) > 0 AND total <> p_qty THEN
    RAISE EXCEPTION 'Allocated % chicks but the booking is for %: the total must match', total, p_qty;
  END IF;

  DELETE FROM public.booking_allocations WHERE booking_id = p_id;
  INSERT INTO public.booking_allocations (booking_id, hatchery_name, qty)
  SELECT p_id, e ->> 'hatchery', (e ->> 'qty')::numeric::int
  FROM jsonb_array_elements(p_alloc) AS e;

  SELECT string_agg(hatchery_name || ' ' || to_char(qty, 'FM999,999,999'), ' + ' ORDER BY qty DESC)
  INTO descr
  FROM public.booking_allocations WHERE booking_id = p_id;

  RETURN coalesce('allocated to ' || descr, 'allocation cleared');
END;
$$;

-- Loads a booking for an edit or cancellation, locked, after checking the
-- caller may change it: Planning may change any booking, sales only their own.
CREATE OR REPLACE FUNCTION public._booking_for_change(p_id text)
RETURNS public.bookings
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  b public.bookings;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Not signed in' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT * INTO b FROM public.bookings WHERE id = p_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Booking % not found', p_id;
  END IF;

  IF NOT public.has_planning_role()
     AND NOT (public.has_booking_role('sales') AND b.created_by = auth.uid()) THEN
    RAISE EXCEPTION 'You can only change bookings you created'
      USING ERRCODE = 'insufficient_privilege';
  END IF;

  IF b.status NOT IN ('pending', 'approved') THEN
    RAISE EXCEPTION 'Booking % is % and cannot be changed', p_id, replace(b.status, '_', ' ');
  END IF;

  RETURN b;
END;
$$;


-- ── booking RPCs ──────────────────────────────────────────────────────────

-- payload: the editable fields (see _booking_editable_fields) plus
-- late_reason. qty, if sent, is ignored and recomputed from houses.
CREATE OR REPLACE FUNCTION public.submit_booking(payload jsonb)
RETURNS text
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  r        public.bookings;
  v_lead   integer;
  v_window text;
  v_reason text := nullif(btrim(payload ->> 'late_reason'), '');
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Not signed in' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF NOT (public.has_booking_role('sales') OR public.has_planning_role()) THEN
    RAISE EXCEPTION 'Your account is not allowed to create bookings'
      USING ERRCODE = 'insufficient_privilege';
  END IF;

  -- jsonb_populate_record does not apply column defaults, so the four
  -- defaulted fields are seeded here with the same values as the table.
  r := public._booking_build(
         jsonb_populate_record(NULL::public.bookings,
           '{"flex_before":1,"flex_after":2,"tol_plus":2,"tol_minus":2}'::jsonb),
         payload - 'late_reason');

  v_lead   := r.delivery_date - public.today_myt();
  v_window := public.booking_window_for_lead(v_lead);

  IF v_window IN ('closed', 'past') THEN
    RAISE EXCEPTION 'Delivery on % is % days away: bookings close 23 days before delivery',
      to_char(r.delivery_date, 'DD/MM/YYYY'), v_lead;
  END IF;
  IF v_window = 'late' AND v_reason IS NULL THEN
    RAISE EXCEPTION 'Delivery is % days away (under 28): enter a reason for this late booking', v_lead;
  END IF;

  r.id              := public.gen_booking_ref(r.delivery_date);
  r.status          := 'pending';
  r.is_late         := v_window = 'late';
  r.late_reason     := CASE WHEN v_window = 'late' THEN v_reason END;
  r.lead_at_booking := v_lead;
  r.change_request  := NULL;
  r.created_by      := auth.uid();
  r.created_at      := now();
  r.approved_by     := NULL;
  r.approved_at     := NULL;

  INSERT INTO public.bookings SELECT (r).*;

  PERFORM public._booking_log(r.id,
    CASE WHEN r.is_late
      THEN format('Late-booking request (%s days left). Reason: %s', v_lead, v_reason)
      ELSE format('Booking created (%s days ahead)', v_lead)
    END);

  RETURN r.id;
END;
$$;

-- payload: only the fields being changed (any subset of the editable fields).
-- The window is judged on the smaller lead of the current and the new
-- delivery date, so moving a date cannot escape the late rules.
CREATE OR REPLACE FUNCTION public.edit_booking(p_id text, payload jsonb, reason text)
RETURNS void
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  b        public.bookings;
  r        public.bookings;
  v_fields text[];
  v_lead   integer;
  v_window text;
  v_reason text := nullif(btrim(reason), '');
BEGIN
  b := public._booking_for_change(p_id);
  r := public._booking_build(b, payload);

  v_fields := public._booking_changed_fields(b, r);
  IF cardinality(v_fields) = 0 THEN
    RAISE EXCEPTION 'No changes';
  END IF;

  v_lead   := least(b.delivery_date, r.delivery_date) - public.today_myt();
  v_window := public.booking_window_for_lead(v_lead);

  IF v_window IN ('closed', 'past') THEN
    RAISE EXCEPTION '% days left: changes close 23 days before delivery', v_lead;
  END IF;

  IF v_window = 'open' THEN
    PERFORM public._booking_apply(b, r);
    -- A change inside the open window is a fresh standard request, so it
    -- loses any late flag and goes back to Planning for re-confirmation.
    UPDATE public.bookings SET status = 'pending', is_late = false WHERE id = p_id;
    PERFORM public._booking_log(p_id,
      format('Changed %s → awaiting re-confirmation', public._booking_field_labels(v_fields))
      || coalesce('. Reason: ' || v_reason, ''));
  ELSE
    IF v_reason IS NULL THEN
      RAISE EXCEPTION '% days left (under 28): enter a reason for the change request', v_lead;
    END IF;
    UPDATE public.bookings
    SET status = 'change_pending',
        change_request = jsonb_build_object(
          'type', 'edit',
          'data', public._booking_fields_json(r),
          'fields', to_jsonb(v_fields),
          'reason', v_reason,
          'lead', v_lead,
          'prev_status', b.status,
          'at', now(),
          'by', auth.uid(),
          'by_name', public._booking_actor_name())
    WHERE id = p_id;
    PERFORM public._booking_log(p_id,
      format('Change request (%s), %s days left. Reason: %s',
             public._booking_field_labels(v_fields), v_lead, v_reason));
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.cancel_booking(p_id text, reason text)
RETURNS void
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  b        public.bookings;
  v_lead   integer;
  v_window text;
  v_reason text := nullif(btrim(reason), '');
BEGIN
  b := public._booking_for_change(p_id);

  IF v_reason IS NULL THEN
    RAISE EXCEPTION 'Enter a reason for the cancellation';
  END IF;

  v_lead   := b.delivery_date - public.today_myt();
  v_window := public.booking_window_for_lead(v_lead);

  IF v_window IN ('closed', 'past') THEN
    RAISE EXCEPTION '% days left: cancellations close 23 days before delivery', v_lead;
  END IF;

  IF v_window = 'open' THEN
    UPDATE public.bookings SET status = 'cancelled' WHERE id = p_id;
    PERFORM public._booking_log(p_id, 'Booking cancelled. Reason: ' || v_reason);
  ELSE
    UPDATE public.bookings
    SET status = 'change_pending',
        change_request = jsonb_build_object(
          'type', 'cancel',
          'reason', v_reason,
          'lead', v_lead,
          'prev_status', b.status,
          'at', now(),
          'by', auth.uid(),
          'by_name', public._booking_actor_name())
    WHERE id = p_id;
    PERFORM public._booking_log(p_id,
      format('Cancellation request (%s days left). Reason: %s', v_lead, v_reason));
  END IF;
END;
$$;

-- p_allocations: NULL keeps the current allocation, [] clears it,
-- [{"hatchery":"Kluang","qty":5000}, ...] replaces it (must sum to qty).
-- Ignored when rejecting and for cancellation requests.
CREATE OR REPLACE FUNCTION public.decide_booking(
  p_id text, p_approve boolean, p_note text, p_allocations jsonb DEFAULT NULL)
RETURNS void
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  b       public.bookings;
  r       public.bookings;
  cr      jsonb;
  v_note  text := nullif(btrim(p_note), '');
  v_alloc text;
  v_what  text;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Not signed in' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF p_approve IS NULL THEN
    RAISE EXCEPTION 'Approve or reject must be given';
  END IF;

  SELECT * INTO b FROM public.bookings WHERE id = p_id FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Booking % not found', p_id;
  END IF;
  IF b.status NOT IN ('pending', 'change_pending') THEN
    RAISE EXCEPTION 'Booking % is % and is not waiting for a decision', p_id, b.status;
  END IF;

  cr := b.change_request;

  IF (cr IS NULL AND b.is_late) OR (cr IS NOT NULL AND (cr ->> 'lead')::int < 28) THEN
    IF NOT public.has_booking_role('approver') THEN
      RAISE EXCEPTION 'Late bookings and late change requests need an authorised approver'
        USING ERRCODE = 'insufficient_privilege';
    END IF;
  ELSIF NOT public.has_planning_role() THEN
    RAISE EXCEPTION 'Only Planning can approve or reject bookings'
      USING ERRCODE = 'insufficient_privilege';
  END IF;

  IF NOT p_approve AND v_note IS NULL THEN
    RAISE EXCEPTION 'Enter the rejection reason in the note';
  END IF;

  IF cr IS NULL THEN
    IF p_approve THEN
      v_alloc := public._booking_set_allocations(p_id, b.qty, p_allocations);
      UPDATE public.bookings
      SET status = 'approved', approved_by = auth.uid(), approved_at = now()
      WHERE id = p_id;
      PERFORM public._booking_log(p_id, 'Booking approved'
        || coalesce(' · ' || v_note, '') || coalesce(' · ' || v_alloc, ''));
    ELSE
      UPDATE public.bookings SET status = 'rejected' WHERE id = p_id;
      PERFORM public._booking_log(p_id, 'Rejected · ' || v_note);
    END IF;
    RETURN;
  END IF;

  v_what := CASE cr ->> 'type' WHEN 'cancel' THEN 'cancellation' ELSE 'change' END;

  IF NOT p_approve THEN
    -- Only status and change_request move; every booking value stays as it
    -- was before the request.
    UPDATE public.bookings
    SET status = cr ->> 'prev_status', change_request = NULL
    WHERE id = p_id;
    PERFORM public._booking_log(p_id,
      format('Rejected %s · %s (original booking kept)', v_what, v_note));
  ELSIF cr ->> 'type' = 'cancel' THEN
    UPDATE public.bookings
    SET status = 'cancelled', change_request = NULL
    WHERE id = p_id;
    PERFORM public._booking_log(p_id, 'Approved cancellation' || coalesce(' · ' || v_note, ''));
  ELSE
    r := jsonb_populate_record(b, cr -> 'data');
    PERFORM public._booking_apply(b, r);
    v_alloc := public._booking_set_allocations(p_id, r.qty, p_allocations);
    UPDATE public.bookings
    SET status = 'approved', change_request = NULL,
        approved_by = auth.uid(), approved_at = now()
    WHERE id = p_id;
    PERFORM public._booking_log(p_id,
      format('Approved change (%s)',
             public._booking_field_labels(ARRAY(SELECT jsonb_array_elements_text(cr -> 'fields'))))
      || coalesce(' · ' || v_note, '') || coalesce(' · ' || v_alloc, ''));
  END IF;
END;
$$;

-- Records a confirmation sent by hand (copy text, email, WhatsApp link).
CREATE OR REPLACE FUNCTION public.log_booking_send(p_id text, p_channel text)
RETURNS void
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  b public.bookings;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Not signed in' USING ERRCODE = 'insufficient_privilege';
  END IF;
  SELECT * INTO b FROM public.bookings WHERE id = p_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Booking % not found', p_id;
  END IF;
  IF NOT public.has_planning_role() AND b.created_by IS DISTINCT FROM auth.uid() THEN
    RAISE EXCEPTION 'You can only send confirmations for bookings you created'
      USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF b.status <> 'approved' THEN
    RAISE EXCEPTION 'Only confirmed bookings can be sent a confirmation';
  END IF;
  IF p_channel IS NULL OR p_channel NOT IN ('email', 'whatsapp', 'copy') THEN
    RAISE EXCEPTION 'Channel must be email, whatsapp or copy';
  END IF;

  INSERT INTO public.booking_sends (booking_id, channel, actor) VALUES (p_id, p_channel, auth.uid());
END;
$$;


-- ── forecast RPC ──────────────────────────────────────────────────────────

-- p_lines: [{"breed":"ROSS","eggs_set":40000,"hatch_pct":85,"byproduct_pct":0}, ...]
-- byproduct_pct only for the GP hatchery. Returns the forecast id.
CREATE OR REPLACE FUNCTION public.upsert_forecast(
  p_hatchery text, p_set_date date, p_no_set boolean, p_lines jsonb,
  p_note text, p_entered_by_name text)
RETURNS bigint
LANGUAGE plpgsql VOLATILE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  h         public.hatcheries;
  l         jsonb;
  v_eggs    numeric;
  v_hatch   numeric;
  v_byprod  numeric;
  v_name    text := coalesce(nullif(btrim(p_entered_by_name), ''), public._booking_actor_name());
  v_id      bigint;
  v_broiler integer;
  v_ps      integer;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Not signed in' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT * INTO h FROM public.hatcheries WHERE name = p_hatchery;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Unknown hatchery: %', coalesce(p_hatchery, 'none');
  END IF;

  IF NOT (public.has_planning_role()
          OR (public.has_booking_role('hatchery') AND coalesce(public.own_hatchery() = p_hatchery, false))) THEN
    RAISE EXCEPTION 'You can only enter forecasts for your own hatchery'
      USING ERRCODE = 'insufficient_privilege';
  END IF;

  IF p_set_date IS NULL THEN
    RAISE EXCEPTION 'Egg set date is required';
  END IF;
  IF v_name IS NULL THEN
    RAISE EXCEPTION 'Entered by is required';
  END IF;

  IF coalesce(p_no_set, false) THEN
    IF p_lines IS NOT NULL AND jsonb_typeof(p_lines) = 'array' AND jsonb_array_length(p_lines) > 0 THEN
      RAISE EXCEPTION 'No egg setting on this date cannot have forecast lines';
    END IF;
  ELSE
    IF p_lines IS NULL OR jsonb_typeof(p_lines) <> 'array' OR jsonb_array_length(p_lines) = 0 THEN
      RAISE EXCEPTION 'Enter at least one breed line, or tick No egg setting on this date';
    END IF;
    FOR l IN SELECT e FROM jsonb_array_elements(p_lines) AS e LOOP
      IF NOT EXISTS (SELECT 1 FROM public.breeds WHERE code = l ->> 'breed' AND active) THEN
        RAISE EXCEPTION 'Unknown breed in forecast: %', coalesce(l ->> 'breed', 'none');
      END IF;
      v_eggs   := CASE WHEN jsonb_typeof(l -> 'eggs_set')  = 'number' THEN (l ->> 'eggs_set')::numeric END;
      v_hatch  := CASE WHEN jsonb_typeof(l -> 'hatch_pct') = 'number' THEN (l ->> 'hatch_pct')::numeric END;
      v_byprod := CASE WHEN l -> 'byproduct_pct' IS NULL OR jsonb_typeof(l -> 'byproduct_pct') = 'null' THEN 0
                       WHEN jsonb_typeof(l -> 'byproduct_pct') = 'number' THEN (l ->> 'byproduct_pct')::numeric END;
      IF v_eggs IS NULL OR v_eggs < 0 OR v_eggs <> trunc(v_eggs) THEN
        RAISE EXCEPTION 'Eggs set must be a whole number of 0 or more';
      END IF;
      IF v_hatch IS NULL OR v_hatch NOT BETWEEN 0 AND 100 THEN
        RAISE EXCEPTION 'Hatch %% must be between 0 and 100';
      END IF;
      IF v_byprod IS NULL OR v_byprod NOT BETWEEN 0 AND 100 THEN
        RAISE EXCEPTION 'By-product %% must be between 0 and 100';
      END IF;
      IF h.hatchery_type <> 'gp' AND v_byprod <> 0 THEN
        RAISE EXCEPTION 'By-product %% applies only to the GP hatchery';
      END IF;
    END LOOP;
    IF (SELECT count(DISTINCT e ->> 'breed') FROM jsonb_array_elements(p_lines) AS e)
       <> jsonb_array_length(p_lines) THEN
      RAISE EXCEPTION 'A breed appears more than once in the forecast';
    END IF;
  END IF;

  -- late_entry is decided on the first save only (ON CONFLICT leaves it).
  INSERT INTO public.forecasts
    (hatchery_name, set_date, no_set, note, entered_by_name, entered_by, late_entry)
  VALUES
    (p_hatchery, p_set_date, coalesce(p_no_set, false), nullif(btrim(p_note), ''),
     v_name, auth.uid(), public.today_myt() > p_set_date - 7)
  ON CONFLICT (hatchery_name, set_date) DO UPDATE
  SET no_set          = excluded.no_set,
      note            = excluded.note,
      entered_by_name = excluded.entered_by_name,
      entered_by      = excluded.entered_by,
      updated_at      = now()
  RETURNING id INTO v_id;

  DELETE FROM public.forecast_lines WHERE forecast_id = v_id;
  IF NOT coalesce(p_no_set, false) THEN
    INSERT INTO public.forecast_lines (forecast_id, breed, eggs_set, hatch_pct, byproduct_pct)
    SELECT v_id, e ->> 'breed', (e ->> 'eggs_set')::numeric::int, (e ->> 'hatch_pct')::numeric,
           coalesce((e ->> 'byproduct_pct')::numeric, 0)
    FROM jsonb_array_elements(p_lines) AS e;
  END IF;

  SELECT coalesce(sum(s.broiler), 0), coalesce(sum(s.ps), 0)
  INTO v_broiler, v_ps
  FROM public.forecast_lines fl
  CROSS JOIN LATERAL public.forecast_line_split(fl.eggs_set, fl.hatch_pct, fl.byproduct_pct, h.hatchery_type) s
  WHERE fl.forecast_id = v_id;

  INSERT INTO public.forecast_revisions (forecast_id, by_user, by_name, lead, broiler, ps, no_set)
  VALUES (v_id, auth.uid(), v_name, p_set_date - public.today_myt(), v_broiler, v_ps, coalesce(p_no_set, false));

  RETURN v_id;
END;
$$;


-- ── privileges ────────────────────────────────────────────────────────────
-- Supabase grants EXECUTE on new functions to anon and authenticated by
-- default, so both are revoked explicitly, not just PUBLIC.

REVOKE ALL ON FUNCTION
  public.today_myt(),
  public.company_week_start(date),
  public.company_week_no(date),
  public.booking_window_for_lead(integer),
  public.booking_window(date, date),
  public.gen_booking_ref(date),
  public.has_planning_role(),
  public.forecast_line_split(integer, numeric, numeric, text),
  public.submit_booking(jsonb),
  public.edit_booking(text, jsonb, text),
  public.cancel_booking(text, text),
  public.decide_booking(text, boolean, text, jsonb),
  public.log_booking_send(text, text),
  public.upsert_forecast(text, date, boolean, jsonb, text, text)
FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION
  public.today_myt(),
  public.company_week_start(date),
  public.company_week_no(date),
  public.booking_window_for_lead(integer),
  public.booking_window(date, date),
  public.gen_booking_ref(date),
  public.has_planning_role(),
  public.forecast_line_split(integer, numeric, numeric, text),
  public.submit_booking(jsonb),
  public.edit_booking(text, jsonb, text),
  public.cancel_booking(text, text),
  public.decide_booking(text, boolean, text, jsonb),
  public.log_booking_send(text, text),
  public.upsert_forecast(text, date, boolean, jsonb, text, text)
TO authenticated;

REVOKE ALL ON FUNCTION
  public._booking_editable_fields(),
  public._booking_field_labels(text[]),
  public._booking_actor_name(),
  public._booking_log(text, text),
  public._booking_build(public.bookings, jsonb),
  public._booking_changed_fields(public.bookings, public.bookings),
  public._booking_fields_json(public.bookings),
  public._booking_apply(public.bookings, public.bookings),
  public._booking_set_allocations(text, integer, jsonb),
  public._booking_for_change(text)
FROM PUBLIC, anon, authenticated;

COMMIT;


-- ── VERIFY ────────────────────────────────────────────────────────────────
-- SELECT public.today_myt();                                         -- today in Malaysia
-- SELECT public.company_week_no('2026-12-06'), public.company_week_no('2026-11-15');  -- 50, 47
-- SELECT public.booking_window('2026-11-27', '2026-10-30'),          -- open
--        public.booking_window('2026-11-27', '2026-10-31'),          -- late
--        public.booking_window('2026-11-27', '2026-11-05');          -- closed
-- The full suite: db/tests/2026-11-10_booking_phase1_tests.sql


-- ── DOWN ──────────────────────────────────────────────────────────────────
-- Run the DOWN block of file 05 first (its policies and supply_daily call
-- these functions). Data is untouched.
--
-- BEGIN;
-- DROP FUNCTION IF EXISTS public.upsert_forecast(text, date, boolean, jsonb, text, text);
-- DROP FUNCTION IF EXISTS public.log_booking_send(text, text);
-- DROP FUNCTION IF EXISTS public.decide_booking(text, boolean, text, jsonb);
-- DROP FUNCTION IF EXISTS public.cancel_booking(text, text);
-- DROP FUNCTION IF EXISTS public.edit_booking(text, jsonb, text);
-- DROP FUNCTION IF EXISTS public.submit_booking(jsonb);
-- DROP FUNCTION IF EXISTS public._booking_for_change(text);
-- DROP FUNCTION IF EXISTS public._booking_set_allocations(text, integer, jsonb);
-- DROP FUNCTION IF EXISTS public._booking_apply(public.bookings, public.bookings);
-- DROP FUNCTION IF EXISTS public._booking_fields_json(public.bookings);
-- DROP FUNCTION IF EXISTS public._booking_changed_fields(public.bookings, public.bookings);
-- DROP FUNCTION IF EXISTS public._booking_build(public.bookings, jsonb);
-- DROP FUNCTION IF EXISTS public._booking_log(text, text);
-- DROP FUNCTION IF EXISTS public._booking_actor_name();
-- DROP FUNCTION IF EXISTS public._booking_field_labels(text[]);
-- DROP FUNCTION IF EXISTS public._booking_editable_fields();
-- DROP FUNCTION IF EXISTS public.forecast_line_split(integer, numeric, numeric, text);
-- DROP FUNCTION IF EXISTS public.has_planning_role();
-- DROP FUNCTION IF EXISTS public.gen_booking_ref(date);
-- DROP FUNCTION IF EXISTS public.booking_window(date, date);
-- DROP FUNCTION IF EXISTS public.booking_window_for_lead(integer);
-- DROP FUNCTION IF EXISTS public.company_week_no(date);
-- DROP FUNCTION IF EXISTS public.company_week_start(date);
-- DROP FUNCTION IF EXISTS public.today_myt();
-- COMMIT;
