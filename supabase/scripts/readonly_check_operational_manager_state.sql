-- READ-ONLY. Does not insert, update, delete, or alter anything.
-- Run this in your Supabase SQL editor and paste back the FULL output of
-- every query below -- this is the only way to find the real cause
-- without guessing further.

-- 1. Does the migration's new role value even exist in the constraint?
select pg_get_constraintdef(oid) as profiles_role_check_definition
from pg_constraint
where conname = 'profiles_role_check';

-- 2. Do the new functions/trigger actually exist live, and what do they
--    actually say right now (not what the file on disk says)?
select proname, pg_get_functiondef(oid) as live_definition
from pg_proc
where proname in (
  'employee_has_operational_manager_designation',
  'sync_operational_manager_role',
  'employees_sync_operational_manager_role'
)
and pronamespace = 'public'::regnamespace;

select tgname, pg_get_triggerdef(oid) as definition
from pg_trigger
where tgrelid = 'public.employees'::regclass and not tgisinternal
order by tgname;

-- 3. Medinee Kumar's actual rows, end to end -- her employee row, her
--    designation's exact name (character by character), her profile row,
--    and whether the two are actually linked to each other.
select
  e.id as employee_id,
  e.first_name, e.last_name, e.email,
  e.designation_id,
  d.name as designation_name,
  length(d.name) as designation_name_length,
  e.profile_id,
  e.organization_id
from public.employees e
left join public.designations d on d.id = e.designation_id
where e.first_name ilike '%medinee%' or e.last_name ilike '%kumar%' or e.email ilike '%medinee%';

select id as profile_id, role, employee_id, full_name, email
from public.profiles
where employee_id in (
  select e.id from public.employees e
  where e.first_name ilike '%medinee%' or e.email ilike '%medinee%'
)
or id in (
  select e.profile_id from public.employees e
  where e.first_name ilike '%medinee%' or e.email ilike '%medinee%'
);

-- 4. Every designation whose name contains "operational" or "manager",
--    to catch a near-miss (trailing space, different wording, wrong
--    casing that btrim/lower wouldn't actually fix, e.g. a non-breaking
--    space or different Unicode character).
select id, name, length(name) as name_length, name = btrim(name) as already_trimmed
from public.designations
where name ilike '%operational%' or name ilike '%manager%';

-- 5. Manually run the exact same check the migration's backfill used,
--    right now, to see if it finds Medinee at all.
select e.id, e.first_name, e.last_name, d.name
from public.employees e
join public.designations d on d.id = e.designation_id
where lower(btrim(d.name)) = 'operational manager';
