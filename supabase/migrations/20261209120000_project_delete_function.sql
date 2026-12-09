create or replace function public.delete_project(p_project_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_organization_id uuid;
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
  delete from public.project_members where project_id = p_project_id;
  delete from public.projects
  where id = p_project_id and organization_id = v_organization_id;
end;
$$;

revoke all on function public.delete_project(uuid) from public, anon;
grant execute on function public.delete_project(uuid) to authenticated;

NOTIFY pgrst, 'reload schema';
