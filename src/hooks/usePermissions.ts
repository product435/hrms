import { useSession } from "@/hooks/useSession";
import { isLeadRole } from "@/lib/roles";
import type { CrmAccess } from "@/types";

const NO_CRM_ACCESS: CrmAccess = {
  hasAccess: false,
  canWrite: false,
  canManageAll: false,
  isSalesMember: false,
};

export function usePermissions() {
  const session = useSession();
  const { role } = session;
  const isSuperAdmin = role === "admin";
  const isGeneralManager = role === "general_manager";
  const isHr = role === "hr";
  const isDeptHead = role === "dept_head";
  const isTeamLead = role === "team_lead";
  const isOperationalManager = role === "operational_manager";
  const isLead = isLeadRole(role);
  const isEmployee = role === "employee";

  return {
    ...session,
    isSuperAdmin,
    isGeneralManager,
    isHr,
    isDeptHead,
    isTeamLead,
    isOperationalManager,
    isLead,
    isEmployee,
    // Operational Manager gets the same org-wide manage/approve scope as a
    // lead, but across every department (enforced at the RLS level by
    // can_manage_employee()/can_view_employee() -- see
    // 20261209110000_operational_manager_access.sql), never payroll or
    // role/security administration.
    canManageTeam: isSuperAdmin || isHr || isLead || isOperationalManager,
    canDecideApprovals: isSuperAdmin || isHr || isGeneralManager || isLead || isOperationalManager,
    crm: session.user.crm ?? NO_CRM_ACCESS,
  };
}
