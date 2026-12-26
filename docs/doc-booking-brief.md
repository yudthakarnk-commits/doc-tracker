# DOC Booking — Build Brief for Claude Code

> How to use: put `doc-booking.html` (the prototype) in the repo at `/prototype/doc-booking.html`, the three images at `/assets/doc-booking/`, put this file at `/docs/doc-booking-brief.md`, then start Claude Code in the DOC Tracker repo and say:
> **“Read /docs/doc-booking-brief.md and /prototype/doc-booking.html, then do Phase 0 only and stop for my review.”**

---

## 1. Context

You are working in the repository of **DOC Tracker**, a live day-old-chick (DOC) production tracking system for CPF Malaysia’s hatcheries. It runs on **Supabase (Postgres, Auth, Realtime, Edge Functions) + GitHub Pages**. HatcheryOS shares the same infrastructure. There is no IT team; one person maintains everything, so prefer simple, well-documented solutions over clever ones.

**Goal:** build **DOC Booking**, a module where sales reps book day-old chicks for broiler farms, Planning approves and allocates hatcheries, and hatcheries enter production forecasts that become the capacity for bookings. It must read and write the same data as DOC Tracker.

**Reference prototype:** `/prototype/doc-booking.html` is a working single-file prototype (vanilla JS, Chart.js 4.4.1 UMD). It defines the **UI, wording, and behaviour** to keep. Its data layer (`dbSet`, `persist*`, `connectDb`, `onSnapshot`, `localStorage`, `window.claude.use`) and its demo features (role switcher, "Demo mode", sample-data seeding, mock `FARMS` / `HATCHERIES` / `DEFAULT_CONTACTS`) must be **replaced**, not copied.

**Language:** all UI text in English, as in the prototype.

**Time zone:** Asia/Kuala_Lumpur for every date calculation. Never derive "today" from UTC.

---

## 2. Working rules for you (Claude Code)

1. Work in phases (section 9). **Stop at the end of each phase**, summarise what changed, and wait for approval.
2. **Never alter or drop existing DOC Tracker tables or columns destructively.** Add new tables, add nullable columns, or create views. Every schema change goes in a numbered migration file following the repo’s existing convention in `/db` (check how current migrations are named and applied), with a down/rollback note.
3. Build and test against a **staging Supabase project** first. Ask for its URL if it isn’t configured.
4. Only the anon key goes in frontend code. The service-role key lives only in Edge Function secrets.
5. **Business rules are enforced in the database** (functions + RLS), not only in the UI. The UI may pre-check for a good experience, but a user editing requests in the browser must not be able to bypass a rule.
6. When something in this brief conflicts with what you find in the repo, stop and ask rather than guess.

---

## 3. Business rules (authoritative)

### 3.1 Booking window
`lead_days = delivery_date − today_MYT` (whole days).

| lead_days | Window code | Behaviour |
|---|---|---|
| ≥ 28 | `open` | New booking / change / cancel allowed. Goes to Planning for standard confirmation. |
| 23–27 | `late` | Allowed **only as a request** with a mandatory reason. Needs an **authorised approver**. |
| 0–22 | `closed` | No new bookings, changes, or cancellations through the system. |
| < 0 | `past` | Read-only. |

Boundary example that must pass in tests: delivery **2026-11-27** → standard deadline **2026-10-30** (28 days); **2026-10-31 to 2026-11-04** is the late window (27–23 days); from **2026-11-05** (22 days) it is closed.

For a change request, the effective lead time is the **smaller** of (lead to the current delivery date, lead to the requested new delivery date). If either is `closed`, reject.

