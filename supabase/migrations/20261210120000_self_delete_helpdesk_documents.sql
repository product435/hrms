-- Employee self-delete for "My Requests" (HR Helpdesk) and "My Documents".
--
-- Confirmed by reading the latest live policies (grep across every
-- migration file, latest redefinition wins):
--   * documents:        documents_self_select, documents_self_insert,
--                        documents_manager_view_team/lead select -- but no
--                        delete policy at all, for anyone, self or admin/hr.
--   * helpdesk_tickets: helpdesk_tickets_self_select, _self_insert,
--                        _lead_select, _lead_update, and
--                        helpdesk_tickets_admin_hr_all (which already
--                        covers admin/hr delete via its "for all") -- but
--                        no self-delete policy for the employee's own
--                        ticket.
--
-- No soft-delete column exists on either table (confirmed: neither
-- 20260818000000_kinetix_hrms.sql's nor
-- 20260831000001_reconcile_tracked_schema_with_live.sql's CREATE TABLE has
-- a deleted_at/is_deleted column), and the one existing delete precedent
-- in this codebase (deleteAnnouncement, workplaceService.ts) is a real
-- hard delete -- so this does the same, consistent with "if the project
-- already uses soft delete, use it" (it doesn't, here).
--
-- Storage: an employee deleting their own uploaded file is already
-- authorized by the existing employee_documents_delete policy on
-- storage.objects (20260821000003_employee_documents_storage.sql) --
-- no storage policy change needed, only the documents TABLE ROW lacked a
-- delete policy.
--
-- This file is written to disk only. It is NOT executed, pushed, or
-- applied by Claude Code -- run it yourself after reviewing it.

drop policy if exists documents_self_delete on public.documents;
create policy documents_self_delete on public.documents for delete
  using (employee_id = current_employee_id());

drop policy if exists helpdesk_tickets_self_delete on public.helpdesk_tickets;
create policy helpdesk_tickets_self_delete on public.helpdesk_tickets for delete
  using (employee_id = current_employee_id());

notify pgrst, 'reload schema';
