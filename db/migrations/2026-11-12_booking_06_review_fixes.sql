-- ══════════════════════════════════════════════════════════════════════════
-- 2026-11-12 — DOC Booking 6: product-owner review fixes (sex values, Kota
-- forecast as a direct quantity, several estimate lines per set date)
--
-- STATUS: NOT YET APPLIED — needs files 01–05. Safe to re-run.
--
-- Why
--   Sex
--     The business books 'Sexing' or 'No Sexing', and a contract farm can
--     only ask for 'Prefer Sexing' (it takes what the hatchery can sex). The
--     pair rule lives in the table CHECK as well as in _booking_build, so a
--     parked change request cannot slip an invalid pair in on approval.
--     Existing rows map Mixed (as hatched) → No Sexing, Male/Female → Sexing,
--     and any contract-farm row → Prefer Sexing; parked change_request data
--     is mapped the same way.
--
--   Kota forecast
--     Kota does not forecast by eggs × hatch % × by-product %. It knows how
--     many broiler chicks (its by-product) it will have and types that
--     number. A GP line therefore stores chicks and nothing else; a broiler
--     hatchery line stores eggs_set + hatch_pct and no chicks. The table
--     CHECK enforces the two shapes; upsert_forecast decides which shape a
--     hatchery may send. byproduct_pct is dropped: old Kota lines are
--     converted to their computed by-product chicks first, and broiler lines
--     only ever held 0.
--
--     forecast_lines.broiler (generated) is now the one place chicks are
--     derived, replacing forecast_line_split. PS chicks are no longer
--     forecast, so v_forecast_daily.ps_chicks and forecast_revisions.ps are 0
--     from here on (columns kept so supply_daily and the page read the same
--     shape).
--
--   Several lines per set date
--     A hatchery may set the same breed from different flocks on one date,
--     so the (forecast_id, breed) key goes; lines get their own id, which
--     also keeps them in the order entered. egg_age is optional free text
--     ('3–7 days', 'Week 30–32'). v_forecast_daily sums duplicate breeds
--     before building broiler_by_breed.
--
-- RPC signatures do not change. upsert_forecast lines now take
--   broiler hatchery: {"breed","eggs_set","hatch_pct","egg_age"?}
--   GP hatchery:      {"breed","chicks","egg_age"?}
-- and refuse any other key, so a stale page sending byproduct_pct fails
-- loudly instead of saving something else.
-- ══════════════════════════════════════════════════════════════════════════


-- ── UP ────────────────────────────────────────────────────────────────────

BEGIN;

-- ── sex ───────────────────────────────────────────────────────────────────

ALTER TABLE public.bookings DROP CONSTRAINT IF EXISTS bookings_sex_check;

UPDATE public.bookings
SET sex = CASE WHEN cust_type = 'Contract farm'       THEN 'Prefer Sexing'
               WHEN sex IN ('Male', 'Female', 'Prefer Sexing') THEN 'Sexing'
               ELSE 'No Sexing' END
WHERE sex NOT IN ('Sexing', 'No Sexing', 'Prefer Sexing')
   OR (sex = 'Prefer Sexing') <> (cust_type = 'Contract farm');

UPDATE public.bookings
SET change_request = jsonb_set(change_request, '{data,sex}', to_jsonb(
      CASE WHEN change_request #>> '{data,cust_type}' = 'Contract farm' THEN 'Prefer Sexing'
           WHEN change_request #>> '{data,sex}' IN ('Male', 'Female', 'Prefer Sexing') THEN 'Sexing'
           ELSE 'No Sexing' END))