### 3.2 Booking content
- Farm: chosen from the existing farm/customer master **or** typed as a new farm (`farm_id` null, `farm_name` filled).
- **Customer type** (required): `Customer`, `Contract farm`, `Own farm`. Prefill from the farm master when an existing farm is chosen.
- Farm location (free text) and **region** (required): `Northern`, `Central`, `Southern`, `East Coast`, `East Malaysia`. The frontend auto-detects region from the location using the keyword list in the prototype (`REGIONS`, `regionOf()`; longest keyword wins, word-boundary match for Latin text). If detection fails the user picks it. A manual choice is never overwritten by detection.
- Contact person, phone (required), email (validated if given), sales rep (required), PO / customer reference (optional).
- Delivery date, delivery time slot (`Morning (06:00–10:00)`, `Late morning (10:00–14:00)`, `Afternoon (14:00–18:00)`, `Night (after 20:00)`).
- Flexibility if the date is full: shift up to N days earlier and M days later (0–7 each).
- Houses: list of `{name, birds}`; quantity = sum of birds. Accepted variance `+x% / −y%` (0–20). Accepted range = `round(qty × (1 − y/100))` to `round(qty × (1 + x/100))`.
- Breed (`Ross 308`, `Cobb 500`, `Arbor Acres Plus`, `Indian River`; make this a lookup table), sex (`Mixed (as hatched)`, `Male`, `Female`).
- Hatchery vaccines (at least one). For an existing farm, prefill from that farm’s **most recent vaccine programme in DOC Tracker** and offer “Use same programme”.
- Notes; late-window reason (required when window is `late`).
- **No** preferred-hatchery field and **no** chick-grade field (both deliberately removed). Hatchery is set by Planning at approval (`alloc_hatchery_id`).

Derived values to show and store/compute: egg set date = delivery − 21 days; set week and hatch week use the **company week convention** below (rule: eggs set in week N hatch in week N+3).

**Company week convention:** weeks run **Sunday to Saturday** and take the ISO week number of their Monday (`week_start = d − dow(d)`, `week_no = iso_week(week_start + 1)`). Example: Sun 06/12/2026 – Sat 12/12/2026 is week 50; Sun 15/11/2026 – Sat 21/11/2026 is week 47. Use this everywhere (calendar grid starts on Sunday, weekly summaries, chart weekly buckets, reports, exports). Implement it once as a SQL function and once as a JS helper.

Booking reference format: `DOC-YYMMDD-XXXX` (delivery date + 4 random uppercase alphanumerics), unique.

### 3.3 Statuses and flows
Statuses: `pending`, `change_pending`, `approved`, `rejected`, `cancelled`. Flag `is_late` = created in the late window.

- **Submit (open):** status `pending`.
- **Submit (late):** status `pending`, `is_late = true`, reason stored; only an authorised approver can approve it.
- **Edit while open:** apply changes immediately, status back to `pending` (re-confirmation), log the changed fields.
- **Edit while late:** store a change request (`type = edit`, requested values, changed fields, reason, effective lead, previous status); status `change_pending`. Approve → apply values, status `approved`. Reject → restore previous status, keep original values.
- **Cancel while open:** status `cancelled` with reason. **Cancel while late:** change request `type = cancel`; approve → `cancelled`; reject → previous status.
- **Approve (standard):** Planning (role `planner` or `approver`) sets `alloc_hatchery_id`, optional note → `approved`. **Approve (late or any change request with effective lead < 28):** role `approver` only.
- **Reject:** note required.
- Every action writes a row to `booking_log` (at, actor, text). Fields that can change are listed in the prototype’s `FIELD_LABEL`.

### 3.4 Capacity
- Hatcheries: 4 broiler hatcheries (Chengkau, Kluang, K.Kangsar, Sg. Sayong) and **Kota**, a grandparent (GP) hatchery that produces **PS chicks for PS farms**, with **broiler chicks as a by-product**. Kota’s output is uncertain.
- Broiler supply for a delivery date D and hatchery H = the forecast for H with set date D − 21 if one exists (broiler chicks; for Kota only the by-product), otherwise H’s **nominal daily capacity** (Kota’s nominal is 0). Source label per day: `Forecast` (all hatcheries forecast), `Partly forecast`, `Standard capacity`.
- Booked quantity on D = sum of `qty` for bookings in `pending`, `change_pending`, `approved` on D (by allocated hatchery when filtering by hatchery).
- Warnings (not hard blocks): booked > supply for the day; booked for a breed > forecast for that breed. When the date is over capacity, suggest alternative dates within the booking’s flexibility that have room and are not `closed`.

