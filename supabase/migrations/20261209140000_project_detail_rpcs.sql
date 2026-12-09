drop function if exists public.update_project(uuid, jsonb);

create function public.update_project(p_project_id uuid, p_patch jsonb)
returns public.projects
language plpgsql
security definer
set search_path = public
as $$
declare
  v_project public.projects;
  v_old_owner_id uuid;
begin
  if auth.uid() is null then
    raise insufficient_privilege using message = 'Sign in to update projects.';
  end if;
  if p_patch is null or jsonb_typeof(p_patch) <> 'object' then
    raise exception 'Project updates must be an object.';
  end if;
  if p_patch ? 'name' and nullif(btrim(p_patch ->> 'name'), '') is null then
    raise exception 'Project name is required.';
  end if;

  select p.owner_id into v_old_owner_id
  from public.projects p
  where p.id = p_project_id
    and p.organization_id = public.current_org_id()
  for update;
  if not found then
    raise no_data_found using message = 'Project not found in your organisation.';
  end if;
  if not coalesce(public.can_create_project(), false)
     and not coalesce(public.can_manage_project(p_project_id), false) then
    raise insufficient_privilege using message = 'You do not have permission to update this project.';
  end if;

  update public.projects
  set name = case when p_patch ? 'name' then btrim(p_patch ->> 'name') else name end,
      description = case when p_patch ? 'description' then nullif(btrim(p_patch ->> 'description'), '') else description end,
      status = case when p_patch ? 'status' and p_patch ->> 'status' <> 'archived' then p_patch ->> 'status' else status end,
      priority = case when p_patch ? 'priority' then p_patch ->> 'priority' else priority end,
      start_date = case when p_patch ? 'start_date' then nullif(p_patch ->> 'start_date', '')::date else start_date end,
      due_date = case when p_patch ? 'due_date' then nullif(p_patch ->> 'due_date', '')::date else due_date end,
      archived_at = case
        when p_patch ? 'archived_at' then nullif(p_patch ->> 'archived_at', '')::timestamptz
        when p_patch ->> 'status' = 'archived' then coalesce(archived_at, now())
        else archived_at
      end,
      owner_id = case when p_patch ? 'owner_id' then nullif(p_patch ->> 'owner_id', '')::uuid else owner_id end,
      updated_at = now()
  where id = p_project_id
    and organization_id = public.current_org_id()
  returning * into v_project;

  if not found then
    raise no_data_found using message = 'Project not found in your organisation.';
  end if;

  if v_old_owner_id is distinct from v_project.owner_id and v_old_owner_id is not null then
    update public.project_members
    set role_in_project = 'contributor'
    where project_id = p_project_id
      and employee_id = v_old_owner_id
      and role_in_project = 'owner';
  end if;

  return v_project;
end;
$$;

revoke all on function public.update_project(uuid, jsonb) from public, anon;
grant execute on function public.update_project(uuid, jsonb) to authenticated;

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
           e.avatar_url
    from public.project_members m
    join public.projects p on p.id = m.project_id
    join public.employees e on e.id = m.employee_id
    where m.project_id = p_project_id

    union all

    select coalesce(m.id, p.owner_id), p.id, p.owner_id, 'owner'::text, p.created_at,
           coalesce(nullif(concat_ws(' ', nullif(btrim(e.first_name), ''), nullif(btrim(e.last_name), '')), ''), 'Employee'),
           e.avatar_url
    from public.projects p
    join public.employees e on e.id = p.owner_id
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
