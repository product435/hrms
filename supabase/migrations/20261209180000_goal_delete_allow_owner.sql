-- My Goals: let the goal's own owner/creator delete it too.
--
-- CONFIRMED GAP: delete_goal() (20261128130000_goal_self_status_and_delete.sql)
-- already exists and is correctly wired up end to end (frontend trash
-- icon, confirm dialog, talentService.deleteGoal -> rpc('delete_goal')),
-- but its authorization check is:
--   current_user_role() in ('admin', 'hr')
--   or can_manage_employee(goal's employee_id)
-- can_manage_employee() explicitly excludes the caller's own employee id
-- (confirmed by reading 20261209110000_operational_manager_access.sql's
-- definition: "emp_id is distinct from current_employee_id()"), so a
-- goal's own owner/creator could never delete their own goal through this
-- function -- only admin, HR, or someone who manages that employee. This
-- task explicitly requires the goal owner/creator to also be able to
-- delete their own goal, which the live function does not yet allow.
--
-- Per your instruction, the OLD migration file is not edited -- this new
-- file replaces delete_goal() with the same body plus one additional,
-- narrow OR branch for self-ownership. Every other check (admin/hr
-- scope, can_manage_employee's existing scope, the information_schema
-- re-confirmation that nothing references goals by foreign key before
-- deleting) is unchanged, byte for byte.
--
-- This file is written to disk only. It is NOT executed, pushed, or
-- applied by Claude Code -- run it yourself (`supabase db push`) after
-- reviewing it.

create or replace function public.delete_goal(p_goal_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_employee_id uuid;
  v_title text;
  v_referencing_count int;
begin
  select employee_id, title into v_employee_id, v_title
  from public.goals
  where id = p_goal_id;

  if v_employee_id is null then
    raise exception 'Goal not found.';
  end if;

  if not (
    public.current_user_role() in ('admin', 'hr')
    or public.can_manage_employee(v_employee_id)
    or v_employee_id = public.current_employee_id()
  ) then
    raise exception 'Only the goal''s owner, an authorized manager, admin, or HR can delete this goal.';
  end if;

  -- Defensive, not assumed: re-confirm at the moment of deletion that no
  -- table has a foreign key pointing at goals, so a future schema change
  -- that adds one fails this with a clear error instead of silently
  -- cascading or violating a constraint.
  select count(*) into v_referencing_count
  from information_schema.table_constraints tc
  join information_schema.constraint_column_usage ccu
    on tc.constraint_name = ccu.constraint_name
  where tc.constraint_type = 'FOREIGN KEY'
    and ccu.table_name = 'goals';

  if v_referencing_count > 0 then
    raise exception 'Cannot delete: another table now references goals. Update delete_goal() to handle it explicitly before deleting.';
  end if;

  delete from public.goals where id = p_goal_id;
end;
$$;

revoke all on function public.delete_goal(uuid) from public, anon;
grant execute on function public.delete_goal(uuid) to authenticated, service_role;

NOTIFY pgrst, 'reload schema';