### 3.5 Production forecast
- Each hatchery enters, per **egg set date**: either “No egg setting on this date”, or one or more lines `{breed, eggs_set, hatch_pct}`; Kota lines also have `byproduct_pct`.
- Chicks per line = `round(eggs_set × hatch_pct / 100)`. Broiler hatcheries: all chicks are broiler. Kota: by-product = `round(chicks × byproduct_pct / 100)`, PS = chicks − by-product. Only by-product counts as booking capacity. PS chicks are shown only in the trend chart when “Include Kota PS chicks” is ticked, and **not** in the weekly summary totals.
- Entry window: opens 28 days before set date; **due 7 days before set date**. Entry after the deadline is allowed but tagged `late_entry`.
- Cell status for (hatchery, set date), with `lead = set_date − today_MYT`:
  - entered: `ok`, or `stale` if 7 ≤ lead ≤ 14 and the last revision was saved at a lead ≥ current lead + 7
  - not entered: lead > 28 `early`; 15–28 `due`; 8–14 `soon`; 7 `last`; 0–6 `overdue`
- Outstanding = `due`, `soon`, `last`, `overdue`, `stale`. Urgent = `soon`, `last`, `overdue`.
- Every save appends a revision `{at, by, lead, broiler, ps, no_set}` (keep history; the prototype keeps 12, the database can keep all).
- On save, warn if bookings allocated to that hatchery on the hatch date exceed the new forecast.

### 3.6 Pre-setting report
One report per **delivery week** (Sun–Sat), issued on the **Monday before its egg set week** (report date = delivery week start − 27 days). Example: delivery week 50 (06–12/12/2026) → set week 47 (15–21/11/2026) → report on Mon 09/11/2026. Default view = the report whose report date is the most recent Monday on or before today; previous/next week navigation.

Content (as in the prototype’s `renderReport()`):
1. Header cards: delivery week, set week, report date, total demand vs supply with balance and confirmed quantity, forecast completeness (hatchery-days entered / 35), and a stage badge (preliminary / report day / final check / setting started).
2. **Suggested production adjustments:** per day, if supply < demand → “short N chicks → set about M more eggs on <set date>” using that set date’s weighted forecast hatch % (fallback 84 %), rounded up to 100 eggs; if surplus > 10 % of supply → reduce setting or push sales; breed shortages only when every hatchery has a forecast for that day. List missing forecasts.
3. **Demand by customer type** per delivery day: Customer, Contract farm, Own farm (plus Unspecified if any), total demand with confirmed quantity, supply with source, balance; week totals.
4. **Hatchery production by breed** per day: each hatchery’s supply (forecast, or “std” nominal / “not entered”), breed sub-rows, allocated bookings; Kota shows by-product only.
5. **Breed balance** per day: demand, forecast supply, gap; plus standard capacity where no breed forecast exists.

Print-friendly layout (Print / PDF) and CSV export. Phase 3 addition: email this report as PDF/CSV to Planning automatically every Monday 07:00 MYT.

