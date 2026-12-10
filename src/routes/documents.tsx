import { useMemo, useRef, useState } from "react";
import { createFileRoute } from "@tanstack/react-router";
import { useMutation, useQuery, useQueryClient } from "@tanstack/react-query";
import { Eye, FileText, Trash2, Upload } from "lucide-react";
import { IconAction } from "@/components/common/IconAction";
import { AppLayout } from "@/components/layout/AppLayout";
import { PageHeader } from "@/components/common/PageHeader";
import { DataTable, type Column } from "@/components/common/DataTable";
import { FilterBar } from "@/components/common/FilterBar";
import { EmptyState, ErrorState, TableSkeleton } from "@/components/common/States";
import { Button } from "@/components/ui/button";
import { Label } from "@/components/ui/label";
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogFooter,
  DialogHeader,
  DialogTitle,
} from "@/components/ui/dialog";
import { toast } from "sonner";
import { requireAuthForPath } from "@/lib/auth-guard";
import { shortDate } from "@/lib/format";
import { usePermissions } from "@/hooks/usePermissions";
import { assertAllowedDocument, workplaceService } from "@/services/workplaceService";
import { employeeService } from "@/services/employeeService";
import type { DocumentItem } from "@/types";

const DOCUMENT_CATEGORIES = ["Identity", "Education", "Contract", "Policy", "Payroll", "Other"];
const DOCUMENT_ACCEPT =
  ".pdf,.png,.jpg,.jpeg,.webp,application/pdf,image/png,image/jpeg,image/webp";

export const Route = createFileRoute("/documents")({
  beforeLoad: () => requireAuthForPath("/documents"),
  head: () => ({
    meta: [{ title: "Documents · JeeVijay HRMS" }],
  }),
  component: DocumentsPage,
});

