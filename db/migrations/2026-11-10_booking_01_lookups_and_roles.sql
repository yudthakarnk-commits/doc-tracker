-- ══════════════════════════════════════════════════════════════════════════
-- 2026-11-10 — DOC Booking 1/5: lookups (breeds, hatcheries), booking roles
--              on profiles, hatchery contacts and app settings
--
-- STATUS: NOT YET APPLIED — staging first (docs/doc-booking-staging.md).
--         Apply files 01 → 05 in order.
--
-- Why
--   DOC Booking needs a hatchery list it can attach capacity to, and a breed
--   list it can validate against. Neither exists as a table today: hatchery is
--   a plain text name everywhere (doc_records.hatchery, AppConfig.hatcheries,
--   HATCH in hatchery-os.html), and breed is a short code in DOC Tracker
--   (ROSS) but a full name in HatcheryOS (Ross 308).
--
--   hatcheries is therefore keyed by that same name, so every existing text
--   column already "points" at it and nothing needs translating. External is
--   not seeded: it is an order source in DOC Tracker, not a hatchery that
--   produces chicks or holds capacity.
--
--   breeds is keyed by DOC Tracker's short code, with the HatcheryOS name as
--   the label. It is the table form of toDocBreed() / fromDocBreed().
--
-- Roles
--   profiles already carries role ('admin' / 'user'). Booking roles are a
--   separate array because one person can hold several (planner + approver is
--   a real case) and because they mean nothing to DOC Tracker. A profiles.role
--   of 'admin' grants every booking permission, so existing admins need no
--   setup.
--
--   The guard trigger matters: if users can update their own profiles row
--   (likely, for name/email), they could otherwise grant themselves
--   booking_roles = '{admin}'. Only a booking admin, or the SQL editor /
--   service role (no auth.uid()), can change booking_roles or hatchery_name.
--
-- nominal_daily_capacity
--   Seeded as 0 for every hatchery. It is a placeholder that an admin edits
--   from the app; until then supply falls back to forecasts only.
-- ══════════════════════════════════════════════════════════════════════════


-- ── UP ────────────────────────────────────────────────────────────────────

BEGIN;

CREATE TABLE IF NOT EXISTS public.breeds (
  code   text PRIMARY KEY,               -- DOC Tracker code, e.g. ROSS
  name   text NOT NULL,                  -- HatcheryOS name, e.g. Ross 308
  active boolean NOT NULL DEFAULT true
);

INSERT INTO public.breeds (code, name) VALUES
  ('ROSS',   'Ross 308'),
  ('COBB',   'Cobb 500'),
  ('ARBOR',  'Arbor Acres Plus'),
  ('INDIAN', 'Indian River')
ON CONFLICT (code) DO NOTHING;

CREATE TABLE IF NOT EXISTS public.hatcheries (
  name                   text PRIMARY KEY,
  hatchery_type          text NOT NULL DEFAULT 'broiler'
                         CHECK (hatchery_type IN ('broiler', 'gp')),
  nominal_daily_capacity integer NOT NULL DEFAULT 0
                         CHECK (nominal_daily_capacity >= 0),
  active                 boolean NOT NULL DEFAULT true,
  sort_order             integer
);

-- Kota is the GP hatchery: PS chicks are its product, broiler chicks only a
-- by-product, so its standard broiler capacity is 0.
INSERT INTO public.hatcheries (name, hatchery_type, nominal_daily_capacity, sort_order) VALUES
  ('Chengkau',  'broiler', 0, 1),
  ('Kluang',    'broiler', 0, 2),
  ('K.Kangsar', 'broiler', 0, 3),
  ('Sg. Sayong','broiler', 0, 4),
  ('Kota',      'gp',      0, 5)
ON CONFLICT (name) DO NOTHING;

ALTER TABLE public.profiles
  ADD COLUMN IF NOT EXISTS booking_roles text[] NOT NULL DEFAULT '{}',
  ADD COLUMN IF NOT EXISTS hatchery_name text;

ALTER TABLE public.profiles DROP CONSTRAINT IF EXISTS profiles_booking_roles_check;
ALTER TABLE public.profiles ADD CONSTRAINT profiles_booking_roles_check
  CHECK (booking_roles <@ ARRAY['sales','planner','approver','hatchery','admin']::text[]);

-- ON UPDATE CASCADE because the key is a display name: renaming a hatchery
-- must carry its users, forecasts and bookings with it.
ALTER TABLE public.profiles DROP CONSTRAINT IF EXISTS profiles_hatchery_name_fkey;
ALTER TABLE public.profiles ADD CONSTRAINT profiles_hatchery_name_fkey
  FOREIGN KEY (hatchery_name) REFERENCES public.hatcheries(name)
  ON UPDATE CASCADE ON DELETE SET NULL;

