import { createContext, useContext, useEffect, useMemo, useState, type ReactNode } from "react";
import { useQueryClient } from "@tanstack/react-query";
import { authService, type AuthSession } from "@/services/authService";
import type { Role, SessionUser } from "@/types";

interface SessionContextValue {
  user: SessionUser;
  role: Role;
  isAuthenticated: boolean;
  isLoading: boolean;
  signOut: (options?: {
    scope?: "global" | "local" | "others";
  }) => Promise<{ error?: { message: string } }>;
  can: (roles: Role[]) => boolean;
  refresh: () => void;
}

const SessionContext = createContext<SessionContextValue>({
  user: {
    id: "",
    name: "JeeVijay HRMS user",
    email: "",
    role: "employee",
    designation: "",
    department: "",
  },
  role: "employee",
  isAuthenticated: false,
  isLoading: true,
  signOut: async () => ({}),
  can: () => false,
  refresh: () => {},
});

export function SessionProvider({ children }: { children: ReactNode }) {
  const queryClient = useQueryClient();
  const [session, setSession] = useState<AuthSession | null>(null);
  const [isLoading, setIsLoading] = useState(true);

  useEffect(() => {
    let active = true;
    const unsubscribe = authService.onSessionChange(setSession);
    void authService
      .initialize()
      .then((nextSession) => {
        if (!active) return;
        setSession(nextSession);
        setIsLoading(false);
      })
      .catch(() => {
        if (!active) return;
        setSession(null);
        setIsLoading(false);
      });

    return () => {
      active = false;
      unsubscribe();
    };
  }, []);

  const value = useMemo<SessionContextValue>(
    () => ({
      user: session?.user ?? {
        id: "",
        name: "JeeVijay HRMS user",
        email: "",
        role: "employee",
        designation: "",
        department: "",
      },
      role: session?.user?.role ?? "employee",
      isAuthenticated: Boolean(session),
      isLoading,
      signOut: async (options) => {
        const result = await authService.signOut(options);
        if (result.error) return result;
        await queryClient.cancelQueries();
        queryClient.clear();
        setSession(null);
        return {};
      },
      can: (roles) => (session ? roles.includes(session.user.role) : false),
      refresh: () => setSession(authService.getSession()),
    }),
    [session, isLoading, queryClient],
  );

  return <SessionContext.Provider value={value}>{children}</SessionContext.Provider>;
}

// eslint-disable-next-line react-refresh/only-export-components -- hook is consumed beside the provider
export function useSession() {
  return useContext(SessionContext);
}

// eslint-disable-next-line react-refresh/only-export-components -- labels are shared with the session hook
export const ROLE_LABELS: Record<Role, string> = {
  admin: "Super Admin",
  general_manager: "General Manager",
  hr: "HR",
  dept_head: "Department Head",
  team_lead: "Team Lead",
  operational_manager: "Operational Manager",
  employee: "Employee",
};