### 3.7 Planning board (main screen for Planning)
One screen per delivery week (Sun–Sat), free previous/next navigation, default = the week of the current pre-setting report (as in the prototype’s `renderPlanning()`):
- Controls: supply mode **Forecast only** (missing forecasts count as 0) or **+ standard capacity**; include/exclude Kota by-product; Report button opens the pre-setting report for that week.
- Six tiles: demand (by customer type), supply (and how much is standard capacity), balance with the worst short day, unallocated quantity and count, bookings waiting approval (late count), missing forecasts per hatchery for the set week.
- Daily table (7 rows): booking status per delivery day (`Open to dd/mm` = delivery − 28, `Standard closes today`, `Late requests to dd/mm` = delivery − 23, `Closed`), demand by customer type, demand with accepted min–max range (±%), supply per hatchery (forecast / std / no setting / not entered), total supply, balance; short days highlighted. Clicking a day expands the **farm × hatchery matrix** for that day.
- Matrix actions (Planning roles only): click an allocated cell or “Assign” to open the allocation dialog (available quantity per hatchery for that breed; one hatchery or a **split** across several; total must equal booking quantity or 0); **Move** a booking to another date within its flexibility (shows free capacity per date; only open/late dates; confirmed bookings must have their confirmation resent); tick pending standard bookings and **Approve and auto-allocate** (unallocated ones go to the hatchery with the most of that breed left). Late bookings are excluded from bulk approval.
- To-do list: short days with the extra eggs to set (weighted forecast hatch %) and a move candidate (lowest priority customer type first: Own farm, Contract farm, Customer) whose flexibility fits a day with free capacity; breed over-allocation per hatchery; missing forecasts with “Send reminders”; unallocated bookings; waiting approvals; confirmed bookings without a confirmation sent.

Data model: allocation is a list of parts `{hatchery, qty}` per booking (table `booking_allocations`), replacing the single `alloc_hatchery_id`; every allocation change is logged.

### 3.8 Reminders and confirmations
- Each hatchery has an owner (name, email, WhatsApp) plus a global CC list.
- **Daily automatic reminder** (07:00 MYT): for each hatchery with outstanding forecasts, email the owner with CC; one email per hatchery. Content and wording as in the prototype (`remindLines`, `REMIND_FOOT`). Log every send in `forecast_reminders`. Do not send twice for the same hatchery on the same day.
- **Booking confirmation:** on approval, email the customer (if an email exists) with the English template in the prototype (`confirmText`), CC the sales rep. Keep the manual buttons (copy text, email, WhatsApp `wa.me` link) and log every send in `booking_sends`.
- WhatsApp stays as a click-to-send link in this release.

---

## 4. Roles and access

Use Supabase Auth with the existing user setup if DOC Tracker already has one; otherwise add a `profiles` table.

| Role | Can |
|---|---|
| `sales` | Create bookings; edit/cancel/request changes on bookings they created (or all, if the business wants shared ownership — ask); read all bookings and capacity. |
| `planner` | Everything `sales` can read; approve/reject **standard** bookings and allocate hatcheries; send reminders; edit owner/CC contacts. |
| `approver` | Everything `planner` can, plus approve/reject **late** bookings and late change/cancel requests. |
| `hatchery` | Read capacity; create/edit forecasts **only for their own hatchery** (`profiles.hatchery_id`). |
| `admin` | Everything. |

The home page shows the task cards for the logged-in role (replace the prototype’s role switcher). A user with several roles gets a role picker.

---

## 5. Data model (draft — adapt to existing tables found in Phase 0)

