create or replace function public.list_project_members(p_project_id uuid)
returns table (
  id uuid,
  project_id uuid,
  employee_id uuid,
  role_in_project text,
  added_at timestamptz,
  full_name text,
  avatar_url text
)
language plpgsql
stable
security definer
set search_path = public
as $$
declare
  v_organization_id uuid;
begin
  if auth.uid() is null then
    raise insufficient_privilege using message = 'Sign in to view project members.';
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
  if not (
    public.is_project_member(p_project_id)
    or public.can_manage_project(p_project_id)
    or public.current_user_role() in ('admin', 'hr')
    or public.is_lead()
  ) then
    raise insufficient_privilege using message = 'You do not have access to this project.';
  end if;

  return query
  select rows.id, rows.project_id, rows.employee_id, rows.role_in_project,
         rows.added_at, rows.full_name, rows.avatar_url
  from (
    select m.id, m.project_id, m.employee_id,
           case when p.owner_id = m.employee_id then 'owner'::text else m.role_in_project end,
           m.added_at,
           coalesce(nullif(concat_ws(' ', nullif(btrim(e.first_name), ''), nullif(btrim(e.last_name), '')), ''), 'Employee') as full_name,
           profile.avatar_url
    from public.project_members m
    join public.projects p on p.id = m.project_id
    join public.employees e on e.id = m.employee_id
    left join public.profiles profile on profile.id = e.profile_id
    where m.project_id = p_project_id

    union all

    select coalesce(m.id, p.owner_id), p.id, p.owner_id, 'owner'::text, p.created_at,
           coalesce(nullif(concat_ws(' ', nullif(btrim(e.first_name), ''), nullif(btrim(e.last_name), '')), ''), 'Employee'),
           profile.avatar_url
    from public.projects p
    join public.employees e on e.id = p.owner_id
    left join public.profiles profile on profile.id = e.profile_id
    left join public.project_members m
      on m.project_id = p.id and m.employee_id = p.owner_id
    where p.id = p_project_id
      and p.owner_id is not null
      and m.id is null
  ) as rows
  order by rows.added_at, rows.role_in_project = 'owner' desc;
end;
$$;

revoke all on function public.list_project_members(uuid) from public, anon;
grant execute on function public.list_project_members(uuid) to authenticated;

NOTIFY pgrst, 'reload schema';