WHERE change_request ? 'data'
  AND (change_request #>> '{data,sex}' NOT IN ('Sexing', 'No Sexing', 'Prefer Sexing')
       OR (change_request #>> '{data,sex}' = 'Prefer Sexing')
          <> (change_request #>> '{data,cust_type}' = 'Contract farm'));

ALTER TABLE public.bookings ADD CONSTRAINT bookings_sex_check
  CHECK (sex IN ('Sexing', 'No Sexing', 'Prefer Sexing')
         AND (sex = 'Prefer Sexing') = (cust_type = 'Contract farm'));


-- ── forecast_lines shape ──────────────────────────────────────────────────

ALTER TABLE public.forecast_lines
  ADD COLUMN IF NOT EXISTS chicks  integer CHECK (chicks >= 0),
  ADD COLUMN IF NOT EXISTS egg_age text,
  ALTER COLUMN eggs_set  DROP NOT NULL,
  ALTER COLUMN hatch_pct DROP NOT NULL;

DO $fix$
BEGIN
  IF EXISTS (SELECT 1 FROM information_schema.columns
             WHERE table_schema = 'public' AND table_name = 'forecast_lines'
               AND column_name = 'byproduct_pct') THEN
    -- Same arithmetic as the old forecast_line_split, so Kota's supply does
    -- not move when the line changes shape.
    EXECUTE $sql$
      UPDATE public.forecast_lines fl
      SET chicks    = round(round(fl.eggs_set * fl.hatch_pct / 100)::int * fl.byproduct_pct / 100)::int,
          eggs_set  = NULL,
          hatch_pct = NULL
      FROM public.forecasts f
      JOIN public.hatcheries h ON h.name = f.hatchery_name
      WHERE fl.forecast_id = f.id AND h.hatchery_type = 'gp' AND fl.chicks IS NULL
    $sql$;
  END IF;
END
$fix$;

ALTER TABLE public.forecast_lines
  ADD COLUMN IF NOT EXISTS broiler integer
    GENERATED ALWAYS AS (coalesce(chicks, round(eggs_set * hatch_pct / 100)::int)) STORED;

ALTER TABLE public.forecast_lines DROP CONSTRAINT IF EXISTS forecast_lines_shape;
ALTER TABLE public.forecast_lines ADD CONSTRAINT forecast_lines_shape
  CHECK ((chicks IS NOT NULL AND eggs_set IS NULL AND hatch_pct IS NULL)
      OR (chicks IS NULL AND eggs_set IS NOT NULL AND hatch_pct IS NOT NULL));

ALTER TABLE public.forecast_lines ADD COLUMN IF NOT EXISTS id bigserial;
ALTER TABLE public.forecast_lines DROP CONSTRAINT IF EXISTS forecast_lines_pkey;
ALTER TABLE public.forecast_lines ADD CONSTRAINT forecast_lines_pkey PRIMARY KEY (id);
CREATE INDEX IF NOT EXISTS forecast_lines_forecast_idx ON public.forecast_lines (forecast_id, id);


-- ── v_forecast_daily (same columns, so supply_daily is unchanged) ──────────

CREATE OR REPLACE VIEW public.v_forecast_daily
WITH (security_invoker = on) AS
SELECT f.hatchery_name,
       h.hatchery_type,
       f.set_date,
       f.set_date + 21                         AS hatch_date,
       f.no_set,
       coalesce(t.broiler, 0)::int             AS broiler_chicks,
       0::int                                  AS ps_chicks,
       coalesce(t.by_breed, '{}'::jsonb)       AS broiler_by_breed,
       f.late_entry,
       f.updated_at
FROM public.forecasts f
JOIN public.hatcheries h ON h.name = f.hatchery_name
LEFT JOIN LATERAL (
  SELECT sum(b.broiler)                        AS broiler,
         jsonb_object_agg(b.breed, b.broiler)  AS by_breed
  FROM (SELECT fl.breed, sum(fl.broiler)::int AS broiler
        FROM public.forecast_lines fl
        WHERE fl.forecast_id = f.id
        GROUP BY fl.breed) b
) t ON true;

DROP FUNCTION IF EXISTS public.forecast_line_split(integer, numeric, numeric, text);
ALTER TABLE public.forecast_lines DROP COLUMN IF EXISTS byproduct_pct;


-- ── _booking_build: new sex values and the customer-type pair ─────────────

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


-- ── upsert_forecast: two line shapes, duplicate breeds, egg_age ───────────

-- p_lines, broiler hatchery: [{"breed":"ROSS","eggs_set":40000,"hatch_pct":85,"egg_age":"3–7 days"}, ...]
-- p_lines, GP hatchery:      [{"breed":"COBB","chicks":12000,"egg_age":"Week 30–32"}, ...]
-- egg_age is optional. A breed may appear on several lines. Returns the forecast id.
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
  bad       text;
  v_eggs    numeric;
  v_hatch   numeric;
  v_chicks  numeric;
  v_name    text := coalesce(nullif(btrim(p_entered_by_name), ''), public._booking_actor_name());
  v_id      bigint;
  v_broiler integer;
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
      IF jsonb_typeof(l) <> 'object' THEN
        RAISE EXCEPTION 'Each forecast line must be a JSON object';
      END IF;
      SELECT string_agg(k, ', ') INTO bad
      FROM jsonb_object_keys(l) AS k
      WHERE k NOT IN ('breed', 'eggs_set', 'hatch_pct', 'chicks', 'egg_age');
      IF bad IS NOT NULL THEN
        RAISE EXCEPTION 'Unknown forecast line field(s): %', bad;
      END IF;
      IF NOT EXISTS (SELECT 1 FROM public.breeds WHERE code = l ->> 'breed' AND active) THEN
        RAISE EXCEPTION 'Unknown breed in forecast: %', coalesce(l ->> 'breed', 'none');
      END IF;
      IF coalesce(jsonb_typeof(l -> 'egg_age'), 'null') NOT IN ('null', 'string') THEN
        RAISE EXCEPTION 'Egg age must be text, e.g. 3–7 days';
      END IF;

      v_eggs   := CASE WHEN jsonb_typeof(l -> 'eggs_set')  = 'number' THEN (l ->> 'eggs_set')::numeric END;
      v_hatch  := CASE WHEN jsonb_typeof(l -> 'hatch_pct') = 'number' THEN (l ->> 'hatch_pct')::numeric END;
      v_chicks := CASE WHEN jsonb_typeof(l -> 'chicks')    = 'number' THEN (l ->> 'chicks')::numeric END;

      IF h.hatchery_type = 'gp' THEN
        IF coalesce(jsonb_typeof(l -> 'eggs_set'), 'null') <> 'null'
           OR coalesce(jsonb_typeof(l -> 'hatch_pct'), 'null') <> 'null' THEN
          RAISE EXCEPTION '% is a GP hatchery: enter expected chicks only, not eggs set or hatch %%', h.name;
        END IF;
        IF v_chicks IS NULL OR v_chicks < 0 OR v_chicks <> trunc(v_chicks) THEN
          RAISE EXCEPTION 'Expected chicks must be a whole number of 0 or more';
        END IF;
      ELSE
        IF coalesce(jsonb_typeof(l -> 'chicks'), 'null') <> 'null' THEN
          RAISE EXCEPTION 'Expected chicks applies only to the GP hatchery: % enters eggs set and hatch %%', h.name;
        END IF;
        IF v_eggs IS NULL OR v_eggs < 0 OR v_eggs <> trunc(v_eggs) THEN
          RAISE EXCEPTION 'Eggs set must be a whole number of 0 or more';
        END IF;
        IF v_hatch IS NULL OR v_hatch NOT BETWEEN 0 AND 100 THEN
          RAISE EXCEPTION 'Hatch %% must be between 0 and 100';
        END IF;
      END IF;
    END LOOP;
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
    INSERT INTO public.forecast_lines (forecast_id, breed, eggs_set, hatch_pct, chicks, egg_age)
    SELECT v_id, e ->> 'breed',
           (e ->> 'eggs_set')::numeric::int, (e ->> 'hatch_pct')::numeric,
           (e ->> 'chicks')::numeric::int, nullif(btrim(e ->> 'egg_age'), '')
    FROM jsonb_array_elements(p_lines) WITH ORDINALITY AS x(e, o)
    ORDER BY o;
  END IF;

  SELECT coalesce(sum(broiler), 0) INTO v_broiler
  FROM public.forecast_lines WHERE forecast_id = v_id;

  INSERT INTO public.forecast_revisions (forecast_id, by_user, by_name, lead, broiler, ps, no_set)
  VALUES (v_id, auth.uid(), v_name, p_set_date - public.today_myt(), v_broiler, 0, coalesce(p_no_set, false));

  RETURN v_id;
END;
$$;

COMMIT;


-- ── VERIFY ────────────────────────────────────────────────────────────────
-- SELECT pg_get_constraintdef(oid) FROM pg_constraint
-- WHERE conrelid = 'public.bookings'::regclass AND conname = 'bookings_sex_check';
--   -- CHECK (sex IN ('Sexing','No Sexing','Prefer Sexing') AND (sex = 'Prefer Sexing') = (cust_type = 'Contract farm'))
-- SELECT cust_type, sex, count(*) FROM public.bookings GROUP BY 1, 2;          -- no Mixed / Male / Female
-- SELECT column_name FROM information_schema.columns
-- WHERE table_schema = 'public' AND table_name = 'forecast_lines' ORDER BY ordinal_position;
--   -- forecast_id, breed, eggs_set, hatch_pct, chicks, egg_age, broiler, id   (no byproduct_pct)
-- SELECT f.hatchery_name, f.set_date, fl.* FROM public.forecast_lines fl
-- JOIN public.forecasts f ON f.id = fl.forecast_id ORDER BY f.set_date, fl.id;
--   -- Kluang 50000 × 84% → broiler 42000; any Kota line has chicks set and eggs_set/hatch_pct NULL
-- SELECT hatchery_name, set_date, broiler_chicks, ps_chicks, broiler_by_breed FROM public.v_forecast_daily;
-- SELECT to_regprocedure('public.forecast_line_split(integer,numeric,numeric,text)');  -- NULL
-- The full suite: db/tests/2026-11-10_booking_phase1_tests.sql


-- ── DOWN ──────────────────────────────────────────────────────────────────
-- Lossy: Sexing maps back to Male, a Kota line comes back as chicks × 100% ×
-- 100% (same supply), and duplicate breed lines on one date are merged into
-- one line with the same broiler total.
--
-- BEGIN;
-- ALTER TABLE public.bookings DROP CONSTRAINT IF EXISTS bookings_sex_check;
-- UPDATE public.bookings SET sex = CASE sex WHEN 'Sexing' THEN 'Male' ELSE 'Mixed (as hatched)' END;
-- UPDATE public.bookings
-- SET change_request = jsonb_set(change_request, '{data,sex}',
--       to_jsonb(CASE change_request #>> '{data,sex}' WHEN 'Sexing' THEN 'Male' ELSE 'Mixed (as hatched)' END))
-- WHERE change_request ? 'data';
-- ALTER TABLE public.bookings ADD CONSTRAINT bookings_sex_check
--   CHECK (sex IN ('Mixed (as hatched)', 'Male', 'Female'));
--
-- ALTER TABLE public.forecast_lines
--   ADD COLUMN byproduct_pct numeric(5,2) NOT NULL DEFAULT 0 CHECK (byproduct_pct BETWEEN 0 AND 100);
-- ALTER TABLE public.forecast_lines DROP CONSTRAINT forecast_lines_shape;
-- UPDATE public.forecast_lines
-- SET eggs_set = chicks, hatch_pct = 100, byproduct_pct = 100, chicks = NULL
-- WHERE chicks IS NOT NULL;
-- WITH m AS (
--   SELECT forecast_id, breed, min(id) AS keep, sum(eggs_set) AS eggs, sum(broiler) AS br
--   FROM public.forecast_lines GROUP BY forecast_id, breed HAVING count(*) > 1)
-- UPDATE public.forecast_lines fl
-- SET eggs_set = m.eggs, hatch_pct = coalesce(round(m.br * 100.0 / nullif(m.eggs, 0), 2), 0)
-- FROM m WHERE fl.id = m.keep;
-- DELETE FROM public.forecast_lines fl
-- WHERE EXISTS (SELECT 1 FROM public.forecast_lines k
--               WHERE k.forecast_id = fl.forecast_id AND k.breed = fl.breed AND k.id < fl.id);
--
-- Then re-run, from file 04: forecast_line_split (with its GRANT/REVOKE lines),
-- _booking_build and upsert_forecast; from file 05: CREATE OR REPLACE VIEW
-- public.v_forecast_daily. Then:
--
-- ALTER TABLE public.forecast_lines DROP CONSTRAINT forecast_lines_pkey;
-- DROP INDEX IF EXISTS public.forecast_lines_forecast_idx;
-- ALTER TABLE public.forecast_lines
--   DROP COLUMN broiler, DROP COLUMN chicks, DROP COLUMN egg_age, DROP COLUMN id,
--   ALTER COLUMN eggs_set SET NOT NULL, ALTER COLUMN hatch_pct SET NOT NULL;
-- ALTER TABLE public.forecast_lines ADD CONSTRAINT forecast_lines_pkey PRIMARY KEY (forecast_id, breed);
-- COMMIT;
