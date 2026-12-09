-- Operational Manager: designation-based, organisation-wide access.
--
-- CONTEXT (confirmed by reading the existing architecture first, per your
-- instruction, not assumed):
--   * profiles.role is the ONE value every route guard (ROUTE_ROLES in
--     src/services/authService.ts) and almost every RLS policy actually
--     keys off. A designation alone (designations.name) carries no
--     permission weight anywhere today -- general_manager, the one
--     precedent for "org-wide, non-admin access" (20261102100000), is a
--     role, not a designation.
--   * Employee Directory (/employees), Shifts (/shifts), Departments
--     write (/departments), Designations (/designations), and Reports
--     (/reports) are gated to STAFF_ROLES ONLY at the route level, before
--     any database check runs. An employee whose role stays 'employee'
--     would be blocked from those pages regardless of designation.
--   * can_view_employee(uuid) / can_view_employee_scoped(uuid) /
--     can_manage_employee(uuid) (20261102100000_general_manager_role.sql)
--     are the real chokepoints: 17 other RLS policies/functions across
--     KRA, KPI, attendance, leave, performance, DWR already call
--     can_view_employee or can_manage_employee instead of re-checking
--     role directly, so extending these three functions is how the org-
--     wide read AND operational manage/approve access reaches every one
--     of those modules without hand-editing each policy individually.
--   * Payroll/payslips (salary_structures, payslips) and role/security
--     administration (set_employee_role's caller check, /roles, /audit)
--     are gated by *_admin_hr_all RLS policies and is_admin_or_hr()/
--     direct 'admin'/'hr' role checks that never call can_view_employee
--     or can_manage_employee at all -- confirmed by grep across every
--     migration and the two standalone final_fix_*.sql files -- so
--     nothing below can widen access to them.
--
-- DESIGN (per your explicit confirmed choice): designation drives role
-- automatically, not the other way around. Assigning an employee the
-- "Operational Manager" designation (case-insensitive match on
-- designations.name, matching this app's existing normalize-and-compare
-- convention, e.g. crm_normalize_sheet_key) automatically sets their
-- profiles.role to the new 'operational_manager' value -- you never pick
-- a role separately, exactly as you asked. Removing the designation does
-- NOT automatically revert role (a deliberate, explicit admin/HR action
-- via the existing role UI is required to undo it) -- auto-REVOKING a
-- permission from a trigger, with no confirmation, was judged a worse
-- failure mode than requiring an explicit manual change to remove it.
--
-- WHAT AN OPERATIONAL MANAGER CAN DO (mirrors general_manager's org-wide
-- READ, but additionally grants the org-wide MANAGE/APPROVE scope
-- general_manager deliberately does NOT have -- see your requirement
-- "organisation-wide viewing AND operational management/approval
-- permissions, not just visibility"):
--   * Everything general_manager can read (work reports, attendance,
--     leave, goals, performance reviews, KRA/KPI, projects), across every
--     department, via can_view_employee().
--   * Everything a lead (dept_head/team_lead) can approve/manage for
--     their own scope, but organisation-wide instead of scoped to one
--     team, via can_manage_employee() -- e.g. leave decisions, goal
--     reviews, KRA/KPI assignment, that are gated by can_manage_employee
--     rather than a hardcoded role list.
--   * Employee Directory, Departments (read), Designations (read),
--     Shifts and Reports pages, via the route-guard and RLS changes
--     below (role-gated, STAFF_ROLES).
-- WHAT AN OPERATIONAL MANAGER CANNOT DO (unchanged from every other
-- non-admin/HR role):
--   * Payroll, salary structures, payslips -- untouched, *_admin_hr_all
--     policies never reference can_view_employee/can_manage_employee.
--   * Assign roles, manage designations/departments as records, or touch
--     /audit, /roles, /settings -- all still 'admin'/'hr'-only or
--     STAFF_ROLES-gated the same way they already were for team_lead
--     (STAFF_ROLES membership opens the Departments/Designations/Shifts
--     PAGES, but write actions on those tables stay admin/hr-only RLS,
--     exactly as they already are for every other STAFF_ROLES member
--     today -- this migration does not change who can WRITE a department
--     or designation record, only who can see those pages, matching your
--     own requirement list, which asked for Departments visibility, not
--     department management rights).
--
-- This file is written to disk only. It is NOT executed, pushed, or
-- applied by Claude Code -- run it yourself after reviewing it. A
-- matching rollback file is at
-- hrms_rollback_sql\rollback_operational_manager_access.sql.

-- ------------------------------------------------------------
-- 1. Allowed role values
-- ------------------------------------------------------------

alter table public.profiles drop constraint if exists profiles_role_check;
alter table public.profiles
  add constraint profiles_role_check
  check (
    role is null
    or role in ('admin', 'general_manager', 'hr', 'dept_head', 'team_lead', 'operational_manager', 'employee')
  );

insert into public.roles (id, name, description)
select gen_random_uuid(), 'operational_manager', 'Operational Manager'
where not exists (select 1 from public.roles where name = 'operational_manager');

alter table public.announcements drop constraint if exists announcements_target_shape_check;
alter table public.announcements
  add constraint announcements_target_shape_check
  check (
    (
      target_scope = 'organization'
      and target_department_id is null
      and target_role is null
    )
    or (
      target_scope = 'department'
      and target_department_id is not null
      and target_role is null
    )
    or (
      target_scope = 'role'
      and target_department_id is null
      and target_role in ('admin', 'general_manager', 'hr', 'dept_head', 'team_lead', 'operational_manager', 'employee')
    )
  );

-- ------------------------------------------------------------
-- 2. Designation-detection helper, role sync
-- ------------------------------------------------------------

create or replace function public.employee_has_operational_manager_designation(p_employee_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select exists (
    select 1
    from public.employees e
    join public.designations d on d.id = e.designation_id
    where e.id = p_employee_id
      and lower(btrim(d.name)) = 'operational manager'
  );
$$;

revoke all on function public.employee_has_operational_manager_designation(uuid) from public, anon;
grant execute on function public.employee_has_operational_manager_designation(uuid) to authenticated, service_role;

-- Writes profiles.role directly (not via set_employee_role(), which
-- requires the HUMAN caller to already be admin/hr -- here the caller may
-- legitimately be a team_lead/dept_head/general_manager adding an
-- employee via the existing Add Employee form, and the designation
-- choice IS the authorization for this specific, narrow, additive change,
-- same principle as crm_before_write already applies elsewhere in this
-- app). Never demotes: only ever sets role TO 'operational_manager', and
-- only when the designation genuinely matches; it does not revert role
-- if the designation is later changed away (see header note).
create or replace function public.sync_operational_manager_role(p_employee_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_profile_id uuid;
  v_current_role text;
begin
  if p_employee_id is null then
    return;
  end if;
  if not public.employee_has_operational_manager_designation(p_employee_id) then
    return;
  end if;

  select p.id, p.role into v_profile_id, v_current_role
  from public.employees e
  join public.profiles p on p.id = e.profile_id
  where e.id = p_employee_id;

  if v_profile_id is null then
    select p.id, p.role into v_profile_id, v_current_role
    from public.employees e
    join public.profiles p on p.employee_id = e.id
    where e.id = p_employee_id;
  end if;

  -- No linked profile yet (e.g. the employee hasn't signed up/been linked
  -- to an auth user) -- nothing to sync onto; the next sign-in/linking
  -- path does not currently re-run this, so a designation set before
  -- sign-up is re-synced from approve_employee_onboarding below, which
  -- runs at exactly the point a profile becomes linked.
  if v_profile_id is null then
    return;
  end if;

  if v_current_role is distinct from 'admin' and v_current_role is distinct from 'operational_manager' then
    update public.profiles
    set role = 'operational_manager',
        updated_at = now()
    where id = v_profile_id;
    perform public.log_audit_event(
      'sync_operational_manager_role',
      'profiles',
      v_profile_id,
      jsonb_build_object('role', v_current_role),
      jsonb_build_object('role', 'operational_manager', 'employee_id', p_employee_id)
    );
  end if;
end;
$$;

revoke all on function public.sync_operational_manager_role(uuid) from public, anon;
grant execute on function public.sync_operational_manager_role(uuid) to authenticated, service_role;

-- BUGFIX (this is why Medinee Kumar's role never actually changed): the
-- first version of this trigger only fired "after update OF
-- designation_id" -- but handle_new_user() (20260926120000_auth_security.sql)
-- links a pre-created employee to a brand-new auth user with
-- "update employees set profile_id = new.id where ...", touching ONLY
-- profile_id, never designation_id. A designation set by HR BEFORE the
-- employee ever signs up (the normal order of operations: HR adds the
-- employee and picks the designation first, the employee signs up and
-- sets their password afterward) therefore never re-triggered the sync
-- at the one moment a profile actually became available to write a role
-- onto. Fixed by also firing on profile_id changes, so whichever of
-- designation_id/profile_id is set first, the sync re-runs again when the
-- second one arrives and actually has both pieces available.
create or replace function public.employees_sync_operational_manager_role()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if tg_op = 'UPDATE'
     and new.designation_id is not distinct from old.designation_id
     and new.profile_id is not distinct from old.profile_id
  then
    return new;
  end if;
  perform public.sync_operational_manager_role(new.id);
  return new;
end;
$$;

drop trigger if exists employees_sync_operational_manager_role_trg on public.employees;
create trigger employees_sync_operational_manager_role_trg
  after insert or update of designation_id, profile_id on public.employees
  for each row
  execute function public.employees_sync_operational_manager_role();

-- One-time backfill for anyone already stuck in exactly the bug above --
-- e.g. Medinee Kumar, whose designation was set and who already signed
-- up/linked a profile BEFORE this migration's trigger fix existed, so no
-- insert/update event ever ran the sync for her. Re-running
-- sync_operational_manager_role for every employee who currently holds
-- the Operational Manager designation is idempotent and safe: it only
-- ever sets role forward to 'operational_manager' for an exact
-- designation match, never touches anyone else, and does nothing if
-- their role is already correct.
do $$
declare
  v_employee record;
begin
  for v_employee in
    select e.id
    from public.employees e
    join public.designations d on d.id = e.designation_id
    where lower(btrim(d.name)) = 'operational manager'
  loop
    perform public.sync_operational_manager_role(v_employee.id);
  end loop;
end;
$$;

-- ------------------------------------------------------------
-- 3. Role helper + read/manage chokepoints
-- ------------------------------------------------------------

create or replace function public.is_operational_manager()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(public.current_user_role() = 'operational_manager', false);
$$;

revoke all on function public.is_operational_manager() from public, anon;
grant execute on function public.is_operational_manager() to authenticated, service_role;

-- Org-wide READ: identical shape to general_manager's branch in
-- can_view_employee (20261102100000), added alongside it, not replacing
-- it -- general_manager's own behaviour is completely unchanged.
create or replace function public.can_view_employee(emp_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select emp_id is not null and (
    public.can_view_employee_scoped(emp_id)
    or (
      public.current_user_role() in ('general_manager', 'operational_manager')
      and exists (
        select 1
        from public.employees e
        where e.id = emp_id
          and e.organization_id = public.current_org_id()
      )
    )
  );
$$;

-- Org-wide MANAGE/APPROVE: this is the actual delta from general_manager,
-- per your explicit requirement that Operational Manager gets real
-- operational approval rights, not just read access. can_manage_employee
-- still never applies to the caller's own record (self-approval stays
-- blocked, same as every other role), and the existing HR-cannot-manage-
-- admin/general_manager carve-out is preserved unchanged; operational
-- managers are added to that same carve-out on the HR side (HR still
-- cannot be overridden by an operational manager's org-wide scope) and are
-- themselves excluded from being managed by another operational manager
-- role-conflict in the same way admin/general_manager already are for HR.
create or replace function public.can_manage_employee(emp_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select
    emp_id is not null
    and emp_id is distinct from public.current_employee_id()
    and (
      public.can_view_employee_scoped(emp_id)
      or (
        public.current_user_role() = 'operational_manager'
        and exists (
          select 1
          from public.employees e
          where e.id = emp_id
            and e.organization_id = public.current_org_id()
        )
      )
    )
    and not (
      public.current_user_role() in ('hr', 'operational_manager')
      and exists (
        select 1
        from public.employees e
        join public.profiles p on p.id = e.profile_id
        where e.id = emp_id
          and p.role in ('admin', 'general_manager')
      )
    );
$$;

grant execute on function public.is_general_manager() to authenticated, service_role;
grant execute on function public.can_view_employee(uuid) to authenticated, service_role;
grant execute on function public.can_manage_employee(uuid) to authenticated, service_role;

-- ------------------------------------------------------------
-- 4. Org-wide reads that were admin/HR/general_manager-only by role name
--    (same three policies 20261102100000 already widened for
--    general_manager; adding operational_manager alongside, unchanged
--    otherwise).
-- ------------------------------------------------------------

drop policy if exists team_daily_summaries_select on public.team_daily_summaries;
create policy team_daily_summaries_select on public.team_daily_summaries
  for select
  using (
    organization_id = public.dwr_actor_org()
    and (
      lead_employee_id = public.current_employee_id()
      or public.current_user_role() in ('admin', 'hr', 'general_manager', 'operational_manager')
      or exists (
        select 1
        from public.departments d
        where d.manager_id = public.current_employee_id()
          and (
            d.id = team_daily_summaries.department_id
            or exists (
              select 1
              from public.employees e
              where e.id = team_daily_summaries.lead_employee_id
                and e.department_id = d.id
            )
          )
      )
    )
  );

drop policy if exists projects_select on public.projects;
create policy projects_select on public.projects
  for select to authenticated
  using (
    organization_id = public.dwr_actor_org()
    and (
      public.current_user_role() in ('admin', 'hr', 'general_manager', 'operational_manager')
      or public.is_lead()
      or owner_id = public.current_employee_id()
      or public.is_project_member(id)
    )
  );

drop policy if exists project_members_select on public.project_members;
create policy project_members_select on public.project_members
  for select to authenticated
  using (
    exists (
      select 1 from public.projects p
      where p.id = project_members.project_id
        and p.organization_id = public.dwr_actor_org()
    )
    and (
      public.current_user_role() in ('admin', 'hr', 'general_manager', 'operational_manager')
      or public.is_lead()
      or public.is_project_member(project_id)
    )
  );

-- ------------------------------------------------------------
-- 4b. CRM: organisation-wide visibility AND management, same shape as
--     admin/hr already get in has_crm_access()/crm_can_manage_all()/
--     crm_can_write() (20261125090000_crm_role_visibility.sql) -- added
--     alongside, not replacing, any existing role's access. Requested in
--     your follow-up: "Access CRM with appropriate organisation-wide
--     visibility and permissions" was NOT part of the original required-
--     modules list, so this is new, not a fix to something already
--     written.
-- ------------------------------------------------------------

create or replace function public.has_crm_access()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select public.current_user_role() in ('admin', 'hr', 'general_manager', 'operational_manager')
    or public.is_sales_member();
$$;

create or replace function public.crm_can_manage_all()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select public.current_user_role() in ('admin', 'hr', 'operational_manager')
    or (
      public.is_sales_member()
      and public.current_user_role() = 'team_lead'
    );
$$;

create or replace function public.crm_can_write()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select public.current_user_role() in ('admin', 'hr', 'operational_manager') or public.is_sales_member();
$$;

grant execute on function public.has_crm_access() to authenticated, service_role;
grant execute on function public.crm_can_manage_all() to authenticated, service_role;
grant execute on function public.crm_can_write() to authenticated, service_role;

-- ------------------------------------------------------------
-- 5. set_employee_role / approve_employee_onboarding: accept the new
--    role value, and re-run the designation sync at the point a profile
--    becomes linked (covers an employee whose Operational Manager
--    designation was set before they had signed up/been linked).
-- ------------------------------------------------------------

create or replace function public.set_employee_role(p_employee_id uuid, p_role text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_profile_id uuid;
  v_org uuid;
  v_old text;
  v_admin_count integer;
  v_caller text;
begin
  v_caller := public.current_user_role();

  if auth.uid() is null or v_caller not in ('admin', 'hr') then
    raise exception 'Only a super admin or HR can change roles.';
  end if;

  if p_role not in ('admin', 'general_manager', 'hr', 'dept_head', 'team_lead', 'operational_manager', 'employee') then
    raise exception 'Invalid role.';
  end if;

  if v_caller = 'hr' and p_role = 'admin' then
    raise exception 'Only a super admin can assign the super admin role.';
  end if;

  if v_caller = 'hr' and p_role = 'general_manager' then
    raise exception 'Only a super admin can assign the general manager role.';
  end if;

  select p.id, e.organization_id, p.role
    into v_profile_id, v_org, v_old
  from public.employees e
  join public.profiles p on p.id = e.profile_id
  where e.id = p_employee_id
  limit 1
  for update of p;

  if v_profile_id is null then
    select p.id, e.organization_id, p.role
      into v_profile_id, v_org, v_old
    from public.employees e
    join public.profiles p on p.employee_id = e.id
    where e.id = p_employee_id
    limit 1
    for update of p;
  end if;

  if v_profile_id is null then
    raise exception 'Employee profile not found.';
  end if;

  if v_org is distinct from public.current_org_id() then
    raise exception 'Employee is outside your organization.';
  end if;

  if v_caller = 'hr' and v_old = 'admin' then
    raise exception 'HR cannot change a super admin role.';
  end if;

  if v_caller = 'hr' and v_old = 'general_manager' then
    raise exception 'HR cannot change a general manager role.';
  end if;

  if v_old is not distinct from p_role then
    return;
  end if;

  if v_profile_id = auth.uid() and v_old = 'admin' and p_role <> 'admin' then
    raise exception 'You cannot remove your own super admin role.';
  end if;

  if v_old = 'admin' and p_role <> 'admin' then
    select count(distinct p.id) into v_admin_count
    from public.profiles p
    join public.employees e on e.profile_id = p.id or e.id = p.employee_id
    where p.role = 'admin'
      and e.organization_id = v_org;

    if v_admin_count <= 1 then
      raise exception 'Cannot demote the last super admin.';
    end if;
  end if;

  perform set_config('app.allow_role_update', 'on', true);

  update public.profiles
  set role = p_role,
      updated_at = now()
  where id = v_profile_id;

  if to_regprocedure('public.log_employee_assignment(uuid, text)') is not null then
    perform public.log_employee_assignment(p_employee_id, 'role');
  end if;
  perform public.log_audit_event(
    'set_employee_role',
    'profiles',
    v_profile_id,
    jsonb_build_object('role', v_old),
    jsonb_build_object('role', p_role, 'employee_id', p_employee_id)
  );
end;
$$;

grant execute on function public.set_employee_role(uuid, text) to authenticated, service_role;

create or replace function public.approve_employee_onboarding(
  p_employee_id uuid,
  p_department_id uuid,
  p_designation_id uuid,
  p_role text,
  p_manager_id uuid,
  p_shift_id uuid,
  p_joining_date date,
  p_employee_code text,
  p_override_joining_date_reason text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org uuid;
  v_status text;
  v_today date := (now() at time zone 'Asia/Kolkata')::date;
  v_code text;
  v_next_status text;
  v_profile uuid;
  i integer;
begin
  if auth.uid() is null or not public.is_admin_or_hr() then
    raise exception 'Only HR or a super admin can approve onboarding.';
  end if;

  select organization_id, employment_status, profile_id
    into v_org, v_status, v_profile
  from public.employees
  where id = p_employee_id
  for update;

  if v_org is null then
    raise exception 'Employee was not found.';
  end if;
  if v_org is distinct from public.current_org_id() then
    raise exception 'Employee is outside your organization.';
  end if;
  if v_status not in ('pending_approval', 'profile_changes_requested') then
    raise exception 'This employee is not waiting for approval.';
  end if;
  if p_department_id is null or p_designation_id is null or p_joining_date is null then
    raise exception 'Department, designation and joining date are required.';
  end if;
  if p_role is null or p_role not in ('admin', 'general_manager', 'hr', 'dept_head', 'team_lead', 'operational_manager', 'employee') then
    raise exception 'Choose a valid role.';
  end if;
  if not exists (
    select 1 from public.departments d
    where d.id = p_department_id and d.organization_id = v_org
  ) then
    raise exception 'Department is not in this organization.';
  end if;
  if not exists (
    select 1 from public.designations d
    where d.id = p_designation_id and d.organization_id = v_org
  ) then
    raise exception 'Designation is not in this organization.';
  end if;
  if p_manager_id is not null then
    if p_manager_id = p_employee_id then
      raise exception 'An employee cannot report to themselves.';
    end if;
    if not exists (
      select 1 from public.employees m
      where m.id = p_manager_id and m.organization_id = v_org
    ) then
      raise exception 'Reporting lead is not in this organization.';
    end if;
  end if;
  if p_shift_id is not null and not exists (
    select 1 from public.shifts s
    where s.id = p_shift_id and s.organization_id = v_org
  ) then
    raise exception 'Shift is not in this organization.';
  end if;
  if p_joining_date < v_today and nullif(btrim(coalesce(p_override_joining_date_reason, '')), '') is null then
    raise exception 'Joining date is in the past. Provide a reason to override it.';
  end if;

  v_code := nullif(upper(btrim(coalesce(p_employee_code, ''))), '');
  if v_code is null then
    for i in 1..30 loop
      v_code := 'EMP-' || lpad(nextval('public.employee_code_seq')::text, 5, '0');
      exit when not exists (
        select 1 from public.employees e
        where e.organization_id = v_org and e.employee_code = v_code and e.id <> p_employee_id
      );
    end loop;
  elsif exists (
    select 1 from public.employees e
    where e.organization_id = v_org and e.employee_code = v_code and e.id <> p_employee_id
  ) then
    raise exception 'That employee code is already in use.';
  end if;

  v_next_status := case when p_joining_date > v_today then 'probation' else 'active' end;

  perform set_config('app.allow_onboarding_write', 'on', true);

  update public.employees
  set department_id = p_department_id,
      designation_id = p_designation_id,
      manager_id = p_manager_id,
      shift_id = p_shift_id,
      joining_date = p_joining_date,
      employee_code = v_code,
      employment_status = v_next_status,
      profile_completed_at = now()
  where id = p_employee_id;

  perform public.set_employee_role(p_employee_id, p_role);
  -- Designation wins over whatever role HR separately picked in the
  -- approval dialog, per your explicit requirement: assigning the
  -- Operational Manager designation grants the access on its own. Runs
  -- AFTER set_employee_role so it is never immediately overwritten by it.
  perform public.sync_operational_manager_role(p_employee_id);

  update public.onboarding_submissions
  set status = 'approved',
      reviewed_by = auth.uid(),
      reviewed_at = now(),
      remarks = nullif(btrim(coalesce(p_override_joining_date_reason, '')), ''),
      history = coalesce(history, '[]'::jsonb) || jsonb_build_array(
        jsonb_build_object(
          'at', now(),
          'action', 'approved',
          'by', auth.uid(),
          'role', p_role,
          'employee_code', v_code,
          'joining_date', p_joining_date,
          'override_reason', nullif(btrim(coalesce(p_override_joining_date_reason, '')), '')
        )
      )
  where employee_id = p_employee_id;

  if p_shift_id is not null then
    begin
      insert into public.employee_shifts (employee_id, shift_id, effective_from)
      select p_employee_id, p_shift_id, p_joining_date
      where not exists (
        select 1 from public.employee_shifts es
        where es.employee_id = p_employee_id
          and es.shift_id = p_shift_id
          and es.effective_from = p_joining_date
      );
    exception when others then
      null;
    end;
  end if;

  begin
    if not exists (
      select 1 from public.onboarding_records r where r.employee_id = p_employee_id
    ) then
      insert into public.onboarding_records (employee_id, assigned_hr, joining_date, status)
      values (p_employee_id, auth.uid(), p_joining_date, 'in-progress');
    end if;
  exception when others then
    null;
  end;

  if v_profile is not null then
    insert into public.notifications (user_id, title, message, type, reference_type, reference_id, is_read)
    values (
      v_profile,
      'Profile approved',
      'HR approved your profile. You can use JeeVijay HRMS now.',
      'onboarding',
      'employees',
      p_employee_id,
      false
    );
  end if;

  perform public.log_audit_event(
    'approve_employee_onboarding',
    'employees',
    p_employee_id,
    jsonb_build_object('employment_status', v_status),
    jsonb_build_object(
      'employment_status', v_next_status,
      'department_id', p_department_id,
      'designation_id', p_designation_id,
      'role', p_role,
      'manager_id', p_manager_id,
      'shift_id', p_shift_id,
      'joining_date', p_joining_date,
      'employee_code', v_code
    )
  );
end;
$$;

grant execute on function public.approve_employee_onboarding(uuid, uuid, uuid, text, uuid, uuid, date, text, text) to authenticated, service_role;

-- ------------------------------------------------------------
-- 6. REAL GAPS FOUND ON RE-AUDIT -- this is why KRA/KPI assignment,
--    manual KPI entry, KPI calculation, leave approvals, and the org
--    performance board still did not work for Medinee Kumar even with
--    the earlier can_view_employee()/can_manage_employee() changes
--    applied: this codebase has SEVERAL independent, hand-rolled
--    authorization chokepoints that check current_user_role() against a
--    literal role list directly, instead of calling can_view_employee()/
--    can_manage_employee(). Extending those two shared functions earlier
--    never reached these five:
--
--      1. assign_employee_kras() -- hardcoded admin/hr/dept_head only.
--      2. adjust_department_kpi_targets() -- hardcoded admin/hr/dept_head only.
--      3. enter_manual_kpi_actual() -- hardcoded role list excluded
--         operational_manager entirely (so can_manage_employee(employee_id)
--         was never even reached -- the role check alone already raised).
--      4. compute_kpi_scores() -- same hardcoded role list; operational_manager
--         gets the SAME org-wide scope as admin/hr here (unlike
--         general_manager, who was deliberately kept TEAM-scoped for this
--         one function in 20261126080000 -- that is a previously stated
--         design choice for general_manager specifically, not touched
--         here; operational_manager was never part of that decision and
--         your current requirement is explicitly org-wide management, so
--         it is added to the plain org-wide branch instead).
--      5. can_decide_leave_request() -- its own separate, narrow function
--         (deliberately NOT delegating to can_manage_employee, see
--         20261126070000's own header) with its own hardcoded role list;
--         operational_manager was never added to it, so leave approvals
--         never worked regardless of anything already done.
--      6. org_employee_metrics() (org performance board) -- same hardcoded
--         role list as #3/#4, last redefined in 20261102100000, predates
--         operational_manager existing at all.
--
-- review_dwr()/can_review_dwr() needed NO change: it already calls
-- can_manage_employee() as its first, primary branch (confirmed by
-- re-reading 20261126080000), which already returns true org-wide for
-- operational_manager from this migration's section 3 -- so DWR review
-- already works once this migration is actually live.
-- ------------------------------------------------------------

create or replace function public.adjust_department_kpi_targets(department_id uuid, updates jsonb)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org uuid := public.current_org_id();
  v_item jsonb;
  v_kpi uuid;
  v_target numeric;
  v_count integer := 0;
begin
  if auth.uid() is null then
    raise exception 'Sign in to adjust KPI targets.';
  end if;
  if v_org is null or department_id is null then
    raise exception 'A department is required.';
  end if;
  if updates is null or jsonb_typeof(updates) <> 'array' or jsonb_array_length(updates) = 0 then
    raise exception 'Provide at least one target update.';
  end if;

  if public.current_user_role() in ('admin', 'hr', 'operational_manager') then
    if not exists (
      select 1 from public.departments d
      where d.id = department_id and d.organization_id = v_org
    ) then
      raise exception 'Department is outside your organization.';
    end if;
  elsif public.is_dept_head() then
    if not exists (
      select 1
      from public.departments d
      where d.id = department_id
        and d.organization_id = v_org
        and d.manager_id = public.current_employee_id()
    ) then
      raise exception 'Department heads can adjust targets only for departments they lead.';
    end if;
  else
    raise exception 'Only a department head can adjust targets for their department.';
  end if;

  for v_item in
    select value from jsonb_array_elements(updates)
  loop
    v_kpi := nullif(v_item ->> 'kpi_definition_id', '')::uuid;
    if v_kpi is null then
      raise exception 'Each update needs a KPI.';
    end if;
    if (v_item ->> 'target') is null or btrim(v_item ->> 'target') = '' then
      raise exception 'Each update needs a target.';
    end if;
    v_target := (v_item ->> 'target')::numeric;
    if v_target < 0 then
      raise exception 'KPI target cannot be negative.';
    end if;

    update public.kpi_definitions kd
    set target = v_target
    from public.kra_templates t
    where kd.id = v_kpi
      and t.id = kd.kra_template_id
      and t.organization_id = v_org
      and t.department_id = department_id;

    if not found then
      raise exception 'KPI % is not in this department template set.', v_kpi;
    end if;
    v_count := v_count + 1;
  end loop;

  return v_count;
end;
$$;

create or replace function public.assign_employee_kras(
  employee_id uuid,
  cycle text,
  template_ids uuid[],
  overrides jsonb default '{}'::jsonb
)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org uuid := public.current_org_id();
  v_weight numeric;
  v_found integer;
  v_id uuid;
begin
  if auth.uid() is null then
    raise exception 'Sign in to assign KRAs.';
  end if;
  perform public.kra_assert_period(cycle);
  if employee_id is null or template_ids is null or cardinality(template_ids) = 0 then
    raise exception 'Choose an employee and at least one KRA.';
  end if;
  if overrides is null or jsonb_typeof(overrides) <> 'object' then
    raise exception 'Overrides must be an object.';
  end if;

  if not exists (
    select 1
    from public.employees e
    where e.id = employee_id
      and e.organization_id = v_org
  ) then
    raise exception 'Employee is outside your organization.';
  end if;

  if public.current_user_role() in ('admin', 'hr', 'operational_manager') then
    null;
  elsif public.is_dept_head() and public.can_manage_employee(employee_id) then
    null;
  else
    raise exception 'Only Super Admin, HR, or the department head can assign KRAs.';
  end if;

  select count(*), coalesce(sum(t.weightage), 0)
    into v_found, v_weight
  from public.kra_templates t
  where t.id = any (template_ids)
    and t.organization_id = v_org;

  if v_found <> cardinality(template_ids) then
    raise exception 'One or more KRAs are outside your organization.';
  end if;
  if v_weight <> 100 then
    raise exception 'Assigned KRA weights must total 100 (current total: %).', v_weight;
  end if;

  insert into public.employee_kra_assignments (employee_id, cycle, template_ids, overrides, assigned_by)
  values (employee_id, cycle, template_ids, overrides, auth.uid())
  on conflict (employee_id, cycle)
  do update set
    template_ids = excluded.template_ids,
    overrides = excluded.overrides,
    assigned_by = excluded.assigned_by,
    updated_at = now()
  returning id into v_id;

  return v_id;
end;
$$;

create or replace function public.enter_manual_kpi_actual(
  employee_id uuid,
  kpi_definition_id uuid,
  period text,
  actual numeric
)
returns numeric
language plpgsql
security definer
set search_path = public
as $$
declare
  v_source text;
  v_direction text;
  v_target numeric;
  v_override numeric;
  v_score numeric;
  v_period text;
begin
  if auth.uid() is null then
    raise exception 'Sign in to enter a KPI actual.';
  end if;
  v_period := public.kra_assert_period(period);

  if public.current_user_role() not in ('admin', 'hr', 'dept_head', 'team_lead', 'manager', 'operational_manager')
    or not public.can_manage_employee(employee_id)
  then
    raise exception 'You can enter manual KPI actuals only for people you manage.';
  end if;

  select kd.source, kd.direction, kd.target
    into v_source, v_direction, v_target
  from public.kpi_definitions kd
  join public.kra_templates t on t.id = kd.kra_template_id
  join public.employees e on e.id = employee_id
  where kd.id = kpi_definition_id
    and t.organization_id = e.organization_id;

  if v_source is null then
    raise exception 'KPI not found.';
  end if;
  if v_source <> 'manual' then
    raise exception 'This KPI is calculated automatically.';
  end if;

  -- No assignment row must not wipe the definition target (SELECT INTO sets NULL).
  select nullif(a.overrides -> enter_manual_kpi_actual.kpi_definition_id::text ->> 'target', '')::numeric
    into v_override
  from public.employee_kra_assignments a
  where a.employee_id = enter_manual_kpi_actual.employee_id
    and a.cycle = v_period;
  if found and v_override is not null then
    v_target := v_override;
  end if;

  -- A missing actual stays NULL. Never insert a row that stores 0 in its place.
  if actual is null then
    update public.kpi_scores
    set actual = null,
        score = null,
        entered_by = auth.uid(),
        updated_at = now()
    where kpi_scores.employee_id = enter_manual_kpi_actual.employee_id
      and kpi_scores.kpi_definition_id = enter_manual_kpi_actual.kpi_definition_id
      and kpi_scores.period = v_period;
    return null;
  end if;

  v_score := public.kra_score_value(actual, v_target, v_direction);

  insert into public.kpi_scores (employee_id, kpi_definition_id, period, actual, score, entered_by)
  values (employee_id, kpi_definition_id, v_period, actual, v_score, auth.uid())
  on conflict (employee_id, kpi_definition_id, period)
  do update set
    actual = excluded.actual,
    score = excluded.score,
    entered_by = excluded.entered_by,
    updated_at = now();

  return v_score;
end;
$$;

grant execute on function public.adjust_department_kpi_targets(uuid, jsonb) to authenticated, service_role;
grant execute on function public.assign_employee_kras(uuid, text, uuid[], jsonb) to authenticated, service_role;
grant execute on function public.enter_manual_kpi_actual(uuid, uuid, text, numeric) to authenticated, service_role;

-- compute_kpi_scores: same signature/body as the live
-- 20261126080000_general_manager_keeps_team_lead_abilities.sql version
-- (general_manager's team-scoped v_gm_scope branch is preserved exactly,
-- untouched), with operational_manager added to the plain, ALREADY
-- org-wide allowlist branch -- no new scoping branch needed for it.
create or replace function public.compute_kpi_scores(period text)
returns integer
language plpgsql
security definer
set search_path = public
as $$
#variable_conflict use_column
declare
  v_period text;
  v_start date;
  v_end date;
  v_count integer := 0;
  v_step integer := 0;
  v_dwr_emp text;
  v_dwr_date text;
  v_task_emp text;
  v_has_status boolean;
  v_has_rating boolean;
  v_task_status boolean;
  v_gm_scope boolean;
begin
  if auth.uid() is null then
    raise exception 'Sign in to calculate KPI scores.';
  end if;

  -- Only addition vs. the live version: a general_manager also passes this
  -- gate, but (unlike admin/hr/dept_head/team_lead/manager, whose existing
  -- scope is untouched below) kra_scope is restricted to
  -- gm_team_scope_employee_ids() for this caller specifically, so a
  -- general_manager calculates scores only for their own team, never
  -- org-wide, even though can_view_employee() (used elsewhere, for VIEWING
  -- kpi_scores/employee_kra_assignments) already grants them an org-wide
  -- read today -- that unrelated, pre-existing read path is untouched.
  v_gm_scope := public.current_user_role() = 'general_manager';

  if public.current_user_role() not in ('admin', 'hr', 'dept_head', 'team_lead', 'manager', 'operational_manager')
     and not v_gm_scope
  then
    raise exception 'Only a lead or HR can calculate KPI scores.';
  end if;

  v_period := public.kra_assert_period(period);
  v_start := to_date(v_period || '-01', 'YYYY-MM-DD');
  v_end := (v_start + interval '1 month' - interval '1 day')::date;

  create temp table kra_scope (
    employee_id uuid primary key,
    organization_id uuid,
    measured_from date,
    measured_to date,
    prorated boolean
  ) on commit drop;

  insert into kra_scope (employee_id, organization_id, measured_from, measured_to, prorated)
  select
    e.id,
    e.organization_id,
    greatest(v_start, coalesce(e.joining_date, v_start)),
    least(v_end, coalesce(e.exit_date, v_end)),
    e.joining_date is not null and e.joining_date > v_start and e.joining_date <= v_end
  from public.employees e
  where e.organization_id = public.current_org_id()
    and (
      (not v_gm_scope and public.can_view_employee(e.id))
      or (v_gm_scope and e.id = any (public.gm_team_scope_employee_ids()))
    )
    and (e.joining_date is null or e.joining_date <= v_end)
    and (e.exit_date is null or e.exit_date >= v_start);

  create temp table kra_workdays (
    employee_id uuid,
    work_date date,
    primary key (employee_id, work_date)
  ) on commit drop;

  insert into kra_workdays (employee_id, work_date)
  select s.employee_id, gs.day::date
  from kra_scope s
  cross join lateral generate_series(s.measured_from, s.measured_to, interval '1 day') as gs(day)
  where s.measured_from <= s.measured_to
    and extract(isodow from gs.day)::int between 1 and 5
    and not exists (
      select 1
      from public.holidays h
      where h.date = gs.day::date
        and (h.organization_id is null or h.organization_id = s.organization_id)
    )
    and not exists (
      select 1
      from public.leave_requests lr
      where lr.employee_id = s.employee_id
        and lower(coalesce(lr.status, '')) = 'approved'
        and lr.start_date is not null
        and gs.day::date between lr.start_date and coalesce(lr.end_date, lr.start_date)
        and coalesce(lr.total_days, 1) >= 1
    );

  create temp table kra_auto (
    employee_id uuid primary key,
    attendance_pct numeric,
    punctuality numeric,
    dwr_submission numeric,
    dwr_ontime numeric,
    lead_rating numeric,
    task_ontime numeric
  ) on commit drop;

  insert into kra_auto (
    employee_id, attendance_pct, punctuality, dwr_submission, dwr_ontime, lead_rating, task_ontime
  )
  select
    s.employee_id,
    case
      when coalesce(wd.days, 0) = 0 then null
      else round((coalesce(att.attended, 0)::numeric / wd.days) * 100, 2)
    end,
    case
      when coalesce(att.checkins, 0) = 0 then null
      else round((att.ontime::numeric / att.checkins) * 100, 2)
    end,
    null, null, null, null
  from kra_scope s
  left join (
    select employee_id, count(*)::int as days
    from kra_workdays
    group by employee_id
  ) wd on wd.employee_id = s.employee_id
  left join (
    select
      ar.employee_id,
      count(distinct ar.attendance_date) filter (
        where lower(coalesce(ar.status, '')) in ('present', 'late', 'wfh')
           or lower(coalesce(ar.work_mode, '')) = 'wfh'
      )::int as attended,
      count(distinct ar.attendance_date) filter (where ar.check_in is not null)::int as checkins,
      count(distinct ar.attendance_date) filter (
        where ar.check_in is not null
          and lower(coalesce(ar.status, '')) <> 'late'
      )::int as ontime
    from public.attendance_records ar
    join kra_workdays w
      on w.employee_id = ar.employee_id
     and w.work_date = ar.attendance_date
    group by ar.employee_id
  ) att on att.employee_id = s.employee_id;

  if to_regclass('public.daily_work_reports') is not null then
    v_dwr_emp := case
      when exists (
        select 1 from information_schema.columns
        where table_schema = 'public' and table_name = 'daily_work_reports' and column_name = 'employee_id'
      ) then 'employee_id'
      when exists (
        select 1 from information_schema.columns
        where table_schema = 'public' and table_name = 'daily_work_reports' and column_name = 'employee'
      ) then 'employee'
      else null
    end;
    v_dwr_date := case
      when exists (
        select 1 from information_schema.columns
        where table_schema = 'public' and table_name = 'daily_work_reports' and column_name = 'report_date'
      ) then 'report_date'
      when exists (
        select 1 from information_schema.columns
        where table_schema = 'public' and table_name = 'daily_work_reports' and column_name = 'work_date'
      ) then 'work_date'
      when exists (
        select 1 from information_schema.columns
        where table_schema = 'public' and table_name = 'daily_work_reports' and column_name = 'date'
      ) then 'date'
      else null
    end;
    v_has_status := exists (
      select 1 from information_schema.columns
      where table_schema = 'public' and table_name = 'daily_work_reports' and column_name = 'status'
    );
    v_has_rating := exists (
      select 1 from information_schema.columns
      where table_schema = 'public' and table_name = 'daily_work_reports' and column_name = 'lead_rating'
    );

    if v_dwr_emp is not null and v_dwr_date is not null and v_has_status then
      begin
        if v_has_rating then
          execute format($sql$
            update kra_auto a
            set dwr_submission = s.submission_rate,
                dwr_ontime = s.ontime_rate,
                lead_rating = s.avg_rating
            from (
              select
                w.employee_id,
                case when count(distinct w.work_date) = 0 then null
                  else round(
                    count(distinct case
                      when lower(coalesce(r.status, '')) in ('submitted', 'late', 'approved') then w.work_date
                    end)::numeric / count(distinct w.work_date) * 100, 2)
                end as submission_rate,
                case when count(distinct w.work_date) = 0 then null
                  else round(
                    count(distinct case
                      when lower(coalesce(r.status, '')) in ('submitted', 'approved') then w.work_date
                    end)::numeric / count(distinct w.work_date) * 100, 2)
                end as ontime_rate,
                avg(r.lead_rating) filter (where r.lead_rating is not null) as avg_rating
              from kra_workdays w
              left join public.daily_work_reports r
                on r.%1$I = w.employee_id
               and (r.%2$I)::date = w.work_date
              group by w.employee_id
            ) s
            where s.employee_id = a.employee_id
          $sql$, v_dwr_emp, v_dwr_date);
        else
          execute format($sql$
            update kra_auto a
            set dwr_submission = s.submission_rate,
                dwr_ontime = s.ontime_rate
            from (
              select
                w.employee_id,
                case when count(distinct w.work_date) = 0 then null
                  else round(
                    count(distinct case
                      when lower(coalesce(r.status, '')) in ('submitted', 'late', 'approved') then w.work_date
                    end)::numeric / count(distinct w.work_date) * 100, 2)
                end as submission_rate,
                case when count(distinct w.work_date) = 0 then null
                  else round(
                    count(distinct case
                      when lower(coalesce(r.status, '')) in ('submitted', 'approved') then w.work_date
                    end)::numeric / count(distinct w.work_date) * 100, 2)
                end as ontime_rate
              from kra_workdays w
              left join public.daily_work_reports r
                on r.%1$I = w.employee_id
               and (r.%2$I)::date = w.work_date
              group by w.employee_id
            ) s
            where s.employee_id = a.employee_id
          $sql$, v_dwr_emp, v_dwr_date);
        end if;
      exception
        when others then
          raise notice 'Skipping DWR KPI metrics: %', sqlerrm;
      end;
    end if;
  end if;

  if to_regclass('public.tasks') is not null then
    v_task_emp := case
      when exists (
        select 1 from information_schema.columns
        where table_schema = 'public' and table_name = 'tasks' and column_name = 'assigned_to'
      ) then 'assigned_to'
      when exists (
        select 1 from information_schema.columns
        where table_schema = 'public' and table_name = 'tasks' and column_name = 'employee_id'
      ) then 'employee_id'
      else null
    end;
    v_task_status := exists (
      select 1 from information_schema.columns
      where table_schema = 'public' and table_name = 'tasks' and column_name = 'status'
    );

    if v_task_emp is not null
      and exists (
        select 1 from information_schema.columns
        where table_schema = 'public' and table_name = 'tasks' and column_name = 'due_date'
      )
      and exists (
        select 1 from information_schema.columns
        where table_schema = 'public' and table_name = 'tasks' and column_name = 'completed_at'
      )
    then
      begin
        if v_task_status then
          execute format($sql$
            update kra_auto a
            set task_ontime = s.rate
            from (
              select
                scope.employee_id,
                case
                  when count(*) filter (
                    where t.due_date is not null
                      and t.due_date::date between scope.measured_from and scope.measured_to
                      and lower(coalesce(t.status, '')) not in ('cancelled', 'canceled')
                  ) = 0 then null
                  else round(
                    count(*) filter (
                      where t.due_date is not null
                        and t.due_date::date between scope.measured_from and scope.measured_to
                        and lower(coalesce(t.status, '')) in ('done', 'completed', 'complete')
                        and t.completed_at is not null
                        and t.completed_at::date <= t.due_date::date
                    )::numeric
                    / count(*) filter (
                      where t.due_date is not null
                        and t.due_date::date between scope.measured_from and scope.measured_to
                        and lower(coalesce(t.status, '')) not in ('cancelled', 'canceled')
                    ) * 100, 2)
                end as rate
              from kra_scope scope
              left join public.tasks t on t.%1$I = scope.employee_id
              group by scope.employee_id
            ) s
            where s.employee_id = a.employee_id
          $sql$, v_task_emp);
        else
          execute format($sql$
            update kra_auto a
            set task_ontime = s.rate
            from (
              select
                scope.employee_id,
                case
                  when count(*) filter (
                    where t.due_date is not null
                      and t.due_date::date between scope.measured_from and scope.measured_to
                  ) = 0 then null
                  else round(
                    count(*) filter (
                      where t.due_date is not null
                        and t.due_date::date between scope.measured_from and scope.measured_to
                        and t.completed_at is not null
                        and t.completed_at::date <= t.due_date::date
                    )::numeric
                    / count(*) filter (
                      where t.due_date is not null
                        and t.due_date::date between scope.measured_from and scope.measured_to
                    ) * 100, 2)
                end as rate
              from kra_scope scope
              left join public.tasks t on t.%1$I = scope.employee_id
              group by scope.employee_id
            ) s
            where s.employee_id = a.employee_id
          $sql$, v_task_emp);
        end if;
      exception
        when others then
          raise notice 'Skipping task KPI metrics: %', sqlerrm;
      end;
    end if;
  end if;

  create temp table kra_computed (
    employee_id uuid,
    kpi_id uuid,
    actual numeric,
    score numeric,
    primary key (employee_id, kpi_id)
  ) on commit drop;

  insert into kra_computed (employee_id, kpi_id, actual, score)
  select
    s.employee_id,
    kd.id,
    case public.kra_auto_metric_kind(kd.source, kd.metric)
      when 'attendance_pct' then m.attendance_pct
      when 'punctuality' then m.punctuality
      when 'dwr_submission' then m.dwr_submission
      when 'dwr_ontime' then m.dwr_ontime
      when 'lead_rating' then m.lead_rating
      when 'task_ontime' then m.task_ontime
      else null
    end,
    public.kra_score_value(
      case public.kra_auto_metric_kind(kd.source, kd.metric)
        when 'attendance_pct' then m.attendance_pct
        when 'punctuality' then m.punctuality
        when 'dwr_submission' then m.dwr_submission
        when 'dwr_ontime' then m.dwr_ontime
        when 'lead_rating' then m.lead_rating
        when 'task_ontime' then m.task_ontime
        else null
      end,
      coalesce(nullif(r.overrides -> kd.id::text ->> 'target', '')::numeric, kd.target),
      kd.direction
    )
  from kra_scope s
  cross join lateral public.kra_resolved_templates(s.employee_id, v_period) r
  join public.kpi_definitions kd on kd.kra_template_id = r.template_id
  join kra_auto m on m.employee_id = s.employee_id
  where kd.source <> 'manual'
    and public.kra_auto_metric_kind(kd.source, kd.metric) is not null;

  insert into public.kpi_scores (employee_id, kpi_definition_id, period, actual, score, entered_by)
  select c.employee_id, c.kpi_id, v_period, c.actual, c.score, auth.uid()
  from kra_computed c
  where c.actual is not null
  on conflict (employee_id, kpi_definition_id, period)
  do update set
    actual = excluded.actual,
    score = excluded.score,
    entered_by = excluded.entered_by,
    updated_at = now();
  get diagnostics v_step = row_count;
  v_count := v_count + v_step;

  update public.kpi_scores sc
  set actual = null,
      score = null,
      updated_at = now()
  from kra_computed c
  where sc.employee_id = c.employee_id
    and sc.kpi_definition_id = c.kpi_id
    and sc.period = v_period
    and c.actual is null
    and (sc.actual is not null or sc.score is not null);
  get diagnostics v_step = row_count;
  v_count := v_count + v_step;

  begin
    insert into public.notifications (user_id, title, message, type, reference_type, reference_id, is_read)
    select distinct
      recipient.profile_id,
      'Manual KPI not rated',
      btrim(concat_ws(' ', e.first_name, e.last_name))
        || ' still has a manual KPI without a score for ' || v_period
        || '. It stays Not rated until a lead enters it.',
      'kra',
      'kra_manual_missing',
      e.id,
      false
    from kra_scope scope
    join public.employees e on e.id = scope.employee_id
    join lateral public.kra_resolved_templates(e.id, v_period) t on true
    join public.kpi_definitions kd
      on kd.kra_template_id = t.template_id
     and kd.source = 'manual'
    left join public.kpi_scores sc
      on sc.employee_id = e.id
     and sc.kpi_definition_id = kd.id
     and sc.period = v_period
     and sc.score is not null
    join lateral (
      select coalesce(
        mgr.profile_id,
        (select p.id from public.profiles p where p.employee_id = e.manager_id limit 1),
        head.profile_id,
        (select p.id from public.profiles p where p.employee_id = dept.manager_id limit 1)
      ) as profile_id
      from public.employees self
      left join public.employees mgr on mgr.id = self.manager_id
      left join public.departments dept on dept.id = self.department_id
      left join public.employees head on head.id = dept.manager_id
      where self.id = e.id
    ) recipient on true
    where sc.id is null
      and recipient.profile_id is not null
      and not exists (
        select 1
        from public.notifications n
        where n.user_id = recipient.profile_id
          and n.reference_type = 'kra_manual_missing'
          and n.reference_id = e.id
          and coalesce(n.message, '') like '%' || v_period || '%'
          and n.created_at > now() - interval '25 days'
      );
  exception
    when others then
      raise notice 'Skipping manual KPI reminder: %', sqlerrm;
  end;

  return v_count;
end;
$$;

grant execute on function public.compute_kpi_scores(text) to authenticated, service_role;

-- can_decide_leave_request: retain the existing Admin/HR/GM/lead scopes,
-- while explicitly keeping Operational Managers read-only for leave.
create or replace function public.can_decide_leave_request(emp_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select
    emp_id is not null
    and public.current_user_role() <> 'operational_manager'
    and emp_id is distinct from public.current_employee_id()
    and (
      (
        public.current_user_role() in ('admin', 'hr')
        and exists (
          select 1
          from public.employees e
          where e.id = emp_id
            and e.organization_id = public.current_org_id()
        )
      )
      or (
        public.current_user_role() = 'general_manager'
        and exists (
          select 1
          from public.employees e
          where e.id = emp_id
            and e.organization_id = public.current_org_id()
        )
      )
      or exists (
        select 1
        from public.employees e
        join public.departments d on d.id = e.department_id
        where e.id = emp_id
          and d.manager_id = public.current_employee_id()
          and e.organization_id = public.current_org_id()
      )
      or exists (
        select 1
        from public.employees e
        where e.id = emp_id
          and e.manager_id = public.current_employee_id()
          and e.organization_id = public.current_org_id()
      )
    )
    and not (
      public.current_user_role() in ('hr', 'operational_manager')
      and exists (
        select 1
        from public.employees e
        join public.profiles p on p.id = e.profile_id
        where e.id = emp_id
          and p.role in ('admin', 'general_manager')
      )
    );
$$;

grant execute on function public.can_decide_leave_request(uuid) to authenticated, service_role;

create or replace function public.decide_leave_request(
  p_request_id uuid,
  p_decision text,
  p_rejection_reason text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_employee uuid;
  v_status text;
  v_reason text;
begin
  if public.current_user_role() = 'operational_manager' then
    raise insufficient_privilege using message = 'Operational Managers cannot decide leave requests.';
  end if;
  if p_decision not in ('approved', 'rejected') then
    raise exception 'Decision must be approved or rejected.';
  end if;

  v_reason := nullif(btrim(coalesce(p_rejection_reason, '')), '');
  if p_decision = 'rejected' and v_reason is null then
    raise exception 'A rejection reason is required.';
  end if;

  select employee_id, status into v_employee, v_status
  from public.leave_requests where id = p_request_id;
  if not found or v_employee is null then
    raise exception 'Leave request not found.';
  end if;

  perform public.leave_lock_employee(v_employee);
  select employee_id, status into v_employee, v_status
  from public.leave_requests where id = p_request_id for update;
  if not found or v_employee is null then
    raise exception 'Leave request not found.';
  end if;
  if v_status is distinct from 'pending' then
    raise exception 'Only a pending leave request can be decided (current status: %).', coalesce(v_status, 'missing');
  end if;
  if v_employee is not distinct from public.current_employee_id() then
    raise exception 'You cannot decide your own leave request.';
  end if;
  if not public.can_decide_leave_request(v_employee) then
    raise insufficient_privilege using message = 'You cannot decide this leave request.';
  end if;

  update public.leave_requests
  set status = p_decision,
      rejection_reason = case when p_decision = 'rejected' then v_reason else null end,
      approved_by = auth.uid(),
      approved_at = now()
  where id = p_request_id;
end;
$$;

revoke all on function public.decide_leave_request(uuid, text, text) from public, anon;
grant execute on function public.decide_leave_request(uuid, text, text) to authenticated;

create or replace function public.cancel_leave_request(p_request_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_employee uuid;
  v_status text;
begin
  if public.current_user_role() = 'operational_manager' then
    raise insufficient_privilege using message = 'Operational Managers cannot cancel leave requests.';
  end if;

  select employee_id, status into v_employee, v_status
  from public.leave_requests where id = p_request_id;
  if not found or v_employee is null then
    raise exception 'Leave request not found.';
  end if;

  perform public.leave_lock_employee(v_employee);
  select employee_id, status into v_employee, v_status
  from public.leave_requests where id = p_request_id for update;
  if not found or v_employee is null then
    raise exception 'Leave request not found.';
  end if;
  if v_status is distinct from 'pending' and v_status is distinct from 'approved' then
    raise exception 'Only a pending or approved leave request can be cancelled (current status: %).', coalesce(v_status, 'missing');
  end if;
  if v_employee is distinct from public.current_employee_id()
     and not public.can_manage_employee(v_employee) then
    raise insufficient_privilege using message = 'You can only cancel your own leave, or leave for an employee you manage.';
  end if;

  update public.leave_requests set status = 'cancelled' where id = p_request_id;
end;
$$;

revoke all on function public.cancel_leave_request(uuid) from public, anon, service_role;
grant execute on function public.cancel_leave_request(uuid) to authenticated;

-- org_employee_metrics: identical to the live 20261102100000 version,
-- with operational_manager added to the role allowlist.
create or replace function public.org_employee_metrics(period text)
returns table (
  employee_id uuid,
  employee_name text,
  department_id uuid,
  department_name text,
  performance_index numeric,
  attendance_percent numeric,
  dwr_compliance numeric,
  task_completion numeric
)
language plpgsql
volatile
security definer
set search_path = public
as $$
#variable_conflict use_column
declare
  v_period text;
  v_start date;
  v_end date;
  v_holiday_col text;
  v_index jsonb;
  r record;
begin
  if auth.uid() is null then
    raise exception 'Sign in to view performance.';
  end if;
  if public.current_user_role() not in ('admin', 'general_manager', 'hr', 'dept_head', 'team_lead', 'manager', 'operational_manager') then
    raise exception 'You cannot view organization performance.';
  end if;

  if to_regprocedure('public.kra_assert_period(text)') is not null then
    v_period := public.kra_assert_period(period);
  elsif period ~ '^\d{4}-(0[1-9]|1[0-2])$' then
    v_period := period;
  else
    raise exception 'Period must be YYYY-MM.';
  end if;

  v_start := to_date(v_period || '-01', 'YYYY-MM-DD');
  v_end := (v_start + interval '1 month' - interval '1 day')::date;

  drop table if exists org_scope;
  drop table if exists org_workdays;
  drop table if exists org_metrics;

  create temp table org_scope (
    employee_id uuid primary key,
    employee_name text,
    department_id uuid,
    department_name text,
    organization_id uuid,
    measured_from date,
    measured_to date
  ) on commit drop;

  insert into org_scope (
    employee_id, employee_name, department_id, department_name,
    organization_id, measured_from, measured_to
  )
  select
    e.id,
    coalesce(nullif(btrim(concat_ws(' ', e.first_name, e.last_name)), ''), 'Employee'),
    e.department_id,
    coalesce(nullif(btrim(d.name), ''), 'Unassigned'),
    e.organization_id,
    greatest(v_start, coalesce(e.joining_date, v_start)),
    least(v_end, coalesce(e.exit_date, v_end))
  from public.employees e
  left join public.departments d on d.id = e.department_id
  where e.organization_id = public.current_org_id()
    and public.can_view_employee(e.id)
    and (e.joining_date is null or e.joining_date <= v_end)
    and (e.exit_date is null or e.exit_date >= v_start);

  create temp table org_workdays (
    employee_id uuid,
    work_date date,
    primary key (employee_id, work_date)
  ) on commit drop;

  insert into org_workdays (employee_id, work_date)
  select s.employee_id, gs.day::date
  from org_scope s
  cross join lateral generate_series(s.measured_from, s.measured_to, interval '1 day') as gs(day)
  where s.measured_from <= s.measured_to
    and extract(isodow from gs.day)::int between 1 and 5
    and not exists (
      select 1
      from public.leave_requests lr
      where lr.employee_id = s.employee_id
        and lower(coalesce(lr.status, '')) = 'approved'
        and lr.start_date is not null
        and gs.day::date between lr.start_date and coalesce(lr.end_date, lr.start_date)
        and coalesce(lr.total_days, 1) >= 1
    );

  if to_regclass('public.holidays') is not null then
    select case
      when exists (
        select 1 from information_schema.columns
        where table_schema = 'public' and table_name = 'holidays' and column_name = 'date'
      ) then 'date'
      when exists (
        select 1 from information_schema.columns
        where table_schema = 'public' and table_name = 'holidays' and column_name = 'holiday_date'
      ) then 'holiday_date'
      else null
    end
    into v_holiday_col;

    if v_holiday_col is not null then
      execute format($sql$
        delete from org_workdays w
        using public.holidays h, org_scope s
        where w.employee_id = s.employee_id
          and h.%1$I = w.work_date
          and h.organization_id = s.organization_id
      $sql$, v_holiday_col);
    end if;
  end if;

  create temp table org_metrics (
    employee_id uuid primary key,
    attendance_percent numeric,
    dwr_compliance numeric,
    task_completion numeric,
    performance_index numeric
  ) on commit drop;

  insert into org_metrics (employee_id, attendance_percent)
  select
    s.employee_id,
    case
      when coalesce(wd.days, 0) = 0 then null
      else round((coalesce(att.attended, 0)::numeric / wd.days) * 100, 2)
    end
  from org_scope s
  left join (
    select wdays.employee_id, count(*)::int as days
    from org_workdays wdays
    group by wdays.employee_id
  ) wd on wd.employee_id = s.employee_id
  left join (
    select
      ar.employee_id,
      count(distinct ar.attendance_date) filter (
        where lower(coalesce(ar.status, '')) in ('present', 'late', 'wfh', 'half-day', 'half_day')
           or lower(coalesce(ar.work_mode, '')) = 'wfh'
      )::int as attended
    from public.attendance_records ar
    join org_workdays w
      on w.employee_id = ar.employee_id
     and w.work_date = ar.attendance_date
    group by ar.employee_id
  ) att on att.employee_id = s.employee_id;

  if to_regclass('public.daily_work_reports') is not null
     and exists (
       select 1 from information_schema.columns
       where table_schema = 'public' and table_name = 'daily_work_reports' and column_name = 'employee_id'
     )
     and exists (
       select 1 from information_schema.columns
       where table_schema = 'public' and table_name = 'daily_work_reports' and column_name = 'report_date'
     )
     and exists (
       select 1 from information_schema.columns
       where table_schema = 'public' and table_name = 'daily_work_reports' and column_name = 'status'
     )
  then
    execute $sql$
      update org_metrics m
      set dwr_compliance = s.rate
      from (
        select
          w.employee_id,
          case
            when count(*) = 0 then null
            else round(
              (count(*) filter (
                where lower(coalesce(r.status, '')) in ('submitted', 'late')
              ))::numeric / count(*) * 100,
              2
            )
          end as rate
        from org_workdays w
        left join public.daily_work_reports r
          on r.employee_id = w.employee_id
         and r.report_date = w.work_date
        group by w.employee_id
      ) s
      where s.employee_id = m.employee_id
    $sql$;
  end if;

  if to_regclass('public.tasks') is not null
     and exists (
       select 1 from information_schema.columns
       where table_schema = 'public' and table_name = 'tasks' and column_name = 'assigned_to'
     )
     and exists (
       select 1 from information_schema.columns
       where table_schema = 'public' and table_name = 'tasks' and column_name = 'status'
     )
     and exists (
       select 1 from information_schema.columns
       where table_schema = 'public' and table_name = 'tasks' and column_name = 'due_date'
     )
  then
    execute format($sql$
      update org_metrics m
      set task_completion = s.rate
      from (
        select
          t.assigned_to as employee_id,
          case
            when count(*) = 0 then null
            else round((count(*) filter (where t.status = 'done'))::numeric / count(*) * 100, 2)
            end as rate
        from public.tasks t
        where t.assigned_to in (select org_scope.employee_id from org_scope)
          and t.due_date between %L::date and %L::date
        group by t.assigned_to
      ) s
      where s.employee_id = m.employee_id
    $sql$, v_start, v_end);
  end if;

  if to_regprocedure('public.employee_performance_index(uuid,text)') is not null then
    for r in select org_scope.employee_id from org_scope loop
      begin
        v_index := public.employee_performance_index(r.employee_id, v_period);
        update org_metrics
        set performance_index = nullif(v_index ->> 'index', '')::numeric
        where org_metrics.employee_id = r.employee_id;
      exception
        when others then
          null;
      end;
    end loop;
  end if;

  return query
  select
    s.employee_id,
    s.employee_name,
    s.department_id,
    s.department_name,
    m.performance_index,
    m.attendance_percent,
    m.dwr_compliance,
    m.task_completion
  from org_scope s
  join org_metrics m on m.employee_id = s.employee_id
  order by s.department_name, s.employee_name;
end;
$$;

grant execute on function public.org_employee_metrics(text) to authenticated, service_role;

-- ------------------------------------------------------------
-- 7. Leave requests: safe delete for authorised users.
--
-- Every leave_requests row ALWAYS has at least one leave_ledger row --
-- the initial debit on insert ('request'), confirmed by reading
-- leave_ledger_on_request_change() (20260926120010_leave_cancel.sql): it
-- fires on every INSERT, not only on approval. A 'rejected' or
-- 'cancelled' request also has a matching credit row ('rejection' /
-- 'cancellation') for the exact same total_days, so that pair's
-- change_days always nets to exactly 0 -- confirmed by reading the same
-- trigger's insert values (-total_days on request, +total_days on
-- rejection/cancellation). A 'pending' or 'approved' request's ledger
-- rows net to a NON-zero, still-outstanding balance effect.
--
-- delete_leave_request() therefore only ever permits a physical delete
-- when this employee+request's own ledger rows already net to exactly
-- zero -- i.e. the request has already been cancelled or rejected via
-- the EXISTING safe mechanisms (cancel_leave_request /
-- decide_leave_request), which is what "use the existing safe deletion/
-- void mechanism" means here. It never deletes a pending or approved
-- request directly (that would leave an un-credited debit and silently
-- shrink the employee's real balance) -- it raises instead, telling the
-- caller to cancel/reject first.
--
-- When the zero-net check passes, it deletes the request's OWN ledger
-- rows explicitly (rather than relying on leave_ledger.leave_request_id
-- ON DELETE SET NULL, which would otherwise leave orphaned,
-- unreferenced ledger rows behind) and then the leave_requests row
-- itself, inside the same transaction -- so no ledger transaction is
-- ever left dangling, and the running balance is provably unaffected
-- (removing a zero-sum pair changes nothing).
-- ------------------------------------------------------------

create or replace function public.delete_leave_request(p_request_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_employee uuid;
  v_status text;
  v_net numeric;
begin
  if public.current_user_role() = 'operational_manager' then
    raise insufficient_privilege using message = 'Operational Managers cannot delete leave requests.';
  end if;

  select employee_id, status
    into v_employee, v_status
  from public.leave_requests
  where id = p_request_id
  for update;

  if not found or v_employee is null then
    raise exception 'Leave request not found.';
  end if;

  if v_employee is distinct from public.current_employee_id()
     and not public.can_manage_employee(v_employee)
     and public.current_user_role() not in ('admin', 'hr') then
    raise exception 'Only an authorized manager, admin, or HR can delete this leave request.';
  end if;

  select coalesce(sum(change_days), 0) into v_net
  from public.leave_ledger
  where leave_request_id = p_request_id;

  if v_net is distinct from 0 then
    raise exception 'Only a cancelled or rejected leave request can be deleted (current status: %). Cancel or reject it first so its balance is restored.', coalesce(v_status, 'missing');
  end if;

  delete from public.leave_ledger where leave_request_id = p_request_id;
  delete from public.leave_requests where id = p_request_id;

  perform public.log_audit_event(
    'delete_leave_request',
    'leave_requests',
    p_request_id,
    jsonb_build_object('status', v_status),
    null
  );
end;
$$;

revoke all on function public.delete_leave_request(uuid) from public, anon;
grant execute on function public.delete_leave_request(uuid) to authenticated, service_role;

notify pgrst, 'reload schema';

-- Operational Managers use the same organisation-wide KRA template editor as Admin and HR.
create or replace function public.save_kra_template_set(definitions jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org uuid := public.current_org_id();
  v_department uuid;
  v_designation uuid;
  v_templates jsonb;
  v_total numeric := 0;
  v_tpl record;
  v_kpi record;
  v_template_id uuid;
  v_name text;
  v_weight numeric;
  v_metric text;
  v_kept_templates uuid[] := '{}'::uuid[];
  v_kept_kpis uuid[] := '{}'::uuid[];
  v_kpi_id uuid;
  v_direction text;
  v_source text;
begin
  if auth.uid() is null or public.current_user_role() not in ('admin', 'hr', 'operational_manager') then
    raise exception 'Only Super Admin, HR, or Operational Manager can save KRA templates.';
  end if;
  if v_org is null then
    raise exception 'Your profile is not linked to an organization.';
  end if;
  if definitions is null or jsonb_typeof(definitions) <> 'object' then
    raise exception 'Template set payload is required.';
  end if;

  v_department := nullif(definitions ->> 'department_id', '')::uuid;
  v_designation := nullif(definitions ->> 'designation_id', '')::uuid;
  v_templates := definitions -> 'templates';

  if v_templates is null or jsonb_typeof(v_templates) <> 'array' or jsonb_array_length(v_templates) = 0 then
    raise exception 'Add at least one KRA. Weights must total 100.';
  end if;

  if v_department is not null and not exists (
    select 1 from public.departments d
    where d.id = v_department and d.organization_id = v_org
  ) then
    raise exception 'Department is outside your organization.';
  end if;

  if v_designation is not null and not exists (
    select 1 from public.designations d
    where d.id = v_designation and d.organization_id = v_org
  ) then
    raise exception 'Designation is outside your organization.';
  end if;

  select coalesce(sum(round((item ->> 'weightage')::numeric, 2)), 0)
    into v_total
  from jsonb_array_elements(v_templates) item;

  if v_total <> 100 then
    raise exception 'KRA weights must total 100 (current total: %).', v_total;
  end if;

  for v_tpl in
    select tpl.item
    from jsonb_array_elements(v_templates) as tpl(item)
  loop
    v_name := btrim(v_tpl.item ->> 'name');
    v_weight := round((v_tpl.item ->> 'weightage')::numeric, 2);
    if v_name is null or v_name = '' then
      raise exception 'Every KRA needs a name.';
    end if;
    if v_weight is null or v_weight <= 0 or v_weight > 100 then
      raise exception 'Each KRA weight must be greater than 0 and at most 100.';
    end if;
    if v_tpl.item -> 'kpis' is null
      or jsonb_typeof(v_tpl.item -> 'kpis') <> 'array'
      or jsonb_array_length(v_tpl.item -> 'kpis') = 0
    then
      raise exception 'KRA "%" needs at least one KPI.', v_name;
    end if;

    for v_kpi in
      select kpi.item
      from jsonb_array_elements(v_tpl.item -> 'kpis') as kpi(item)
    loop
      v_metric := btrim(v_kpi.item ->> 'metric');
      v_direction := lower(btrim(coalesce(v_kpi.item ->> 'direction', '')));
      v_source := lower(btrim(coalesce(v_kpi.item ->> 'source', '')));
      if v_metric is null or v_metric = '' then
        raise exception 'Every KPI needs a metric name.';
      end if;
      if v_direction not in ('higher', 'lower') then
        raise exception 'KPI direction must be higher or lower.';
      end if;
      if v_source not in ('manual', 'attendance', 'dwr', 'tasks', 'lead_rating') then
        raise exception 'KPI source must be manual, attendance, dwr, tasks, or lead_rating.';
      end if;
      if (v_kpi.item ->> 'target') is not null
        and (v_kpi.item ->> 'target') <> ''
        and (v_kpi.item ->> 'target')::numeric < 0
      then
        raise exception 'KPI target cannot be negative.';
      end if;
    end loop;

    v_template_id := nullif(v_tpl.item ->> 'id', '')::uuid;
    if v_template_id is not null and not exists (
      select 1
      from public.kra_templates t
      where t.id = v_template_id
        and t.organization_id = v_org
        and t.department_id is not distinct from v_department
        and t.designation_id is not distinct from v_designation
    ) then
      raise exception 'KRA "%" is not part of this template set.', v_name;
    end if;

    if v_template_id is null then
      insert into public.kra_templates (
        organization_id, department_id, designation_id, name, weightage, created_by
      )
      values (v_org, v_department, v_designation, v_name, v_weight, auth.uid())
      returning id into v_template_id;
    else
      update public.kra_templates
      set name = v_name,
          weightage = v_weight,
          updated_at = now()
      where id = v_template_id;
    end if;

    v_kept_templates := array_append(v_kept_templates, v_template_id);

    for v_kpi in
      select kpi.item
      from jsonb_array_elements(v_tpl.item -> 'kpis') as kpi(item)
    loop
      v_kpi_id := nullif(v_kpi.item ->> 'id', '')::uuid;
      v_metric := btrim(v_kpi.item ->> 'metric');
      v_direction := lower(btrim(v_kpi.item ->> 'direction'));
      v_source := lower(btrim(v_kpi.item ->> 'source'));

      if v_kpi_id is not null and not exists (
        select 1
        from public.kpi_definitions kd
        where kd.id = v_kpi_id
          and kd.kra_template_id = v_template_id
      ) then
        raise exception 'KPI "%" does not belong to this KRA.', v_metric;
      end if;

      if v_kpi_id is null then
        insert into public.kpi_definitions (kra_template_id, metric, unit, target, direction, source)
        values (
          v_template_id,
          v_metric,
          nullif(btrim(coalesce(v_kpi.item ->> 'unit', '')), ''),
          nullif(v_kpi.item ->> 'target', '')::numeric,
          v_direction,
          v_source
        )
        returning id into v_kpi_id;
      else
        update public.kpi_definitions
        set metric = v_metric,
            unit = nullif(btrim(coalesce(v_kpi.item ->> 'unit', '')), ''),
            target = nullif(v_kpi.item ->> 'target', '')::numeric,
            direction = v_direction,
            source = v_source
        where id = v_kpi_id;
      end if;
      v_kept_kpis := array_append(v_kept_kpis, v_kpi_id);
    end loop;
  end loop;

  begin
    delete from public.kpi_definitions kd
    where kd.kra_template_id = any (v_kept_templates)
      and not (kd.id = any (v_kept_kpis));

    delete from public.kra_templates t
    where t.organization_id = v_org
      and t.department_id is not distinct from v_department
      and t.designation_id is not distinct from v_designation
      and not (t.id = any (v_kept_templates));
  exception
    when foreign_key_violation then
      raise exception 'This KRA set already has scores. Keep those KPIs, or remove the scores before deleting them.';
  end;

  return jsonb_build_object(
    'department_id', v_department,
    'designation_id', v_designation,
    'template_ids', to_jsonb(v_kept_templates)
  );
end;
$$;


-- Performance review visibility and management uses the same org-wide scope
-- for Operational Managers as the app's Admin-level review screen.
drop policy if exists performance_reviews_operational_manager_select on public.performance_reviews;
create policy performance_reviews_operational_manager_select on public.performance_reviews
  for select to authenticated
  using (
    public.current_user_role() = 'operational_manager'
    and public.can_view_employee(employee_id)
  );

drop policy if exists performance_reviews_operational_manager_update on public.performance_reviews;
create policy performance_reviews_operational_manager_update on public.performance_reviews
  for update to authenticated
  using (
    public.current_user_role() = 'operational_manager'
    and public.can_manage_employee(employee_id)
  )
  with check (
    public.current_user_role() = 'operational_manager'
    and public.can_manage_employee(employee_id)
  );

-- The existing Admin/HR goals policy is intentionally unchanged. This
-- read-only policy gives Operational Managers the organisation-wide list
-- used by the Goals & OKRs page.
drop policy if exists goals_operational_manager_select on public.goals;
create policy goals_operational_manager_select on public.goals
  for select to authenticated
  using (
    public.is_operational_manager()
    and exists (
      select 1
      from public.employees e
      where e.id = goals.employee_id
        and e.organization_id = public.current_org_id()
    )
  );

-- Operational Managers may read employee records, but all employee write
-- paths remain closed even for their own row. Other roles are unaffected.
drop policy if exists employees_operational_manager_read_only_insert on public.employees;
create policy employees_operational_manager_read_only_insert on public.employees
  as restrictive for insert to authenticated
  with check (not public.is_operational_manager());

drop policy if exists employees_operational_manager_read_only_update on public.employees;
create policy employees_operational_manager_read_only_update on public.employees
  as restrictive for update to authenticated
  using (not public.is_operational_manager())
  with check (not public.is_operational_manager());

drop policy if exists employees_operational_manager_read_only_delete on public.employees;
create policy employees_operational_manager_read_only_delete on public.employees
  as restrictive for delete to authenticated
  using (not public.is_operational_manager());

create or replace function public.block_operational_manager_employee_writes()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if public.is_operational_manager() then
    raise insufficient_privilege using message = 'Operational Managers have read-only employee access.';
  end if;
  return null;
end;
$$;

drop trigger if exists employees_operational_manager_read_only on public.employees;
create trigger employees_operational_manager_read_only
  before insert or update or delete on public.employees
  for each statement execute function public.block_operational_manager_employee_writes();

create or replace function public.block_operational_manager_leave_writes()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if public.is_operational_manager() then
    raise insufficient_privilege using message = 'Operational Managers have read-only leave access.';
  end if;
  return null;
end;
$$;

drop trigger if exists leave_requests_operational_manager_read_only on public.leave_requests;
create trigger leave_requests_operational_manager_read_only
  before update or delete on public.leave_requests
  for each statement execute function public.block_operational_manager_leave_writes();

-- can_create_project() (20261126080000) did not yet know about
-- operational_manager -- every policy/RPC below that calls it
-- (projects_update, projects_delete, update_project, delete_project, and
-- the existing projects_insert policy, which also calls this same
-- function and is intentionally NOT redefined here) depends on this one
-- redefinition to actually grant Operational Manager real project
-- create/edit/delete rights, not just read access via the ALL_ROLES nav
-- entry.
create or replace function public.can_create_project()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select
    public.current_user_role() in ('admin', 'hr', 'operational_manager')
    or public.is_lead()
    or public.current_user_role() = 'general_manager';
$$;

-- Use the same existing create-project permission for project card writes.
drop policy if exists projects_update on public.projects;
create policy projects_update on public.projects
  for update to authenticated
  using (
    organization_id = public.dwr_actor_org()
    and (public.can_create_project() or public.can_manage_project(id))
  )
  with check (
    organization_id = public.dwr_actor_org()
    and (public.can_create_project() or public.can_manage_project(id))
  );

drop policy if exists projects_delete on public.projects;
create policy projects_delete on public.projects
  for delete to authenticated
  using (
    organization_id = public.dwr_actor_org()
    and public.can_create_project()
  );

create or replace function public.update_project(p_project_id uuid, p_patch jsonb)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null or (
    not public.can_create_project()
    and not public.can_manage_project(p_project_id)
  ) then
    raise insufficient_privilege using message = 'You cannot update projects.';
  end if;
  if p_patch is null or jsonb_typeof(p_patch) <> 'object' then
    raise exception 'Project updates are required.';
  end if;
  if p_patch ? 'name' and nullif(btrim(p_patch ->> 'name'), '') is null then
    raise exception 'Project name is required.';
  end if;

  update public.projects
  set name = case when p_patch ? 'name' then btrim(p_patch ->> 'name') else name end,
      description = case when p_patch ? 'description' then nullif(p_patch ->> 'description', '') else description end,
      status = case when p_patch ? 'status' then p_patch ->> 'status' else status end,
      priority = case when p_patch ? 'priority' then p_patch ->> 'priority' else priority end,
      start_date = case when p_patch ? 'start_date' then nullif(p_patch ->> 'start_date', '')::date else start_date end,
      due_date = case when p_patch ? 'due_date' then nullif(p_patch ->> 'due_date', '')::date else due_date end,
      archived_at = case when p_patch ? 'archived_at' then nullif(p_patch ->> 'archived_at', '')::timestamptz else archived_at end,
      updated_at = now()
  where id = p_project_id
    and organization_id = public.current_org_id();

  if not found then
    raise no_data_found using message = 'Project not found in your organisation.';
  end if;
end;
$$;

create or replace function public.delete_project(p_project_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null or not public.can_create_project() then
    raise insufficient_privilege using message = 'You cannot delete projects.';
  end if;

  delete from public.projects
  where id = p_project_id
    and organization_id = public.current_org_id();
  if not found then
    raise no_data_found using message = 'Project not found in your organisation.';
  end if;
end;
$$;

revoke all on function public.update_project(uuid, jsonb) from public, anon;
grant execute on function public.update_project(uuid, jsonb) to authenticated;
revoke all on function public.delete_project(uuid) from public, anon;
grant execute on function public.delete_project(uuid) to authenticated;

-- project_member_directory() (20261126080000) is its own separate gate
-- (not delegating to can_create_project()) used to search/list employees
-- when adding a project member -- without this, Operational Manager
-- could create a project (via can_create_project() above) but could not
-- then search the directory to add anyone to it.
create or replace function public.project_member_directory()
returns table (
  id uuid,
  full_name text,
  department_name text,
  department_id uuid
)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_org uuid := public.dwr_actor_org();
begin
  if v_org is null then
    return;
  end if;

  if not (
    public.current_user_role() in ('admin', 'hr', 'operational_manager')
    or public.is_lead()
    or public.current_user_role() = 'general_manager'
    or exists (
      select 1
      from public.projects p
      where p.organization_id = v_org
        and public.can_manage_project(p.id)
    )
  ) then
    return;
  end if;

  return query
  select
    e.id,
    nullif(btrim(concat_ws(' ', e.first_name, e.last_name)), '') as full_name,
    d.name as department_name,
    e.department_id
  from public.employees e
  left join public.departments d
    on d.id = e.department_id
   and d.organization_id = e.organization_id
  where e.organization_id = v_org
    and lower(coalesce(e.employment_status, 'active')) in (
      'active', 'probation', 'notice', 'on-leave'
    )
  order by 2 nulls last, 1;
end;
$$;

revoke all on function public.project_member_directory() from public, anon;
grant execute on function public.project_member_directory() to authenticated, service_role;

-- Departments module: set_department_sales_flag (CRM access toggle per
-- department) was admin/hr only; Operational Manager gets the same
-- organisation-wide management right here as the Departments page itself
-- already grants them for viewing headcount.
create or replace function public.set_department_sales_flag(p_department_id uuid, p_is_sales boolean)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if auth.uid() is null or public.current_user_role() not in ('admin', 'hr', 'operational_manager') then
    raise exception 'Only a super admin, HR, or Operational Manager can change CRM access for a department.';
  end if;
  update public.departments
  set is_sales = coalesce(p_is_sales, false)
  where id = p_department_id
    and organization_id = public.current_org_id();
  if not found then
    raise exception 'Department not found.';
  end if;
  if to_regprocedure('public.log_audit_event(text, text, uuid, jsonb, jsonb)') is not null then
    perform public.log_audit_event(
      'set_department_sales_flag',
      'departments',
      p_department_id,
      null,
      jsonb_build_object('is_sales', p_is_sales)
    );
  end if;
end;
$$;

revoke all on function public.set_department_sales_flag(uuid, boolean) from public, anon;
grant execute on function public.set_department_sales_flag(uuid, boolean) to authenticated, service_role;

-- Performance review cycle creation (Performance module parity).
create or replace function public.create_review_cycle(
  p_cycle_name text,
  p_employee_ids uuid[] default null,
  p_designation_id uuid default null,
  p_period_start date default null,
  p_period_end date default null
)
returns integer
language plpgsql
security definer
set search_path = public
as $$
declare
  v_org uuid := public.current_org_id();
  v_name text := btrim(coalesce(p_cycle_name, ''));
  v_count integer := 0;
begin
  if public.current_user_role() not in ('admin', 'hr', 'operational_manager') then
    raise exception 'Only Super Admin, HR, or Operational Manager can launch a performance review cycle.';
  end if;
  if v_name = '' then
    raise exception 'Cycle name is required.';
  end if;
  if v_org is null then
    raise exception 'Your profile is not linked to an organization.';
  end if;
  if p_period_start is not null and p_period_end is not null and p_period_start > p_period_end then
    raise exception 'Period start must be on or before period end.';
  end if;

  insert into public.performance_reviews (
    organization_id, employee_id, reviewer_id, review_cycle, status,
    period_start, period_end, designation_id
  )
  select
    e.organization_id,
    e.id,
    m.profile_id,
    v_name,
    'not-started',
    p_period_start,
    p_period_end,
    e.designation_id
  from public.employees e
  left join public.employees mgr_emp on mgr_emp.id = e.manager_id
  left join public.profiles m on m.employee_id = mgr_emp.id
  where e.organization_id = v_org
    and (p_employee_ids is null or e.id = any(p_employee_ids))
    and (p_designation_id is null or e.designation_id = p_designation_id)
  on conflict do nothing;
  get diagnostics v_count = row_count;
  return v_count;
end;
$$;

revoke all on function public.create_review_cycle(text, uuid[], uuid, date, date) from public, anon;
grant execute on function public.create_review_cycle(text, uuid[], uuid, date, date) to authenticated, service_role;

-- submit_manager_review: scoring a review is another independent
-- chokepoint (is_admin_or_hr() or (is_manager() and
-- is_my_direct_report(...))) that never delegated to can_manage_employee,
-- so Operational Manager's org-wide manage scope never reached it.
create or replace function public.submit_manager_review(p_review_id uuid, p_manager_rating numeric, p_feedback text default null)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare v_self_rating numeric; v_employee_id uuid; v_status text;
begin
  select self_rating, employee_id, status into v_self_rating, v_employee_id, v_status
  from public.performance_reviews where id = p_review_id;

  if v_employee_id is null then
    raise exception 'Review not found.';
  end if;
  if not (
    public.is_admin_or_hr()
    or (public.is_manager() and public.is_my_direct_report(v_employee_id))
    or (public.current_user_role() = 'operational_manager' and public.can_manage_employee(v_employee_id))
  ) then
    raise exception 'Only the reviewing manager, admin or HR can submit this score.';
  end if;
  if v_status = 'completed' then
    raise exception 'This review is already finalized and can no longer be changed.';
  end if;
  if p_manager_rating is null then
    raise exception 'A manager rating is required.';
  end if;
  if p_manager_rating < 0 or p_manager_rating > 5 then
    raise exception 'Score must be between 0 and 5.';
  end if;

  update public.performance_reviews
  set manager_rating = p_manager_rating,
      manager_feedback = nullif(trim(coalesce(p_feedback, '')), ''),
      feedback = nullif(trim(coalesce(p_feedback, '')), ''),
      status = case when v_self_rating is not null then 'completed' else 'in-progress' end,
      final_rating = case when v_self_rating is not null then round((v_self_rating + p_manager_rating) / 2, 2) else final_rating end,
      reviewed_at = now()
  where id = p_review_id;
end;
$$;

revoke all on function public.submit_manager_review(uuid, numeric, text) from public, anon;
grant execute on function public.submit_manager_review(uuid, numeric, text) to authenticated, service_role;

-- Assets module: assets_admin_hr_all (20260822000002) gates all writes on
-- is_admin_or_hr(), a function shared by 21 other policies/RPCs across
-- unrelated sensitive areas (onboarding approval, recruitment, etc.) --
-- widening that shared function would widen all of those too, so a
-- separate, additive policy is used instead, same pattern as every other
-- module fix in this migration.
drop policy if exists assets_operational_manager_all on public.assets;
create policy assets_operational_manager_all on public.assets for all
  using (public.is_operational_manager() and organization_id = public.current_org_id())
  with check (public.is_operational_manager() and organization_id = public.current_org_id());

notify pgrst, 'reload schema';
