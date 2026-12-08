# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

APIIS Volunteer Management — a web app for ~100+ volunteers who supervise students' Zoom classes for the APIIS online training program (attendance/contribution scoring, weekly availability + coverage, CSV import, admin reports).

## Commands

```bash
npm run dev        # Vite dev server (http://localhost:5173)
npm run build      # tsc -b && vite build  → dist/  (type-check is part of the build)
npm run lint       # eslint .
npm run preview    # serve the production build
```

- **Always run `npm run build` AND `npm run lint` before considering a change done** — the build is the type-check, and `tsconfig.app.json` sets `noUnusedLocals`/`noUnusedParameters`, so an unused import or variable *fails the build*. When you delete the last use of an import, delete the import too.
- **There is no test framework or test suite.** Don't look for one or invent test commands.
- Requires `.env.local` with `VITE_SUPABASE_URL` and `VITE_SUPABASE_ANON_KEY` (Supabase → Settings → API). Server-side secrets (Resend) live in Supabase Vault, never in env.

## Architecture

**Stack:** Vite 8 · React 19 · TypeScript 6 · Tailwind CSS v4 · shadcn/ui (radix-nova, Radix + lucide) · React Router 7 · TanStack Query v5 · Supabase (Postgres + Auth + RLS) · sonner toasts. Static SPA — no server of our own.

**The single most important fact: authorization lives in the database, not in React.** The frontend is a thin client that calls `supabase-js` (table queries + `rpc(...)`). All access control and privileged mutations are enforced server-side by:
- **Row Level Security** policies on every table.
- **`SECURITY DEFINER` functions** (RPCs) gated by `is_admin()` / `is_super_admin()` for anything privileged (creating/deleting/importing users, role changes, the weekly reminder jobs, coverage claiming). UI role checks are for UX only; never assume they enforce anything.

**Roles (3 tiers):** `super_admin` > `admin` > `volunteer`. `is_admin()` returns true for both admin and super_admin. **Only super_admin** can change roles, import (students/volunteers), or delete students/volunteers (RLS `is_super_admin()` on `students` writes + the `admin_import_volunteer`/`admin_delete_volunteer` RPCs). Admins do day-to-day work (assignments, attendance, reports/export). `itsupport@apiis.org` is the super_admin and is protected from deletion/demotion. Clearing **all** volunteer → group assignments (before re-importing a roster) is deliberately **not** in the app (button + `admin_clear_assignments` RPC removed in `20261208100000` as too dangerous) — do it in the SQL Editor with `truncate table public.assignments;`.

**Data flow:** TanStack Query hooks in `src/hooks/` (`use-groups`, `use-attendance`, `use-assignments`, `use-scheduling`) wrap all Supabase calls and own the query keys / invalidation. Auth/session/profile lives in `src/lib/auth.tsx` (`useAuth`, `roleHome(role)`); route protection in `src/components/protected-route.tsx` + `require-role.tsx`.

**Domain model:** Class → Group → Student.
- The `cohorts` table *is* the "Class" layer (UI says "Class", DB says cohort). Active classes: `MMin 7P Tuesday Morning`, `MMin 7L Monday Night`, and Batch 8 `MMin 8P Monday Morning`, `MMin 8LA Tuesday Night`, `MMin 8LB Tuesday Night` (8P took 6P's slot; 8LA/8LB run simultaneously in 6L's slot). Batch 6 (`MMin 6P`/`6L`) graduated and is **archived** (`cohorts.is_active = false`).
- **Never delete a class/group** to retire it: deleting would wipe history and volunteers' Sessions attended / Coverage given stats. Since migration `20261207130000` the DB enforces this — `attendance_records.group_id` and `coverage_requests.group_id` are `on delete restrict` (a group with history can't be deleted) and `students.group_id` is `on delete set null`. Archive instead (`is_active = false` + delete its assignments). `useClasses()` / `useAllGroups()` return active only by default; pass `{ includeArchived: true }` to include archived (currently unused — archived classes are hidden everywhere in the UI; their data stays in the DB).
- Groups can be **hidden** (`groups.is_active = false`) when a regroup leaves them unused — same reason as above, never delete a group that has history (attendance rows stay on the group they were recorded under). Hidden groups are excluded by `useAllGroups()` by default; the student import re-enables a hidden group if a CSV uses its name.
- Groups for a new class aren't pre-seeded: the student CSV import creates missing `Group N` (after a confirm). A blank Group in the student CSV = dropped (`students.group_id` null; history kept, shown as "Dropped" in reports).
- `attendance_records` is the core table: one row per (student, session_date) — `unique (student_id, session_date)` enables upsert-on-save. Scoring is a single **Contribution 0–3** plus an optional note. `volunteer_id` = who recorded that student's row and drives **Sessions attended** (distinct group+date per volunteer), so the attendance form (`attendance-form.tsx`) upserts **only the rows the user changed** and an admin edit keeps the original recorder — never write a whole-group snapshot.
- `email` is the **unique key** for both students and volunteers; CSV import upserts on email (re-importing updates rather than duplicating).