CREATE TABLE IF NOT EXISTS public.hatchery_contacts (
  hatchery_name  text PRIMARY KEY
                 REFERENCES public.hatcheries(name) ON UPDATE CASCADE ON DELETE CASCADE,
  owner_name     text,
  owner_email    text,
  owner_whatsapp text,
  updated_at     timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.app_settings (
  key   text PRIMARY KEY,
  value jsonb
);

-- Global CC list for forecast reminders, e.g. ["planning@example.com"].
INSERT INTO public.app_settings (key, value) VALUES ('reminder_cc', '[]'::jsonb)
ON CONFLICT (key) DO NOTHING;

-- RLS is switched on here, with no policies yet, so the tables are closed
-- (Supabase grants anon/authenticated table access by default) until file 05
-- adds the read and write policies.
ALTER TABLE public.breeds            ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.hatcheries        ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.hatchery_contacts ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.app_settings      ENABLE ROW LEVEL SECURITY;


-- Role helpers. Security definer so RLS policies and RPCs can read the
-- caller's profile regardless of the profiles table's own policies.
CREATE OR REPLACE FUNCTION public.has_booking_role(r text)
RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT coalesce((
    SELECT p.role = 'admin'
        OR 'admin' = ANY (p.booking_roles)
        OR r = ANY (p.booking_roles)
    FROM public.profiles p
    WHERE p.id = auth.uid()
  ), false);
$$;

CREATE OR REPLACE FUNCTION public.own_hatchery()
RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT p.hatchery_name FROM public.profiles p WHERE p.id = auth.uid();
$$;

REVOKE ALL ON FUNCTION public.has_booking_role(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.own_hatchery()         FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.has_booking_role(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.own_hatchery()         TO authenticated;


CREATE OR REPLACE FUNCTION public.profiles_guard_booking_access()
RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  touched boolean;
BEGIN
  IF TG_OP = 'INSERT' THEN
    touched := NEW.booking_roles <> '{}' OR NEW.hatchery_name IS NOT NULL;
  ELSE
    touched := NEW.booking_roles IS DISTINCT FROM OLD.booking_roles
            OR NEW.hatchery_name IS DISTINCT FROM OLD.hatchery_name;
  END IF;

  -- No auth.uid() means the SQL editor, the service role or the auth
  -- signup trigger: those are trusted.
  IF touched AND auth.uid() IS NOT NULL AND NOT public.has_booking_role('admin') THEN
    RAISE EXCEPTION 'Only an admin can change booking roles or a hatchery'
      USING ERRCODE = 'insufficient_privilege';
  END IF;

  RETURN NEW;
END;
$$;

REVOKE ALL ON FUNCTION public.profiles_guard_booking_access() FROM PUBLIC, anon, authenticated;

DROP TRIGGER IF EXISTS profiles_guard_booking_access ON public.profiles;
CREATE TRIGGER profiles_guard_booking_access
  BEFORE INSERT OR UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.profiles_guard_booking_access();

COMMIT;


-- ── VERIFY ────────────────────────────────────────────────────────────────
-- SELECT code, name FROM public.breeds ORDER BY code;                -- 4 rows
-- SELECT name, hatchery_type, nominal_daily_capacity
-- FROM public.hatcheries ORDER BY sort_order;                         -- 5 rows, Kota = gp
-- SELECT column_name, data_type, column_default
-- FROM information_schema.columns
-- WHERE table_schema='public' AND table_name='profiles'
--   AND column_name IN ('booking_roles','hatchery_name');             -- 2 rows
-- SELECT value FROM public.app_settings WHERE key='reminder_cc';     -- []
--
-- Give someone booking roles (SQL editor, as postgres):
-- UPDATE public.profiles SET booking_roles = '{planner,approver}'
-- WHERE email = 'someone@example.com';


-- ── DOWN ──────────────────────────────────────────────────────────────────
-- Run only after the DOWN blocks of files 05, 04, 03 and 02, which depend on
-- these tables and helpers. Drops every booking role and hatchery assignment
-- along with the columns.
--
-- BEGIN;
-- DROP TRIGGER  IF EXISTS profiles_guard_booking_access ON public.profiles;
-- DROP FUNCTION IF EXISTS public.profiles_guard_booking_access();
-- DROP FUNCTION IF EXISTS public.own_hatchery();
-- DROP FUNCTION IF EXISTS public.has_booking_role(text);
-- ALTER TABLE public.profiles
--   DROP CONSTRAINT IF EXISTS profiles_hatchery_name_fkey,
--   DROP CONSTRAINT IF EXISTS profiles_booking_roles_check,
--   DROP COLUMN IF EXISTS hatchery_name,
--   DROP COLUMN IF EXISTS booking_roles;
-- DROP TABLE IF EXISTS public.app_settings;
-- DROP TABLE IF EXISTS public.hatchery_contacts;
-- DROP TABLE IF EXISTS public.hatcheries;
-- DROP TABLE IF EXISTS public.breeds;
-- COMMIT;
