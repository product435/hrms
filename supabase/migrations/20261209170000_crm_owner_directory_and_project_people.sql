-- Fix 1: CRM salespeople dropdown (crm_owner_directory) listed people who
-- are not actually sales staff (an Operational Manager assigned to a
-- CRM-enabled department) and at least one ex-employee (exit_date in the
-- past, independent of whatever employment_status value their row
-- currently holds). Confirmed root cause by reading the live function
-- (20261209160000_operational_manager_payroll_crm_read.sql): it already
-- filters by employment_status and department is_sales (the same
-- is_sales-based rule is_sales_member()/crm_can_write() use elsewhere for
-- "is this person sales staff"), but:
--   (a) it never excludes org-management roles (admin, hr,
--       general_manager, operational_manager) who can be assigned to a
--       CRM-visible department (e.g. "All Departments") without actually
--       being salespeople, and
--   (b) it never checks exit_date, only employment_status -- a row whose
--       employment_status was never updated to a terminal value but
--       whose exit_date is in the past still passed.
-- This migration ONLY tightens the row filter inside crm_owner_directory
-- (reusing is_operational_manager(), the existing role helper) -- it does
-- not touch has_crm_access()/crm_can_manage_all()/crm_can_write() or any
-- RLS policy, and it does not delete or hide any crm_leads/crm_deals data:
-- existing records still show their real owner_id/owner name wherever
-- they are already displayed outside this one dropdown -- this migration
-- only narrows who appears as a SELECTABLE option in it.
--
-- Fix 2: Project Tasks tab (and Overview/Updates) showed "Unknown" for
-- assignee/owner/author names. Confirmed same root cause as the already-
-- fixed Members tab (20261209140000/20261209150000_project_detail_rpcs.sql):
-- listProjectTasks/listProjects/listProjectMessages select a raw
-- PostgREST join to public.employees (assignee:employees!tasks_assigned_to_fkey(...)
-- etc.), which depends on the CALLER's own employees-table RLS to resolve
-- -- the read-only-employees restrictive policies
-- (20261209110000_operational_manager_access.sql) and ordinary org-scoping
-- for everyone else block that embedded join for anyone who cannot
-- otherwise see the assignee's employees row, so the joined object comes
-- back null and personName() falls back to "Unknown". Fixed the same way
-- Members was fixed: a new SECURITY DEFINER RPC,
-- project_people_directory(p_project_id), that checks the CALLER has
-- access to that specific project (reusing is_project_member()/
-- can_manage_project()/admin-hr/is_lead(), the exact same check
-- list_project_members() already uses) and then returns id/full_name/
-- avatar_url (never email, phone, or salary) for every employee
-- referenced by that project: members, the project owner, every task's
-- assignee and creator, and every message's author. Uses profiles.avatar_url
-- (not employees.avatar_url, which 20261209150000 already found to be the
-- wrong/non-existent column to join on for this).
--
-- This file is written to disk only. It is NOT executed, pushed, or
-- applied by Claude Code -- run it yourself (`supabase db push`) after
-- reviewing it. Per your instruction, no existing migration file is
-- edited; this is new, additive SQL only.

-- ---------------------------------------------------------------------------
-- Fix 1: crm_owner_directory
-- ---------------------------------------------------------------------------

create or replace function public.crm_owner_directory()
returns table (id uuid, full_name text, department_name text)
language sql
stable
security definer
set search_path = public
as $$
  select
    e.id,
    nullif(btrim(concat_ws(' ', e.first_name, e.last_name)), ''),
    case when public.is_operational_manager() then null else d.name end
  from public.employees e
  left join public.departments d on d.id = e.department_id
  where public.has_crm_access()
    and e.organization_id = public.current_org_id()
    -- Active only: the existing status check, PLUS an independent
    -- exit_date check -- a row whose exit_date has already passed is
    -- excluded even if employment_status was never updated to match.
    and lower(coalesce(e.employment_status, 'active')) in ('active', 'probation', 'notice', 'on-leave')
    and (e.exit_date is null or e.exit_date > current_date)
    -- Sales staff only: the same is_sales department rule used
    -- everywhere else in CRM (own department, or heading a sales
    -- department), with the four org-management roles explicitly
    -- excluded -- being assigned to a CRM-visible department (e.g. "All
    -- Departments") does not make an Operational Manager, Admin, HR, or
    -- General Manager a salesperson.
    and (
      d.is_sales
      or exists (
        select 1 from public.departments h
        where h.manager_id = e.id and h.is_sales and h.organization_id = e.organization_id
      )
    )
    and not exists (
      select 1
      from public.profiles p
      where p.id = e.profile_id
        and p.role in ('admin', 'hr', 'general_manager', 'operational_manager')
    )
    and (
      public.current_user_role() <> 'team_lead'
      or e.id = any (public.crm_team_member_ids())
    )
  order by 2 nulls last;
$$;

grant execute on function public.crm_owner_directory() to authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Fix 2: project_people_directory
-- ---------------------------------------------------------------------------

create or replace function public.project_people_directory(p_project_id uuid)
returns table (id uuid, full_name text, avatar_url text)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_organization_id uuid;
begin
  if auth.uid() is null then
    raise insufficient_privilege using message = 'Sign in to view project people.';
  end if;

  select p.organization_id into v_organization_id
  from public.projects p
  where p.id = p_project_id;
  if not found then
    raise no_data_found using message = 'Project not found.';
  end if;
  if v_organization_id is distinct from public.current_org_id() then
    raise insufficient_privilege using message = 'Project is outside your organisation.';
  end if;

  -- Same project-access check list_project_members() already uses --
  -- never org-wide; only someone who can already see this specific
  -- project gets any names back.
  if not (
    public.is_project_member(p_project_id)
    or public.can_manage_project(p_project_id)
    or public.current_user_role() in ('admin', 'hr')
    or public.is_lead()
  ) then
    raise insufficient_privilege using message = 'You do not have access to this project.';
  end if;

  return query
  select distinct
    e.id,
    coalesce(nullif(concat_ws(' ', nullif(btrim(e.first_name), ''), nullif(btrim(e.last_name), '')), ''), 'Employee') as full_name,
    profile.avatar_url
  from public.employees e
  left join public.profiles profile on profile.id = e.profile_id
  where e.id in (
    -- Project members (including the owner, via list_project_members'
    -- own union-all shape).
    select m.employee_id from public.project_members m where m.project_id = p_project_id
    union
    select p.owner_id from public.projects p where p.id = p_project_id and p.owner_id is not null
    -- Every task's assignee and creator.
    union
    select t.assigned_to from public.tasks t where t.project_id = p_project_id
    union
    select t.assigned_by from public.tasks t where t.project_id = p_project_id and t.assigned_by is not null
    -- Every message's author.
    union
    select msg.author_id from public.project_messages msg
    where msg.project_id = p_project_id and msg.author_id is not null
  );
end;
$$;

revoke all on function public.project_people_directory(uuid) from public, anon;
grant execute on function public.project_people_directory(uuid) to authenticated;

NOTIFY pgrst, 'reload schema';