```sql
-- lookups (reuse existing tables if DOC Tracker already has them)
create table if not exists breeds (code text primary key, name text not null, active boolean default true);
-- hatcheries: if a table exists, ADD columns instead
alter table hatcheries add column if not exists hatchery_type text check (hatchery_type in ('broiler','gp')) default 'broiler';
alter table hatcheries add column if not exists nominal_daily_capacity integer default 0;

create table profiles (
  user_id uuid primary key references auth.users on delete cascade,
  full_name text not null,
  roles text[] not null default '{sales}',          -- sales | planner | approver | hatchery | admin
  hatchery_id <same type as hatcheries.id> null
);

create table bookings (
  id text primary key,                                -- DOC-YYMMDD-XXXX
  farm_id <same type as farm master id> null,         -- null = new farm
  farm_name text not null,
  location text not null,
  cust_type text not null check (cust_type in ('Customer','Contract farm','Own farm')),
  region text not null check (region in ('Northern','Central','Southern','East Coast','East Malaysia')),
  contact text, phone text not null, email text, sales_rep text not null, po_ref text,
  delivery_date date not null,
  slot text not null,
  flex_before smallint not null default 1 check (flex_before between 0 and 7),
  flex_after  smallint not null default 2 check (flex_after between 0 and 7),
  houses jsonb not null,                              -- [{name, birds}]
  qty integer not null check (qty > 0),
  tol_plus numeric(4,1) not null default 2, tol_minus numeric(4,1) not null default 2,
  breed text not null references breeds(code),
  sex text not null,
  vaccines text[] not null check (cardinality(vaccines) > 0),
  note text,
  late_reason text,
  status text not null check (status in ('pending','change_pending','approved','rejected','cancelled')),
  is_late boolean not null default false,
  lead_at_booking smallint not null,
  alloc_hatchery_id <hatchery id type> null,           -- superseded by booking_allocations (see 3.7); keep only if needed for DOC Tracker
  change_request jsonb null,                          -- {type, data, fields, reason, lead, prev_status, at, by}
  created_by uuid not null references auth.users,
  created_at timestamptz not null default now(),
  approved_by uuid null, approved_at timestamptz null
);
create index on bookings (delivery_date);
create index on bookings (status);

create table booking_allocations (booking_id text references bookings on delete cascade, hatchery_id <hatchery id type>, qty integer not null check (qty > 0), primary key (booking_id, hatchery_id));
create table booking_log  (id bigserial primary key, booking_id text references bookings on delete cascade, at timestamptz default now(), actor uuid, actor_name text, text text not null);
create table booking_sends(id bigserial primary key, booking_id text references bookings on delete cascade, at timestamptz default now(), channel text not null, actor uuid);

create table forecasts (
  id bigserial primary key,
  hatchery_id <hatchery id type> not null,
  set_date date not null,
  no_set boolean not null default false,
  note text, entered_by_name text not null, entered_by uuid not null,
  late_entry boolean not null default false,
  updated_at timestamptz not null default now(),
  unique (hatchery_id, set_date)
);
create table forecast_lines (
  forecast_id bigint references forecasts on delete cascade,
  breed text references breeds(code),
  eggs_set integer not null check (eggs_set >= 0),
  hatch_pct numeric(5,2) not null check (hatch_pct between 0 and 100),
  byproduct_pct numeric(5,2) not null default 0 check (byproduct_pct between 0 and 100),
  primary key (forecast_id, breed)
);
create table forecast_revisions (id bigserial primary key, forecast_id bigint references forecasts on delete cascade, at timestamptz default now(), by_name text, lead smallint, broiler integer, ps integer, no_set boolean);

create table hatchery_contacts (hatchery_id <id type> primary key, owner_name text, owner_email text, owner_whatsapp text);
create table app_settings (key text primary key, value jsonb);     -- e.g. 'reminder_cc' → ["planning@…"]
create table forecast_reminders (id bigserial primary key, hatchery_id <id type>, at timestamptz default now(), channel text, outstanding_count int, auto boolean default false);
```

Views (security invoker) the frontend reads instead of recomputing:
- `v_forecast_daily` — per hatchery and set date: broiler chicks, PS chicks, by-breed broiler (jsonb), status code.
- `v_supply_daily` — per delivery date and hatchery: supply quantity and source (`forecast` / `nominal`).
- `v_booked_daily` — per delivery date, hatchery (allocated), breed, customer type: booked quantity.
- `v_presetting_report(delivery_week_start date)` (or an RPC) — returns the data for section 3.6.

---

## 6. Server-side functions (RPC, `security definer`, each re-checks role and window)

