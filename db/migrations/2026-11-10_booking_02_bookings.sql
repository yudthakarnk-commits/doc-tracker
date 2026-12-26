-- ══════════════════════════════════════════════════════════════════════════
-- 2026-11-10 — DOC Booking 2/5: bookings, allocations, log and sends
--
-- STATUS: NOT YET APPLIED — needs file 01. Apply files 01 → 05 in order.
--
-- Why
--   A booking is a sales rep's request for chicks on a delivery date. It is
--   held here, approved by Planning, and only later (a separate step) turned
--   into DOC Tracker orders, so nothing in this file touches doc_records or
--   doc_targets.
--
-- Farm, not farm_id
--   The farm is mirrored as text (farm_name / farm_code), the same way
--   egg_settings and doc_records carry customer_name / customer_code. The
--   customers table is not in this repo and its id type is unverified, so a
--   foreign key would be a guess. farm_code is null for a farm typed in by
--   hand that is not in the master yet.
--
-- Allocation lives in booking_allocations
--   Planning may split one booking across hatcheries, so there is no single
--   allocated-hatchery column on bookings. No rows = not allocated yet. The
--   approval RPC keeps the rows summing to qty.
--
-- Writes go through RPCs only
--   File 05 gives these tables SELECT policies and nothing else; every
--   insert/update comes from the security definer functions in file 04,
--   which re-check the booking window and the caller's role. That is what
--   stops a browser from bypassing the 28/23-day rules.
--
-- change_request
--   A late (23–27 days) edit or cancellation is parked here instead of being
--   applied: {type, data, fields, reason, lead, prev_status, at, by, by_name}.
--   Rejecting it restores prev_status and leaves every other column as it
--   was, which is why the requested values never touch the real columns
--   until approval.
-- ══════════════════════════════════════════════════════════════════════════


-- ── UP ────────────────────────────────────────────────────────────────────

BEGIN;

CREATE TABLE IF NOT EXISTS public.bookings (
  id              text PRIMARY KEY
                  CHECK (id ~ '^DOC-[0-9]{6}-[A-Z0-9]{4}$'),
  farm_name       text NOT NULL CHECK (btrim(farm_name) <> ''),
  farm_code       text,
  location        text,
  cust_type       text NOT NULL
                  CHECK (cust_type IN ('Customer', 'Contract farm', 'Own farm')),
  region          text NOT NULL
                  CHECK (region IN ('Northern', 'Central', 'Southern', 'East Coast', 'East Malaysia')),
  contact         text,
  phone           text NOT NULL CHECK (btrim(phone) <> ''),
  email           text,
  sales_rep       text NOT NULL CHECK (btrim(sales_rep) <> ''),
  po_ref          text,
  delivery_date   date NOT NULL,
  slot            text NOT NULL
                  CHECK (slot IN ('Morning (06:00–10:00)', 'Late morning (10:00–14:00)',
                                  'Afternoon (14:00–18:00)', 'Night (after 20:00)')),
  flex_before     smallint NOT NULL DEFAULT 1 CHECK (flex_before BETWEEN 0 AND 7),
  flex_after      smallint NOT NULL DEFAULT 2 CHECK (flex_after  BETWEEN 0 AND 7),
  houses          jsonb NOT NULL
                  CHECK (jsonb_typeof(houses) = 'array' AND jsonb_array_length(houses) > 0),
  qty             integer NOT NULL CHECK (qty > 0),
  tol_plus        numeric(4,1) NOT NULL DEFAULT 2 CHECK (tol_plus  BETWEEN 0 AND 20),
  tol_minus       numeric(4,1) NOT NULL DEFAULT 2 CHECK (tol_minus BETWEEN 0 AND 20),
  breed           text NOT NULL REFERENCES public.breeds(code) ON UPDATE CASCADE,
  sex             text NOT NULL CHECK (sex IN ('Mixed (as hatched)', 'Male', 'Female')),
  vaccines        text[] NOT NULL CHECK (cardinality(vaccines) > 0),
  note            text,
  late_reason     text,
  status          text NOT NULL DEFAULT 'pending'
                  CHECK (status IN ('pending', 'change_pending', 'approved', 'rejected', 'cancelled')),
  is_late         boolean NOT NULL DEFAULT false,
  lead_at_booking smallint NOT NULL,
  change_request  jsonb,
  created_by      uuid NOT NULL REFERENCES auth.users(id),
  created_at      timestamptz NOT NULL DEFAULT now(),
  approved_by     uuid REFERENCES auth.users(id),
  approved_at     timestamptz,
  CONSTRAINT bookings_late_needs_reason
    CHECK (NOT is_late OR coalesce(btrim(late_reason), '') <> ''),
  CONSTRAINT bookings_change_request_matches_status
    CHECK ((status = 'change_pending') = (change_request IS NOT NULL))
);

