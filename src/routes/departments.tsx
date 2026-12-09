import { createFileRoute, Link } from "@tanstack/react-router";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { Building2, Plus } from "lucide-react";
import { AppLayout } from "@/components/layout/AppLayout";
import { requireAuthForPath } from "@/lib/auth-guard";
import { PageHeader } from "@/components/common/PageHeader";
import { SectionCard } from "@/components/common/SectionCard";
import { CardsSkeleton } from "@/components/common/States";
import { DistributionDonut } from "@/components/charts/DistributionDonut";
import { Button } from "@/components/ui/button";
import { Badge } from "@/components/ui/badge";
import { Tooltip, TooltipContent, TooltipTrigger } from "@/components/ui/tooltip";
import { employeeService } from "@/services/employeeService";
import { crmService } from "@/services/crmService";
import { Switch } from "@/components/ui/switch";
import { usePermissions } from "@/hooks/usePermissions";
import {
  Dialog,
  DialogContent,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { Input } from "@/components/ui/input";
import { Label } from "@/components/ui/label";
import { toast } from "sonner";
import { useState } from "react";

export const Route = createFileRoute("/departments")({
  beforeLoad: () => requireAuthForPath("/departments"),
  head: () => ({
    meta: [
      { title: "Departments & structure · JeeVijay HRMS" },
      {
        name: "description",
        content:
          "Department headcount, cost centers, open roles and designation ladders across the organisation.",
      },
      { property: "og:title", content: "Departments · JeeVijay HRMS" },
      {
        property: "og:description",
        content: "Org structure with headcount, department heads, cost centers and open roles.",
      },
    ],
  }),
  component: DepartmentsPage,
});

function DepartmentsPage() {
  const { isHr, isSuperAdmin, isGeneralManager, isOperationalManager } = usePermissions();
  const seesOrgHeadcount = isHr || isSuperAdmin || isGeneralManager || isOperationalManager;
  const canSetSalesTeam = isHr || isSuperAdmin || isOperationalManager;
  const [open, setOpen] = useState(false);
  const [name, setName] = useState("");
  const [code, setCode] = useState("");
  const queryClient = useQueryClient();
  const departments = useQuery({
    queryKey: ["departments"],
    queryFn: () => employeeService.departments(),
  });
  const create = useMutation({
    mutationFn: () => {
      if (!name.trim()) throw new Error("Department name is required.");
      return employeeService.createDepartment({ name, code });
    },
    onSuccess: () => {
      toast.success("Department created");
      setName("");
      setCode("");
      setOpen(false);
      void queryClient.invalidateQueries({ queryKey: ["departments"] });
    },
    onError: (e) =>
      toast.error("Could not create department", {
        description: e instanceof Error ? e.message : "Supabase request failed.",
      }),
  });
  const setSales = useMutation({
    mutationFn: ({ id, isSales }: { id: string; isSales: boolean }) =>
      crmService.setDepartmentSalesFlag(id, isSales),
    onSuccess: (_data, { isSales }) => {
      toast.success(isSales ? "Marked as a sales team" : "Removed from sales teams", {
        description: "Members see the CRM after their next sign-in or page refresh.",
      });
      void queryClient.invalidateQueries({ queryKey: ["departments"] });
    },
    onError: (e) =>
      toast.error("Could not change CRM access", {
        description: e instanceof Error ? e.message : "Supabase request failed.",
      }),
  });

  return (
    <AppLayout>
      <PageHeader
        eyebrow="People"
        title="Departments & structure"
        description="Headcount, ownership and hiring demand for every department and cost center."
        actions={
          <Button onClick={() => setOpen(true)}>
            <Plus className="size-4" /> New department
          </Button>
        }
      />

      <div className="grid gap-4 lg:grid-cols-[1fr_360px]">
        <div className="space-y-4">
          {departments.isLoading ? (
            <CardsSkeleton count={4} />
          ) : (
            <div className="grid gap-4 sm:grid-cols-2">
              {(departments.data ?? []).map((dept) => (
                <article key={dept.id} className="surface-card p-5">
                  <div className="flex items-start justify-between gap-3">
                    <div className="min-w-0">
                      <p className="truncate font-display text-lg font-bold">{dept.name}</p>
                      <p className="truncate text-xs text-muted-foreground">
                        Head · {dept.head} · {dept.costCenter}
                      </p>
                    </div>
                    <span className="grid size-10 shrink-0 place-items-center rounded-xl bg-primary/10 text-primary">
                      <Building2 className="size-5" />
                    </span>
                  </div>
                  <div className="mt-4 flex items-center gap-6">
                    <div>
                      <p className="text-xs uppercase tracking-[0.14em] text-muted-foreground">
                        Headcount
                      </p>
                      {seesOrgHeadcount ? (
                        <p className="font-display text-2xl font-bold">{dept.headcount}</p>
                      ) : (
                        <Tooltip>
                          <TooltipTrigger asChild>
                            <button
                              type="button"
                              className="font-display text-2xl font-bold leading-none"
                              aria-label="Only your own team is visible to you"
                            >
                              —
                            </button>
                          </TooltipTrigger>
                          <TooltipContent>Only your own team is visible to you</TooltipContent>
                        </Tooltip>
                      )}
                    </div>
                    <div>
                      <p className="text-xs uppercase tracking-[0.14em] text-muted-foreground">
                        Open roles
                      </p>
                      <p className="font-display text-2xl font-bold">{dept.openRoles}</p>
                    </div>
                  </div>
                  {canSetSalesTeam && dept.isSales !== undefined ? (
                    <div className="mt-4 flex items-center justify-between gap-3 rounded-lg border px-3 py-2">
                      <Label htmlFor={`sales-${dept.id}`} className="text-sm">
                        Sales team · CRM access
                      </Label>
                      <Switch
                        id={`sales-${dept.id}`}
                        checked={dept.isSales === true}
                        disabled={setSales.isPending}
                        onCheckedChange={(checked) =>
                          setSales.mutate({ id: dept.id, isSales: checked })
                        }
                      />
                    </div>
                  ) : dept.isSales ? (
                    <Badge className="mt-4" variant="outline">
                      Sales team · CRM
                    </Badge>
                  ) : null}
                  <div className="mt-4 flex flex-wrap gap-1.5">
                    {dept.designations.slice(0, 4).map((title) => (
                      <Badge key={title} variant="secondary" className="font-normal">
                        {title}
                      </Badge>
                    ))}
                  </div>
                  <Button asChild variant="ghost" size="sm" className="mt-4 w-full">
                    <Link to="/employees" search={{}}>
                      View team
                    </Link>
                  </Button>
                </article>
              ))}
            </div>
          )}
        </div>

        <SectionCard title="Headcount split" description="Share by department">
          {departments.data ? (
            seesOrgHeadcount ? (
              <DistributionDonut
                height={300}
                data={departments.data.map((d) => ({ name: d.name, value: d.headcount }))}
              />
            ) : (
              <p className="px-2 py-16 text-center text-sm text-muted-foreground">
                Only your own team is visible to you
              </p>
            )
          ) : (
            <div className="h-75" />
          )}
        </SectionCard>
      </div>
      <Dialog open={open} onOpenChange={setOpen}>
        <DialogContent>
          <DialogHeader>
            <DialogTitle>New department</DialogTitle>
          </DialogHeader>
          <div className="space-y-3">
            <div>
              <Label>Name</Label>
              <Input value={name} onChange={(e) => setName(e.target.value)} />
            </div>
            <div>
              <Label>Code</Label>
              <Input value={code} onChange={(e) => setCode(e.target.value)} />
            </div>
          </div>
          <DialogFooter>
            <Button variant="outline" onClick={() => setOpen(false)}>
              Cancel
            </Button>
            <Button onClick={() => create.mutate()} disabled={create.isPending}>
              {create.isPending ? "Saving…" : "Create department"}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </AppLayout>
  );
}