- `today_myt() returns date` and `booking_window(d date) returns text` (`open|late|closed|past`).
- `submit_booking(payload jsonb) returns text` — validates required fields, computes qty from houses, window, `is_late`, reference; inserts booking + log.
- `edit_booking(id text, payload jsonb, reason text)` — open → apply + `pending`; late → `change_request` + `change_pending`; closed → error.
- `cancel_booking(id text, reason text)` — open → `cancelled`; late → cancel request; closed → error.
- `decide_booking(id text, approve boolean, note text, alloc_hatchery_id …)` — enforces planner vs approver rule; reject requires note; applies or restores change requests; writes log; on approval enqueues the confirmation email.
- `upsert_forecast(hatchery_id, set_date, no_set, lines jsonb, note, entered_by_name)` — only that hatchery’s users (or planner/admin); sets `late_entry` on first save after the deadline; appends a revision.

RLS: `select` broadly for authenticated users as per section 4; **no direct `insert/update/delete`** on `bookings`, `forecasts`, `forecast_lines` from clients — writes go only through the RPCs above.

---

## 7. Automation

- Edge Function `send-forecast-reminders`: computes outstanding cells per hatchery (same rules as 3.5), sends one email per hatchery to owner + CC, writes `forecast_reminders` with `auto = true`, skips hatcheries already reminded today. Scheduled with `pg_cron` + `pg_net` at **07:00 Asia/Kuala_Lumpur** (= 23:00 UTC previous day).
- Edge Function `send-booking-confirmation`: called after approval (database webhook or from `decide_booking` via `pg_net`); sends the confirmation template; writes `booking_sends`.
- Email provider: **ask me** (options: Resend, an SMTP mailbox, or Microsoft 365). Store credentials only as Edge Function secrets.
- Manual “Send reminder” / “Remind all hatcheries” buttons stay; they call the same function for one/all hatcheries (manual sends are not subject to the once-a-day skip).

---

## 8. Frontend

- Repo layout: DOC Tracker is `index.html` and HatcheryOS is `hatchery-os.html`, both single-file pages at the repo root sharing Supabase, `manifest.json` and `sw.js`. Build DOC Booking the same way as **`doc-booking.html` at the root**, reuse the existing Supabase client/auth code, link it from the DOC Tracker and HatcheryOS navigation, and add the new page and `/assets/doc-booking/*` to the service worker cache list in `sw.js`. Read `CLAUDE.md` first and follow its conventions. The Flutter app (`flutter_app/`) is out of scope for this release.
- Follow the existing DOC Tracker frontend stack and deployment to GitHub Pages. If DOC Tracker is a single-page vanilla JS app, keep DOC Booking as a separate page in the same style; if it uses a framework, port the prototype’s views into it.
- Keep from the prototype: the views (Home, New booking, Bookings, Approvals, Planning board, Production forecast with its Enter forecast and Trend sub-tabs, Capacity calendar, Pre-setting report opened from the Planning board), the booking-window ruler, the step progress pills, the summary panel with “Still missing”, task cards, owner cards, the forecast grid and editor, the trend chart (daily / weekly / monthly; by hatch or set date; by hatchery or breed), the weekly summary (with booking rows split by customer type, a week selector / clickable week headings, and a daily detail per selected week showing each hatchery’s chicks by breed next to that day’s bookings by customer, type, breed, quantity, allocated hatchery and status), light/dark theme tokens, and all English wording.
- Replace: data layer → supabase-js + Realtime subscriptions on `bookings`, `forecasts`, `forecast_reminders`; mock farm list → farm master query with type-ahead; vaccine history → query of the farm’s latest programme; role switcher → logged-in roles; “Demo mode” → remove in production (a staging-only seed script is fine); CSV export → keep as a fallback.
- “Today” comes from `today_myt()` (or the browser date in Asia/Kuala_Lumpur), not UTC.

---

## 8b. Visual design (keep the prototype’s look)