**Course calendar (`src/lib/calendar.ts` + `class_sessions` table):** A fixed 66-week program, baked into `calendar.ts` from a curriculum Excel (no runtime Excel parsing). Three curricula `MMin 6` / `MMin 7` / `MMin 8` (chosen by class name via `curriculumForClass`), each weeks 0–66 (MMin 8 starts 2027-02-01). Non-obvious rules:
- Week numbers are contiguous; **term breaks are gaps in the dates**, not numbered weeks.
- The **same calendar date can be a different week number per curriculum** — always map date↔week *per the student's/group's curriculum*.
- Calendar anchors are Mondays; **Tuesday classes** (`MMin 6L`, `MMin 7P`, `MMin 8LA`, `MMin 8LB`) store Monday+1 (`sessionDateForWeek`). `weekForDate` normalizes any date to its week's Monday before lookup, so reports stay correct for Monday classes, Tuesday classes, and legacy data.
- Reminders are gated by the `class_sessions` table (seeded from the calendar): the pg_cron jobs only fire when next Monday is a real session date, auto-skipping every break.

**Reports/export:** `src/lib/report.ts` builds the per-student × per-week matrix and Excel export. `xlsx` is imported **dynamically** (`await import('xlsx')`, loaded from a CDN tarball pinned in package.json) to keep it out of the main bundle — preserve this.

**Email + scheduling:** Reminders are pure SQL (`run_weekly_availability_check`, `run_summarize_coverage`) invoked by **pg_cron**; email is sent from SQL via **pg_net** (no Edge Function / CLI) by `app_send_email_batch`, 100 per request: to a **Google Apps Script web app** (`supabase/google_mailer.gs`, deployed in itsupport@apiis.org's Google Workspace account → Gmail, 1,500 external recipients/day) when Vault has `google_mailer_url` + `google_mailer_secret`, otherwise to the **Resend** batch endpoint (free plan: only 100/day). The script rejects requests without the shared secret and emails the account owner when sends fail (see its Executions log); its reply `{"ok","sent","failed","quotaLeft"}` lands in `net._http_response`. Vault values are read with whitespace and `< >` stripped (common paste mistakes), and a failing HTTP call only raises a WARNING — a mailer misconfiguration must never roll back the reminder job's in-app notifications / coverage requests (migration `20261207160000`). pg_net is fire-and-forget: send results live only ~6 h in `net._http_response`, so a failed send is invisible unless checked. Signature is `(p_send_email boolean, p_curriculum text)`; jobs (see `pg_cron_setup.sql`, times UTC): `availability-all` Thu 12:00 (= 20:00 UTC+8, `null`: one email per volunteer listing all their roster groups), `coverage-all` Sat 05:00 (= 13:00 UTC+8, `null`), Wed 01:00 cleanups (`expire-coverage`, `clear-manual-assignments`, `clear-group-checkmarks`), and `keep-alive` every 12 h (`keep_alive_ping`: heartbeat row + an anon REST read — the **free plan pauses a project after ~7 days without activity**, e.g. over term breaks; the Apps Script also pings every 12 h from outside). **Availability is opt-out** (since `20261207170000`): volunteers reply only if they **can't make it** (`is_available = false`); no reply (`null`) = available. Who gets asked about which group = `availability_targets(week, curriculum)`: roster groups in active classes whose *own* curriculum has a session that week (one curriculum on break → only the other's groups). Replies close **Sat 12:00 UTC+8** (`availabilityDeadline` in `src/lib/deadlines.ts` + `due_label` in SQL — keep in sync). **Coverage**: creates requests for *all* curricula's "can't make it" groups and gates on any class week; recipients = `coverage_recipients()`: every volunteer with a roster group in an active class **except** the roster volunteers of the groups needing coverage (`p_curriculum` narrows recipients only; cross-curriculum claiming is allowed). Emails list each group's session day and, for coverage, the claim deadline from `coverage_claim_deadline()` — a SQL mirror of `coverageDeadline` in `deadlines.ts` (keep in sync); names go through `html_escape()`; links open `/notifications` (login returns there). Coverage assignments expire from the Wednesday (SG) of their week; `claim_coverage` rejects past weeks and allows one claim per volunteer per week. A claimed group is a one-week assignment (`assignments.coverage_week` set): availability is accepted only for **roster** groups (RLS `is_roster_of_group`), so the UI asks availability only for those (`useMyGroups` returns `coverage_week`) and labels coverage groups on the dashboard. `p_curriculum` null = all curricula (the cron jobs, and the admin "Run now" buttons, in-app only). Curriculum match = cohort named `'<curriculum>%'`; class → curriculum in SQL is `substring(c.name from '^MMin \d+')`.