CREATE INDEX IF NOT EXISTS bookings_delivery_date_idx ON public.bookings (delivery_date);
CREATE INDEX IF NOT EXISTS bookings_status_idx        ON public.bookings (status);
CREATE INDEX IF NOT EXISTS bookings_created_by_idx    ON public.bookings (created_by);

CREATE TABLE IF NOT EXISTS public.booking_allocations (
  booking_id    text NOT NULL REFERENCES public.bookings(id) ON DELETE CASCADE,
  hatchery_name text NOT NULL REFERENCES public.hatcheries(name) ON UPDATE CASCADE,
  qty           integer NOT NULL CHECK (qty > 0),
  PRIMARY KEY (booking_id, hatchery_name)
);

CREATE INDEX IF NOT EXISTS booking_allocations_hatchery_idx
  ON public.booking_allocations (hatchery_name);

CREATE TABLE IF NOT EXISTS public.booking_log (
  id         bigserial PRIMARY KEY,
  booking_id text NOT NULL REFERENCES public.bookings(id) ON DELETE CASCADE,
  at         timestamptz NOT NULL DEFAULT now(),
  actor      uuid,
  actor_name text,
  text       text NOT NULL
);

CREATE INDEX IF NOT EXISTS booking_log_booking_idx ON public.booking_log (booking_id, at);

CREATE TABLE IF NOT EXISTS public.booking_sends (
  id         bigserial PRIMARY KEY,
  booking_id text NOT NULL REFERENCES public.bookings(id) ON DELETE CASCADE,
  at         timestamptz NOT NULL DEFAULT now(),
  channel    text NOT NULL,          -- email / whatsapp / copy
  actor      uuid
);

CREATE INDEX IF NOT EXISTS booking_sends_booking_idx ON public.booking_sends (booking_id, at);

-- Closed until file 05 adds SELECT policies; there are never write policies.
ALTER TABLE public.bookings            ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.booking_allocations ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.booking_log         ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.booking_sends       ENABLE ROW LEVEL SECURITY;

COMMIT;


-- ── VERIFY ────────────────────────────────────────────────────────────────
-- SELECT table_name FROM information_schema.tables
-- WHERE table_schema='public'
--   AND table_name IN ('bookings','booking_allocations','booking_log','booking_sends');  -- 4 rows
-- SELECT relname, relrowsecurity FROM pg_class
-- WHERE relname IN ('bookings','booking_allocations','booking_log','booking_sends');    -- all true


-- ── DOWN ──────────────────────────────────────────────────────────────────
-- Deletes every booking and its history. Run the DOWN blocks of files 05 and
-- 04 first (views and functions reference these tables).
--
-- BEGIN;
-- DROP TABLE IF EXISTS public.booking_sends;
-- DROP TABLE IF EXISTS public.booking_log;
-- DROP TABLE IF EXISTS public.booking_allocations;
-- DROP TABLE IF EXISTS public.bookings;
-- COMMIT;