- Brand: CPF green as the single primary colour (`--teal:#12704A`, dark mode `#5CC79A`), lime accent for the selected role (`#D6EC9A`), Inter font with IBM Plex Sans Thai as fallback, rounded cards (16px) with soft shadows, light green page background. Copy the CSS custom properties and the “v5 look” block from the prototype rather than re-inventing them.
- Header: farm landscape as full-width background with a green overlay (dark on the left for the logo and title, lighter in the middle), the chicks photo in the centre with a soft elliptical fade, the CPF logo top-left, role switcher and Demo mode on the right. Below 1050px wide, hide the chicks photo.
- Navigation: green line icons, active tab solid green with white text and a small pointer, red count badges.
- Planning board: big “Week N” title, pastel summary tiles with icons, demand column highlighted in light yellow, booking-status pills.
- **Images:** the prototype embeds them as base64. In the real app, use the files in `/assets/doc-booking/` instead (`cpf-logo.webp`, `header-farm.webp`, `header-chicks.webp`) and reference them by URL so the browser can cache them.
- Remove “Demo mode” from production; keep it only on staging.

## 9. Phases (stop after each)

**Phase 0 — Discovery (no code changes).** Report:
1. Frontend stack, folder structure, how pages are deployed, how auth and roles currently work.
2. Existing tables relevant to: farms/customers, hatcheries, breeds, vaccine history, DOC orders/deliveries — with columns and keys.
3. A proposed mapping from this brief’s data model onto those tables (what to reuse, what to add).
4. Where approved bookings should be written so DOC Tracker sees them (which table, which columns, how to avoid double counting with existing order entry).
5. Your answers/assumptions for the open questions in section 11.

**Phase 1 — Database.** Migrations for tables, views, functions, RLS; seed lookups (breeds, hatchery types, nominal capacities as placeholders). SQL tests (pgTAP or plain SQL scripts) covering: the 3.1 boundary dates; each status transition; planner blocked from approving a late request; hatchery user blocked from another hatchery’s forecast; direct table writes rejected.

**Phase 2 — Frontend.** Port the prototype views onto the real data with login and roles. Manual test checklist per role.

**Phase 3 — Automation.** Both Edge Functions, cron schedule, email templates, logging.

**Phase 4 — DOC Tracker link.** Approved bookings flow into DOC Tracker per the Phase 0 decision; reconcile with existing reports.

**Phase 5 — Pilot readiness.** Deploy to production, a short user guide per role (one page each), and a rollback plan.

---

## 10. Acceptance criteria

- Booking on 2026-10-30 for delivery 2026-11-27 is a standard booking; on 2026-10-31 it requires a reason and an authorised approver; on 2026-11-05 it is refused — by the database, even if the UI is bypassed.
- A planner cannot approve a late booking; an approver can.
- A late change request, when rejected, leaves the original booking exactly as it was.
- Capacity on the calendar equals forecast broiler chicks (Kota by-product only) where entered, nominal capacity where not, and updates live when a hatchery saves a forecast.
- The 07:00 MYT reminder emails each hatchery with outstanding forecasts once per day, with CC, and the owner card shows “Last reminded”.
- Approving a booking emails the customer confirmation and records the send.
- Approved bookings appear in DOC Tracker without manual re-entry.

---

## 11. Open questions (answer in Phase 0, ask me if unknown)

1. Who holds `approver` (late approvals) vs `planner` (standard approvals)? Can one person be both?
2. Can a sales rep edit any booking, or only their own?
3. Real nominal daily capacity per hatchery.
4. Hatchery owners and the CC list for reminders.
5. Email provider and sender address for reminders and customer confirmations.
6. Where DOC Tracker stores customer orders today, and whether bookings should create those orders on approval or only on delivery.
7. Should a booking ever be split across hatcheries at allocation? (Prototype: one hatchery per booking.)
8. Does the farm master already hold a customer type (Customer / Contract farm / Own farm)? If not, where should it come from?
9. Are the five regions and the town keyword list correct for the sales team?