## Database / migrations workflow

- Migrations are numbered SQL files in `supabase/migrations/` (timestamp-prefixed; **apply in filename order**). There is no Supabase CLI step in the normal flow — **migrations are run by pasting SQL into the Supabase SQL Editor.** The app has only the anon/authenticated key, so Claude cannot run DDL itself; when a change needs DB work, **write the migration file and give the user the SQL to run.**
- `supabase/_apply_all.sql` is the concatenation of all migrations for fresh installs. **When you add a migration, also append it to `_apply_all.sql`** (last definition wins for `create or replace`).
- `SECURITY DEFINER` functions use `set search_path = ''`, so **every table/function reference must be schema-qualified** (`public.x`, `auth.users`, `vault.decrypted_secrets`). Changing a function's return type requires `drop function ... ` first, then recreate, then re-`grant execute`.
- **Function privileges:** Supabase grants EXECUTE on new `public` functions to `anon` by default, and a guard like `if auth.uid() is not null and not is_admin()` lets anon (uid null) straight through. Migration `20261207130000` revoked anon/public on everything; for every **new** function add `revoke execute on function … from public, anon;` and `grant execute … to authenticated;` only if the frontend calls it (cron-only functions: grant nothing — pg_cron runs as postgres).
- **Profiles/roles:** `handle_new_user` always creates `volunteer` (never trust `raw_user_meta_data.role`); clients can't INSERT/DELETE `profiles` (accounts are created/removed only via the `admin_import_volunteer` / `admin_delete_volunteer` RPCs); the `guard_profile_role` trigger (insert+update) lets only a super_admin change roles and blocks demoting a super_admin in-app. Public sign-up must stay **off** in Supabase Auth.
- Other one-off scripts: `make_admin.sql` (create/promote the super admin), `email_setup.sql` (mailer secrets → Vault: Google Apps Script, or Resend as fallback), `google_mailer.gs` (the Apps Script source — keep the deployed copy in sync), `pg_cron_setup.sql` (schedule the jobs), `cleanup_test_data.sql`.
- To validate a migration before handing it over, run it against a throwaway `postgres:16-alpine` Docker container with minimal stubs for the `auth`/`vault` schemas and the prerequisite functions (`is_admin`, `next_week_monday`, etc.); use `pg_isready -h 127.0.0.1` (TCP) to wait for readiness.

## Conventions & gotchas

- **Supabase to-one embeds**: `select('... groups(name, cohorts(name))')` returns nested objects at runtime but supabase-js types them as arrays — cast with `as unknown as { ... }` (the pattern is used throughout `report.ts` / `use-scheduling.ts`).
- **`verbatimModuleSyntax`** is on → import types with `import type`. Path alias `@/*` → `src/*`.
- **Tailwind v4, no `tailwind.config.js`.** Theme tokens are oklch CSS variables in `src/index.css` (`:root`/`.dark`/`@theme inline`). APIIS brand colors live here (`--brand`, `--brand-green`, `--navy`) plus `primary`/etc.
- **Performance is a hard constraint for visual work:** a strict CSP (set in `vercel.json` headers: `default-src 'self'`, `connect-src` only this project's Supabase host — **update it if the Supabase project ever changes**, no `unsafe-eval`, `frame-ancestors 'none'`) blocks external hosts, so no external fonts/images/CDNs — use the bundled Geist font, inline SVG, CSS gradients, and optimize any raster asset before bundling under `src/`.
- **UI copy is English** (i18n may come later); inline code comments are written in Chinese — match the surrounding style.
- Design/data source files (brand PDF, logo PNG, curriculum Excel) are git-ignored; their baked outputs live in `src/assets` / `src/lib` + migrations.

## Deployment

Static SPA on **Vercel**, auto-deploys on push to `main`. SPA deep-link routing is handled by `vercel.json` rewrites and `public/_redirects`. After deploy, set the two `VITE_*` env vars in the host and add the deployed URL to Supabase Auth → URL Configuration.
