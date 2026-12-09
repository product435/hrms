-- Operational Managers may read org-scoped payroll information and CRM data,
-- but do not gain payroll or CRM write access.

-- Keep payroll's existing write policies unchanged; these policies are SELECT only.
drop policy if exists payroll_runs_operational_manager_select on public.payroll_runs;
create policy payroll_runs_operational_manager_select on public.payroll_runs
  for select to authenticated
  using (
    public.is_operational_manager()
    and organization_id = public.current_org_id()
  );

drop policy if exists payroll_records_operational_manager_select on public.payroll_records;
create policy payroll_records_operational_manager_select on public.payroll_records
  for select to authenticated
  using (
    public.is_operational_manager()
    and exists (
      select 1 from public.employees e
      where e.id = payroll_records.employee_id
        and e.organization_id = public.current_org_id()
    )
  );

-- CRM module access and full-organization read scope are separate from writes.
create or replace function public.has_crm_access()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select public.current_user_role() in ('admin', 'hr', 'general_manager')
    or public.is_operational_manager()
    or public.is_sales_member();
$$;

-- Preserve the pre-Operational-Manager CRM write scopes. The explicit helper
-- guard keeps OM read-only even if they are also a sales-department member.
create or replace function public.crm_can_manage_all()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select not public.is_operational_manager()
    and (
      public.current_user_role() in ('admin', 'hr')
      or (public.is_sales_member() and public.current_user_role() = 'team_lead')
    );
$$;

create or replace function public.crm_can_write()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select not public.is_operational_manager()
    and (public.current_user_role() in ('admin', 'hr') or public.is_sales_member());
$$;

grant execute on function public.has_crm_access() to authenticated, service_role;
grant execute on function public.crm_can_manage_all() to authenticated, service_role;
grant execute on function public.crm_can_write() to authenticated, service_role;

-- Core sales records: same organization-wide read scope as Admin/HR/GM,
-- while normal salespeople and team leads retain their existing scopes.
do $$
declare
  t text;
begin
  foreach t in array array['crm_accounts', 'crm_contacts', 'crm_leads', 'crm_deals', 'crm_activities']
  loop
    execute format('drop policy if exists %I on public.%I', t || '_select', t);
    execute format(
      'create policy %I on public.%I for select to authenticated using (
         organization_id = public.current_org_id()
         and public.has_crm_access()
         and (
           public.current_user_role() in (''admin'', ''hr'', ''general_manager'')
           or public.is_operational_manager()
           or (public.current_user_role() = ''team_lead'' and owner_id = any (public.crm_team_member_ids()))
           or owner_id = public.current_employee_id()
         )
       )',
      t || '_select', t
    );
  end loop;
end $$;

-- Forecasting target records retain their prior owner/team visibility, with
-- Operational Managers added to the org-wide read branch only.
drop policy if exists crm_sales_targets_select on public.crm_sales_targets;
create policy crm_sales_targets_select on public.crm_sales_targets
  for select to authenticated
  using (
    organization_id = public.current_org_id()
    and public.has_crm_access()
    and (
      owner_id is null
      or public.current_user_role() in ('admin', 'hr', 'general_manager')
      or public.is_operational_manager()
      or (public.current_user_role() = 'team_lead' and owner_id = any (public.crm_team_member_ids()))
      or owner_id = public.current_employee_id()
    )
  );

-- Calls, imports, and conversations follow the same owner/team rules.
do $$
declare
  t text;
begin
  foreach t in array array['crm_import_batches', 'crm_call_logs', 'crm_whatsapp_conversations']
  loop
    execute format('drop policy if exists %I on public.%I', t || '_select', t);
    execute format(
      'create policy %I on public.%I for select to authenticated using (
         organization_id = public.current_org_id()
         and public.has_crm_access()
         and (
           public.current_user_role() in (''admin'', ''hr'', ''general_manager'')
           or public.is_operational_manager()
           or (public.current_user_role() = ''team_lead'' and owner_id = any (public.crm_team_member_ids()))
           or owner_id = public.current_employee_id()
         )
       )',
      t || '_select', t
    );
  end loop;
end $$;

drop policy if exists crm_whatsapp_messages_select on public.crm_whatsapp_messages;
create policy crm_whatsapp_messages_select on public.crm_whatsapp_messages
  for select to authenticated
  using (
    organization_id = public.current_org_id()
    and public.has_crm_access()
    and exists (
      select 1 from public.crm_whatsapp_conversations c
      where c.id = crm_whatsapp_messages.conversation_id
        and c.organization_id = public.current_org_id()
        and (
          public.current_user_role() in ('admin', 'hr', 'general_manager')
          or public.is_operational_manager()
          or (public.current_user_role() = 'team_lead' and c.owner_id = any (public.crm_team_member_ids()))
          or c.owner_id = public.current_employee_id()
        )
    )
  );

-- The owner picker exposes IDs and names to CRM readers. Department names are
-- retained for existing Admin/HR forms and omitted for Operational Managers.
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
    and lower(coalesce(e.employment_status, 'active')) in ('active', 'probation', 'notice', 'on-leave')
    and (
      d.is_sales
      or exists (
        select 1 from public.departments h
        where h.manager_id = e.id and h.is_sales and h.organization_id = e.organization_id
      )
    )
    and (
      public.current_user_role() <> 'team_lead'
      or e.id = any (public.crm_team_member_ids())
    )
  order by 2 nulls last;
$$;

grant execute on function public.crm_owner_directory() to authenticated, service_role;

NOTIFY pgrst, 'reload schema';
