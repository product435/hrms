-- Employee self-delete for their own complaint, in the "My Profile" ->
-- Complaints tab.
--
-- Confirmed by reading 20260822000022_employee_complaints.sql (the only
-- migration that defines policies on this table; later migrations only
-- reference it in an unrelated helper, never redefine its policies):
-- employee_complaints has employee_complaints_self_select,
-- _self_insert, and employee_complaints_admin_hr_all (which already
-- covers admin/hr delete via its "for all") -- but no self-delete policy
-- for the employee's own complaint.
--
-- No soft-delete column exists on this table, and the one existing
-- delete precedent in this codebase (deleteAnnouncement /
-- deleteTicket / deleteDocument, workplaceService.ts) is a real hard
-- delete -- same here, for consistency.
--
-- This file is written to disk only. It is NOT executed, pushed, or
-- applied by Claude Code -- run it yourself after reviewing it.

drop policy if exists employee_complaints_self_delete on public.employee_complaints;
create policy employee_complaints_self_delete on public.employee_complaints for delete
  using (employee_id = current_employee_id());

notify pgrst, 'reload schema';
