-- ══════════════════════════════════════════════════════════════════════════
-- 2026-11-10 — DOC Booking 3/5: hatchery production forecasts and reminders
--
-- STATUS: NOT YET APPLIED — needs file 01. Apply files 01 → 05 in order.
--
-- Why
--   Each hatchery says, per egg set date, how many eggs it will set by breed
--   and at what hatch %. Hatch date = set date + 21, and those forecast chicks
--   replace the hatchery's nominal capacity as the supply bookings are
--   checked against. Kota (hatchery_type 'gp') also gives a by-product %:
--   only that share is broiler supply, the rest are PS chicks.
--
--   One forecasts row per (hatchery, set date). Saving again replaces its
--   lines but appends a forecast_revisions row, so Planning can see how a
--   forecast moved as the set date approached (the "stale" status depends on
--   the lead of the last revision).
--
--   late_entry is fixed on the first save: a forecast first entered less than
--   7 days before its set date stays tagged late even after later edits.
--
--   forecast_reminders logs every reminder, manual or automatic, so the
--   automatic job can skip a hatchery already reminded today and the owner
--   card can show "Last reminded".
-- ══════════════════════════════════════════════════════════════════════════


-- ── UP ────────────────────────────────────────────────────────────────────

BEGIN;

CREATE TABLE IF NOT EXISTS public.forecasts (
  id              bigserial PRIMARY KEY,
  hatchery_name   text NOT NULL REFERENCES public.hatcheries(name) ON UPDATE CASCADE,
  set_date        date NOT NULL,
  no_set          boolean NOT NULL DEFAULT false,
  note            text,
  entered_by_name text NOT NULL,
  entered_by      uuid NOT NULL,
  late_entry      boolean NOT NULL DEFAULT false,
  created_at      timestamptz NOT NULL DEFAULT now(),
  updated_at      timestamptz NOT NULL DEFAULT now(),
  CONSTRAINT forecasts_hatchery_set_date_key UNIQUE (hatchery_name, set_date)
);

CREATE INDEX IF NOT EXISTS forecasts_set_date_idx ON public.forecasts (set_date);

CREATE TABLE IF NOT EXISTS public.forecast_lines (
  forecast_id   bigint NOT NULL REFERENCES public.forecasts(id) ON DELETE CASCADE,
  breed         text NOT NULL REFERENCES public.breeds(code) ON UPDATE CASCADE,
  eggs_set      integer NOT NULL CHECK (eggs_set >= 0),
  hatch_pct     numeric(5,2) NOT NULL CHECK (hatch_pct BETWEEN 0 AND 100),
  byproduct_pct numeric(5,2) NOT NULL DEFAULT 0 CHECK (byproduct_pct BETWEEN 0 AND 100),
  PRIMARY KEY (forecast_id, breed)
);

CREATE TABLE IF NOT EXISTS public.forecast_revisions (
  id          bigserial PRIMARY KEY,
  forecast_id bigint NOT NULL REFERENCES public.forecasts(id) ON DELETE CASCADE,
  at          timestamptz NOT NULL DEFAULT now(),
  by_user     uuid,
  by_name     text,
  lead        smallint NOT NULL,     -- set_date − today (MYT) at the time of saving
  broiler     integer NOT NULL,
  ps          integer NOT NULL,
  no_set      boolean NOT NULL
);

CREATE INDEX IF NOT EXISTS forecast_revisions_forecast_idx
  ON public.forecast_revisions (forecast_id, at);

CREATE TABLE IF NOT EXISTS public.forecast_reminders (
  id                bigserial PRIMARY KEY,
  hatchery_name     text NOT NULL REFERENCES public.hatcheries(name) ON UPDATE CASCADE,
  at                timestamptz NOT NULL DEFAULT now(),
  channel           text NOT NULL,          -- email / whatsapp
  outstanding_count integer,
  auto              boolean NOT NULL DEFAULT false,
  sent_by           uuid DEFAULT auth.uid()
);

CREATE INDEX IF NOT EXISTS forecast_reminders_hatchery_idx
  ON public.forecast_reminders (hatchery_name, at);

-- Closed until file 05 adds policies.
ALTER TABLE public.forecasts          ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.forecast_lines     ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.forecast_revisions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.forecast_reminders ENABLE ROW LEVEL SECURITY;

COMMIT;


-- ── VERIFY ────────────────────────────────────────────────────────────────
-- SELECT table_name FROM information_schema.tables
-- WHERE table_schema='public'
--   AND table_name IN ('forecasts','forecast_lines','forecast_revisions','forecast_reminders');  -- 4 rows


-- ── DOWN ──────────────────────────────────────────────────────────────────
-- Deletes every forecast, its revision history and the reminder log. Run the
-- DOWN blocks of files 05 and 04 first.
--
-- BEGIN;
-- DROP TABLE IF EXISTS public.forecast_reminders;
-- DROP TABLE IF EXISTS public.forecast_revisions;
-- DROP TABLE IF EXISTS public.forecast_lines;
-- DROP TABLE IF EXISTS public.forecasts;
-- COMMIT;
