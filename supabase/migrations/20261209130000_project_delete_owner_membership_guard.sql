create or replace function public.project_members_guard()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_open int;
  v_owner uuid;
begin
  if tg_op = 'INSERT' then
    if not exists (
      select 1 from public.projects p
      join public.employees e on e.id = new.employee_id
      where p.id = new.project_id and p.organization_id = e.organization_id
    ) then
      raise exception 'Employee is not in this project''s organisation.';
    end if;
    new.added_by := coalesce(new.added_by, public.current_employee_id());
    return new;
  elsif tg_op = 'UPDATE' then
    if new.project_id is distinct from old.project_id
       or new.employee_id is distinct from old.employee_id then
      raise exception 'Project and employee cannot be changed on a membership.';
    end if;
    select owner_id into v_owner from public.projects where id = old.project_id;
    if old.employee_id = v_owner and new.role_in_project <> 'owner' then
      raise exception 'The project owner must keep the owner role. Transfer ownership first.';
    end if;
    return new;
  else
    -- Skip membership checks only while the whole project is being deleted.
    if current_setting('app.deleting_project', true) = 'on' then
      return old;
    end if;

    select owner_id into v_owner from public.projects where id = old.project_id;
    if not found then
      return old;
    end if;
    if old.employee_id = v_owner then
      raise exception 'The project owner cannot be removed. Transfer ownership first.';
    end if;
    select count(*) into v_open
    from public.tasks t
    where t.project_id = old.project_id
      and t.assigned_to = old.employee_id
      and t.status <> 'done';
    if v_open > 0 then
      raise exception 'Cannot remove this member: % open task(s) are still assigned to them. Reassign or complete them first.', v_open;
    end if;
    return old;
  end if;
end;
$$;

create or replace function public.delete_project(p_project_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_organization_id uuid;
  v_previous_deleting_project text := current_setting('app.deleting_project', true);
begin
  if auth.uid() is null then
    raise insufficient_privilege using message = 'Sign in to delete projects.';
  end if;

  select organization_id into v_organization_id
  from public.projects
  where id = p_project_id
  for update;

  if not found then
    raise no_data_found using message = 'Project not found.';
  end if;
  if v_organization_id is distinct from public.current_org_id() then
    raise insufficient_privilege using message = 'Project is outside your organisation.';
  end if;
  if not coalesce(public.can_create_project(), false)
     and not coalesce(public.can_manage_project(p_project_id), false) then
    raise insufficient_privilege using message = 'You do not have permission to delete this project.';
  end if;

  update public.tasks set project_id = null where project_id = p_project_id;
  delete from public.project_messages where project_id = p_project_id;
  perform set_config('app.deleting_project', 'on', true);
  delete from public.project_members where project_id = p_project_id;
  perform set_config('app.deleting_project', coalesce(v_previous_deleting_project, ''), true);
  delete from public.projects
  where id = p_project_id and organization_id = v_organization_id;
end;
$$;

revoke all on function public.delete_project(uuid) from public, anon;
grant execute on function public.delete_project(uuid) to authenticated;

NOTIFY pgrst, 'reload schema';