function DocumentsPage() {
  const { role, user, isLoading, isDeptHead, isTeamLead } = usePermissions();
  const isSelfService = role === "employee";
  const canManage = role === "admin" || role === "hr";
  const [search, setSearch] = useState("");
  const [category, setCategory] = useState("all");
  const fileInput = useRef<HTMLInputElement>(null);
  const queryClient = useQueryClient();

  const [uploadOpen, setUploadOpen] = useState(false);
  const [uploadForm, setUploadForm] = useState({ employeeId: "", category: "Other" });
  const managedFileInput = useRef<HTMLInputElement>(null);
  const [pendingFile, setPendingFile] = useState<File | null>(null);
  const employees = useQuery({
    queryKey: ["employees", "all"],
    queryFn: () => employeeService.list(),
    enabled: canManage,
  });

  const upload = useMutation({
    mutationFn: (file: File) => {
      if (!user.employeeId) throw new Error("Your employee profile is not linked.");
      return workplaceService.uploadDocument(file, user.employeeId);
    },
    onSuccess: () => {
      toast.success("Document uploaded");
      void queryClient.invalidateQueries({ queryKey: ["documents"] });
    },
    onError: (error) =>
      toast.error("Could not upload document", {
        description: error instanceof Error ? error.message : "Supabase request failed.",
      }),
  });

  const uploadForEmployee = useMutation({
    mutationFn: () => {
      if (!pendingFile) throw new Error("Choose a file to upload.");
      if (!uploadForm.employeeId) throw new Error("Select the employee this document belongs to.");
      return workplaceService.uploadDocument(
        pendingFile,
        uploadForm.employeeId,
        uploadForm.category,
      );
    },
    onSuccess: () => {
      toast.success("Document uploaded");
      setUploadOpen(false);
      setPendingFile(null);
      setUploadForm({ employeeId: "", category: "Other" });
      void queryClient.invalidateQueries({ queryKey: ["documents"] });
    },
    onError: (error) =>
      toast.error("Could not upload document", {
        description: error instanceof Error ? error.message : "Supabase request failed.",
      }),
  });

  const documents = useQuery({
    queryKey: ["documents", isSelfService ? (user.employeeId ?? user.id) : "all", search, category],
    queryFn: () =>
      isSelfService
        ? workplaceService.documentsOf(user.employeeId ?? user.id)
        : workplaceService.documents({ search, category }),
    enabled: !isLoading,
    retry: false,
  });

  const viewDocument = useMutation({
    mutationFn: async (filePath: string) => {
      // Open the tab synchronously (inside the click handler) so the browser
      // still counts it as a direct user gesture, then point it at the
      // signed URL once fetched -- fetching the URL first and calling
      // window.open() after the await is what popup blockers usually kill.
      const tab = window.open("", "_blank");
      try {
        const url = await workplaceService.getDocumentUrl(filePath);
        if (tab) tab.location.href = url;
        else window.location.href = url;
      } catch (error) {
        tab?.close();
        throw error;
      }
    },
    onError: (error) =>
      toast.error("Could not open document", {
        description: error instanceof Error ? error.message : "Try again.",
      }),
  });

  const [deleteTarget, setDeleteTarget] = useState<DocumentItem | null>(null);
  const deleteDocument = useMutation({
    mutationFn: (id: string) => workplaceService.deleteDocument(id),
    onSuccess: () => {
      toast.success("Document deleted");
      setDeleteTarget(null);
      void queryClient.invalidateQueries({ queryKey: ["documents"] });
    },
    onError: (error) =>
      toast.error("Could not delete the document", {
        description: error instanceof Error ? error.message : "Try again.",
      }),
  });

  const columns = useMemo<Column<DocumentItem>[]>(
    () => [
      {
        key: "name",
        header: "Document",
        cell: (row) => (
          <div className="min-w-0">
            <p className="truncate text-sm font-semibold">{row.name}</p>
            <p className="truncate text-xs text-muted-foreground">
              {row.owner} · {row.size}
            </p>
          </div>
        ),
      },
      {
        key: "category",
        header: "Category",
        cell: (row) => row.category,
      },
      {
        key: "uploaded",
        header: "Uploaded",
        cell: (row) => shortDate(row.uploadedOn),
      },
      {
        key: "expires",
        header: "Expires",
        cell: (row) => (row.expiresOn ? shortDate(row.expiresOn) : "—"),
      },
      {
        key: "actions",
        header: "Actions",
        align: "right",
        className: "pr-5",
        cell: (row) => {
          const isOwnDocument = row.employeeId === (user.employeeId ?? user.id);
          const canDelete = isOwnDocument || canManage;
          return (
            <div className="flex justify-end gap-1.5">
              <IconAction
                label={row.filePath ? "View" : "File not available"}
                variant="outline"
                disabled={
                  !row.filePath ||
                  (viewDocument.isPending && viewDocument.variables === row.filePath)
                }
                onClick={() => row.filePath && viewDocument.mutate(row.filePath)}
              >
                <Eye />
              </IconAction>
              {canDelete ? (
                <IconAction
                  label="Delete"
                  variant="ghost"
                  className="text-destructive hover:text-destructive"
                  disabled={deleteDocument.isPending}
                  onClick={() => setDeleteTarget(row)}
                >
                  <Trash2 />
                </IconAction>
              ) : null}
            </div>
          );
        },
      },
    ],
    [viewDocument, user, canManage, deleteDocument.isPending],
  );

  return (
    <AppLayout>
      <PageHeader
        eyebrow="Workplace"
        title={
          isSelfService
            ? "My documents"
            : isDeptHead
              ? "Department documents"
              : isTeamLead
                ? "Team documents"
                : "Document library"
        }
        description={
          isDeptHead
            ? "Documents on file for your department."
            : isTeamLead
              ? "Documents on file for your direct reports."
              : "Identity proofs, contracts, policies, and payroll documents."
        }
        actions={
          isSelfService ? (
            <>
              <input
                ref={fileInput}
                type="file"
                accept={DOCUMENT_ACCEPT}
                className="hidden"
                onChange={(event) => {
                  const file = event.target.files?.[0];
                  event.target.value = "";
                  if (!file) return;
                  try {
                    assertAllowedDocument(file);
                  } catch (error) {
                    toast.error("Could not upload document", {
                      description:
                        error instanceof Error ? error.message : "This file is not allowed.",
                    });
                    return;
                  }
                  upload.mutate(file);
                }}
              />
              <Button onClick={() => fileInput.current?.click()} disabled={upload.isPending}>
                <Upload className="size-4" /> {upload.isPending ? "Uploading…" : "Upload"}
              </Button>
            </>
          ) : canManage ? (
            <Button onClick={() => setUploadOpen(true)}>
              <Upload className="size-4" /> Upload
            </Button>
          ) : null
        }
      />

      {!isSelfService ? (
        <FilterBar
          search={search}
          onSearchChange={setSearch}
          searchPlaceholder="Search documents by name, owner or category…"
          status={category}
          onStatusChange={setCategory}
          statusLabel="Category"
          statusOptions={[
            { value: "all", label: "All categories" },
            { value: "Identity", label: "Identity" },
            { value: "Education", label: "Education" },
            { value: "Contract", label: "Contract" },
            { value: "Policy", label: "Policy" },
            { value: "Payroll", label: "Payroll" },
            { value: "Other", label: "Other" },
          ]}
        />
      ) : null}

      {documents.isLoading ? (
        <TableSkeleton />
      ) : documents.isError ? (
        <ErrorState onRetry={() => documents.refetch()} />
      ) : (documents.data ?? []).length === 0 ? (
        <EmptyState
          title="No documents"
          description="Uploaded files will be listed here."
          icon={FileText}
        />
      ) : (
        <DataTable columns={columns} data={documents.data ?? []} rowKey={(row) => row.id} />
      )}

      <Dialog
        open={uploadOpen}
        onOpenChange={(open) => {
          setUploadOpen(open);
          if (!open) setPendingFile(null);
        }}
      >
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Upload document</DialogTitle>
          </DialogHeader>
          <div className="grid gap-3">
            <div className="space-y-1">
              <Label>Employee</Label>
              <select
                className="h-10 w-full rounded-md border bg-background px-3 text-sm"
                value={uploadForm.employeeId}
                onChange={(e) => setUploadForm((prev) => ({ ...prev, employeeId: e.target.value }))}
              >
                <option value="">Select employee</option>
                {(employees.data ?? []).map((e) => (
                  <option key={e.id} value={e.id}>
                    {e.firstName} {e.lastName} ({e.code})
                  </option>
                ))}
              </select>
            </div>
            <div className="space-y-1">
              <Label>Category</Label>
              <select
                className="h-10 w-full rounded-md border bg-background px-3 text-sm"
                value={uploadForm.category}
                onChange={(e) => setUploadForm((prev) => ({ ...prev, category: e.target.value }))}
              >
                {DOCUMENT_CATEGORIES.map((c) => (
                  <option key={c} value={c}>
                    {c}
                  </option>
                ))}
              </select>
            </div>
            <div className="space-y-1">
              <Label>File</Label>
              <input
                ref={managedFileInput}
                type="file"
                accept={DOCUMENT_ACCEPT}
                className="block w-full text-sm"
                onChange={(event) => {
                  const file = event.target.files?.[0] ?? null;
                  if (!file) {
                    setPendingFile(null);
                    return;
                  }
                  try {
                    assertAllowedDocument(file);
                    setPendingFile(file);
                  } catch (error) {
                    setPendingFile(null);
                    event.target.value = "";
                    toast.error("Could not upload document", {
                      description:
                        error instanceof Error ? error.message : "This file is not allowed.",
                    });
                  }
                }}
              />
              <p className="text-xs text-muted-foreground">
                PDF, PNG, JPEG, or WebP. Maximum 10 MB.
              </p>
            </div>
          </div>
          <DialogFooter>
            <Button variant="outline" onClick={() => setUploadOpen(false)}>
              Cancel
            </Button>
            <Button
              onClick={() => uploadForEmployee.mutate()}
              disabled={uploadForEmployee.isPending || !pendingFile || !uploadForm.employeeId}
            >
              {uploadForEmployee.isPending ? "Uploading…" : "Upload"}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>

      <Dialog
        open={deleteTarget !== null}
        onOpenChange={(next) => {
          if (!next && !deleteDocument.isPending) setDeleteTarget(null);
        }}
      >
        <DialogContent>
          <DialogHeader>
            <DialogTitle>Delete this document?</DialogTitle>
            <DialogDescription>
              {deleteTarget
                ? `"${deleteTarget.name}" will be permanently removed. This cannot be undone.`
                : "This permanently removes the record."}
            </DialogDescription>
          </DialogHeader>
          <DialogFooter>
            <Button
              variant="ghost"
              onClick={() => setDeleteTarget(null)}
              disabled={deleteDocument.isPending}
            >
              Cancel
            </Button>
            <Button
              variant="destructive"
              onClick={() => deleteTarget && deleteDocument.mutate(deleteTarget.id)}
              disabled={deleteDocument.isPending}
            >
              {deleteDocument.isPending ? "Deleting…" : "Delete"}
            </Button>
          </DialogFooter>
        </DialogContent>
      </Dialog>
    </AppLayout>
  );
}
