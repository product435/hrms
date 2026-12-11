import {
  Activity,
  BadgeIndianRupee,
  Bell,
  Briefcase,
  BriefcaseBusiness,
  Building2,
  CalendarCheck,
  CalendarClock,
  ChartBar,
  ClipboardList,
  FileText,
  Gauge,
  Handshake,
  LayoutDashboard,
  LaptopMinimal,
  LifeBuoy,
  Megaphone,
  Receipt,
  Settings,
  ShieldCheck,
  Sparkles,
  Target,
  UserPlus,
  Users,
} from "lucide-react";
import { ATTENDANCE_ROUTE_ROLES } from "@/lib/nav-fragments/attendance";
import { kraEmployeeLabelOverrides, kraNavItem } from "@/lib/nav-fragments/kra";
import { projectsNavItem } from "@/lib/nav-fragments/projects";
import { workNavItem } from "@/lib/nav-fragments/work";
import { ALL_ROLES, ORG_OVERVIEW_ROLES, STAFF_ROLES } from "@/lib/roles";
import type { Role } from "@/types";

export interface NavItem {
  label: string;
  to: string;
  icon: typeof Users;
  roles: Role[];
  badge?: string;
  /** Extra access check beyond the role list. "crm": sales team, Super Admin, General Manager. */
  requires?: "crm";
}

export interface NavAccess {
  crm?: boolean;
}

export interface NavSection {
  title: string;
  items: NavItem[];
}

const ALL: Role[] = ALL_ROLES;

export const navSections: NavSection[] = [
  {
    title: "Overview",
    items: [
      { label: "Dashboard", to: "/", icon: Gauge, roles: ALL },
      {
        label: "Org Overview",
        to: "/org-overview",
        icon: LayoutDashboard,
        roles: ORG_OVERVIEW_ROLES,
      },
      { label: "Announcements", to: "/announcements", icon: Megaphone, roles: ALL },
      { label: "Notifications", to: "/notifications", icon: Bell, roles: ALL },
    ],
  },
  {
    title: "People",
    items: [
      {
        label: "Employees",
        to: "/employees",
        icon: Users,
        roles: STAFF_ROLES,
      },
      {
        label: "Departments",
        to: "/departments",
        icon: Building2,
        roles: ["admin", "dept_head", "operational_manager"],
      },
      {
        label: "Designations",
        to: "/designations",
        icon: BriefcaseBusiness,
        roles: ["admin", "operational_manager"],
      },
      { label: "Onboarding", to: "/onboarding", icon: UserPlus, roles: ["admin", "hr"] },
      { label: "Recruitment", to: "/recruitment", icon: Briefcase, roles: ["admin", "hr"] },
    ],
  },
  {
    title: "Time & Attendance",
    items: [
      {
        label: "Attendance",
        to: "/attendance",
        icon: CalendarCheck,
        roles: ATTENDANCE_ROUTE_ROLES,
      },
      workNavItem,
      // Not one of Operational Manager's 20 permitted modules.
      {
        label: "Shifts",
        to: "/shifts",
        icon: CalendarClock,
        roles: ["admin", "general_manager", "hr", "dept_head", "team_lead"],
      },
      { label: "Leave", to: "/leave", icon: ClipboardList, roles: ALL },
    ],
  },
  {
    title: "Compensation",
    items: [
      {
        label: "Payroll",
        to: "/payroll",
        icon: BadgeIndianRupee,
        roles: ["admin", "hr", "employee", "team_lead", "operational_manager"],
      },
      { label: "Expenses", to: "/expenses", icon: Receipt, roles: ALL },
    ],
  },
  {
    title: "Sales",
    items: [{ label: "CRM", to: "/crm", icon: Handshake, roles: ALL, requires: "crm" }],
  },
  {
    title: "Growth",
    items: [
      { label: "Goals", to: "/goals", icon: Target, roles: ALL },
      { label: "Performance", to: "/performance", icon: ChartBar, roles: ALL },
      kraNavItem,
      // Not one of Operational Manager's 20 permitted modules -- excluded
      // explicitly; every other STAFF_ROLES member keeps this unchanged.
      {
        label: "AI Insights",
        to: "/insights",
        icon: Sparkles,
        roles: ["admin", "general_manager", "hr", "dept_head", "team_lead"],
      },
    ],
  },
  {
    title: "Workplace",
    items: [
      projectsNavItem,
      { label: "Assets", to: "/assets", icon: LaptopMinimal, roles: ALL },
      // Not one of Operational Manager's 20 permitted modules.
      {
        label: "Documents",
        to: "/documents",
        icon: FileText,
        roles: ["admin", "general_manager", "hr", "dept_head", "team_lead", "employee"],
      },
      // Not one of Operational Manager's 20 permitted modules.
      {
        label: "HR Helpdesk",
        to: "/helpdesk",
        icon: LifeBuoy,
        roles: ["admin", "general_manager", "hr", "dept_head", "team_lead", "employee"],
      },
    ],
  },
  {
    title: "Administration",
    items: [
      { label: "Role management", to: "/roles", icon: ShieldCheck, roles: ["admin"] },
      { label: "Reports & Analytics", to: "/reports", icon: ChartBar, roles: STAFF_ROLES },
      {
        label: "Activity History",
        to: "/audit",
        icon: Activity,
        roles: ["admin", "hr", "operational_manager"],
      },
      { label: "Settings", to: "/settings", icon: Settings, roles: STAFF_ROLES },
    ],
  },
];

export function navForRole(role: Role, access: NavAccess = {}): NavSection[] {
  return navSections
    .map((section) => ({
      ...section,
      items: section.items.filter(
        (item) => item.roles.includes(role) && (item.requires !== "crm" || access.crm === true),
      ),
    }))
    .filter((section) => section.items.length > 0);
}

/** Employee-facing labels: the same routes read differently for self-service. */
export const employeeLabelOverrides: Record<string, string> = {
  "/attendance": "My Attendance",
  "/leave": "My Leave",
  "/payroll": "My Payroll",
  "/assets": "My Assets",
  "/documents": "My Documents",
  "/goals": "My Goals",
  "/performance": "My Performance",
  "/expenses": "My Expenses",
  "/helpdesk": "My Requests",
  ...kraEmployeeLabelOverrides,
};

export const leadLabelOverrides: Record<string, string> = {
  "/employees": "My Team",
  "/leave": "Leave approvals",
  "/documents": "Team Documents",
  "/payroll": "My Payroll",
};

export const deptHeadLabelOverrides: Record<string, string> = {
  ...leadLabelOverrides,
  "/employees": "My Department",
  "/documents": "Department Documents",
};
