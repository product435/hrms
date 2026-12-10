/* eslint-disable @typescript-eslint/no-explicit-any -- Supabase joins are not in the generated row types. */
import { employees as fixtureEmployees, leaveRequests as fixtureLeave } from "@/lib/mock-data";
import { isSupabaseConfigured, supabase } from "@/lib/supabase";
import type { LeaveRequest } from "@/types";
import { fromFixture, logAudit, matchesSearch, requireEmployeeId, type QueryOptions } from "./api";

function mapLeave(row: any): LeaveRequest {
  // appliedOn is the date the request was SUBMITTED, not the leave's own
  // start_date. leave_requests has no created_at column (confirmed against
  // the generated DB types), so this uses the leave_ledger row the
  // leave_ledger_on_request_change trigger writes at insert time (the same
  // "Leave requested" entry the ledger itself shows), via the
  // ledger:leave_ledger(...) embed added to both queries below -- no
  // schema change, select-only.
  const ledgerRows: { created_at: string; transaction_type: string }[] = Array.isArray(row.ledger)
    ? row.ledger
    : row.ledger
      ? [row.ledger]
      : [];
  const ledgerRow = ledgerRows.find((entry) => entry.transaction_type === "request");
  return {
    id: row.id,
    employeeId: row.employee_id,
    employeeName: row.employees ? `${row.employees.first_name} ${row.employees.last_name}` : "",
    type: row.leave_types?.name ?? "",
    from: row.start_date,
    to: row.end_date,
    days: Number(row.total_days ?? 0),
    durationType: row.duration_type === "half" ? "half" : "full",
    half: row.half === "first" || row.half === "second" ? row.half : null,
    excessDays: Number(row.excess_days ?? 0),
    reason: row.reason,
    status: row.status,
    appliedOn: ledgerRow?.created_at ?? row.start_date,
    approver: row.approved_by_profile?.full_name ?? "",
  };
}
export const leaveService = {
  async list(options: QueryOptions = {}): Promise<LeaveRequest[]> {
    if (!isSupabaseConfigured || !supabase)
      return fromFixture(
        fixtureLeave.filter(
          (r) =>
            matchesSearch([r.employeeName, r.type, r.reason], options.search) &&
            (!options.status || options.status === "all" || r.status === options.status) &&
            (!options.employeeId || r.employeeId === options.employeeId),
        ),
      );
    let query = supabase
      .from("leave_requests")
      .select(
        "*, employees(first_name,last_name), leave_types(name), approved_by_profile:approved_by(full_name), ledger:leave_ledger!leave_request_id(created_at, transaction_type)",
      );
    if (options.employeeId) query = query.eq("employee_id", options.employeeId);
    if (options.status && options.status !== "all") query = query.eq("status", options.status);
    const { data, error } = await query;
    if (error) throw error;
    return (data ?? [])
      .map(mapLeave)
      .filter((r) => matchesSearch([r.employeeName, r.type, r.reason], options.search));
  },
  // Leads only see rows can_view_employee allows (department for a department
  // head, direct reports for a team lead). No approver-column filter: apply()
  // never sets current_approver.
  async pendingApprovals(): Promise<LeaveRequest[]> {
    if (!isSupabaseConfigured || !supabase)
      return fromFixture(fixtureLeave.filter((r) => r.status === "pending"));
    const { data, error } = await supabase
      .from("leave_requests")
      .select(
        "*, employees(first_name,last_name), leave_types(name), approved_by_profile:approved_by(full_name), ledger:leave_ledger!leave_request_id(created_at, transaction_type)",
      )
      .eq("status", "pending");
    if (error) throw error;
    return (data ?? []).map(mapLeave);
  },
  // leave_types is admin-configurable, so the balance breakdown is built
  // from whatever types actually exist in the organisation rather than a
  // fixed casual/sick/earned/unpaid list -- a type that doesn't exist yet
  // never shows a fake zero balance, and a newly added type shows up
  // automatically. Balance = annual_limit minus days already approved or
  // pending this calendar year.
  async types(): Promise<{ id: string; name: string; annualLimit: number }[]> {
    if (!isSupabaseConfigured || !supabase)
      return fromFixture(
        [...new Set(fixtureLeave.map((l) => l.type))].map((name) => ({
          id: name,
          name,
          annualLimit: 0,
        })),
      );
    const { data, error } = await supabase
      .from("leave_types")
      .select("id,name,annual_limit")
      .order("name");
    if (error) throw error;
    return (data ?? []).map((t) => ({
      id: t.id,
      name: t.name ?? "",
      annualLimit: Number(t.annual_limit ?? 0),
    }));
  },
  // Balance is now ledger-backed: change_days is negative on request (debit)
  // and positive on rejection or cancellation (credit-back), written by the
  // leave_ledger_trigger on leave_requests -- never client-written -- so this
  // always reflects a real, persisted transaction history rather than a live
  // recomputation.
  async balance(employeeId: string): Promise<
    {
      id: string;
      name: string;
      allocated: number;
      used: number;
      remaining: number;
      /** Days taken beyond the balance (included in `used`), from
       * still-live requests (pending or approved) this year. A rejected
       * or cancelled request's excess was never actually taken, so it is
       * excluded here the same way its deducted days are excluded from
       * `used` via the ledger credit-back. */
      extra: number;
    }[]
  > {
    if (!isSupabaseConfigured || !supabase) {
      const employee = fixtureEmployees.find((e) => e.id === employeeId);
      const bal = employee?.leaveBalance ?? { casual: 0, sick: 0, earned: 0, unpaid: 0 };
      return fromFixture(
        Object.entries(bal).map(([name, remaining]) => ({
          id: name,
          name,
          allocated: remaining,
          used: 0,
          remaining,
          extra: 0,
        })),
      );
    }
    const resolved = await requireEmployeeId(employeeId);
    const year = new Date().getFullYear();
    const [
      { data: types, error: typesError },
      { data: ledger, error: ledgerError },
      { data: excessRows, error: excessError },
    ] = await Promise.all([
      supabase.from("leave_types").select("id,name,annual_limit").order("name"),
      supabase
        .from("leave_ledger")
        .select("leave_type_id,change_days")
        .eq("employee_id", resolved)
        .gte("created_at", `${year}-01-01`)
        .lte("created_at", `${year}-12-31`),
      // excess_days is added by a pending migration not yet reflected in
      // the generated Supabase types -- cast through `any` like the rest
      // of this file does for the same reason (see the file-level
      // eslint-disable above).
      (supabase as any)
        .from("leave_requests")
        .select("leave_type_id,excess_days,start_date,status")
        .eq("employee_id", resolved)
        .in("status", ["pending", "approved"])
        .gte("start_date", `${year}-01-01`)
        .lte("start_date", `${year}-12-31`) as Promise<{
        data: { leave_type_id: string | null; excess_days: number | null }[] | null;
        error: { message?: string } | null;
      }>,
    ]);
    if (typesError) throw typesError;
    if (ledgerError) throw ledgerError;
    if (excessError) throw excessError;
    const usedByType = new Map<string, number>();
    (ledger ?? []).forEach((r) => {
      if (!r.leave_type_id) return;
      // change_days is negative for a debit, positive for a credit-back --
      // subtracting it accumulates the correct net "used" total.
      usedByType.set(
        r.leave_type_id,
        (usedByType.get(r.leave_type_id) ?? 0) - Number(r.change_days ?? 0),
      );
    });
    const extraByType = new Map<string, number>();
    (excessRows ?? []).forEach((r) => {
      if (!r.leave_type_id) return;
      extraByType.set(
        r.leave_type_id,
        (extraByType.get(r.leave_type_id) ?? 0) + Number(r.excess_days ?? 0),
      );
    });
    return (types ?? []).map((t) => {
      const allocated = Number(t.annual_limit ?? 0);
      const used = usedByType.get(t.id) ?? 0;
      return {
        id: t.id,
        name: t.name ?? "",
        allocated,
        used,
        remaining: Math.max(allocated - used, 0),
        extra: extraByType.get(t.id) ?? 0,
      };
    });
  },
  // Informational only -- the monthly cap no longer blocks submission or
  // approval (enforce_leave_request_integrity() no longer calls
  // assert_monthly_leave_cap()). This mirrors the exact same math,
  // read-only, for the "Apply for leave" dialog's pre-submit note.
  async monthlyCapPreview(
    from: string,
    to: string,
    totalDays: number,
  ): Promise<{ monthLabel: string; limitDays: number; alreadyUsed: number; wouldAdd: number; exceeds: boolean }[]> {
    if (!isSupabaseConfigured || !supabase || !from || !to || totalDays <= 0) return [];
    const employeeId = await requireEmployeeId();
    const { data, error } = await (supabase as any).rpc("leave_monthly_cap_preview", {
      p_employee_id: employeeId,
      p_start: from,
      p_end: to,
      p_total: totalDays,
      p_exclude_request_id: null,
    });
    if (error) throw new Error(error.message || "Could not check the monthly limit.");
    return (data ?? []).map((row: any) => ({
      monthLabel: row.month_label ?? "",
      limitDays: Number(row.limit_days ?? 0),
      alreadyUsed: Number(row.already_used ?? 0),
      wouldAdd: Number(row.would_add ?? 0),
      exceeds: Boolean(row.exceeds),
    }));
  },
  // Batched, for a list of already-submitted requests (the approver's
  // table, or the requester's own) -- one call per visible page instead
  // of one per row. Returns a Set of request ids that currently exceed
  // their month's cap, computed live against the CURRENT state of that
  // employee's other requests each time this is called.
  async monthlyCapFlags(requestIds: string[]): Promise<Set<string>> {
    if (!isSupabaseConfigured || !supabase || requestIds.length === 0) return new Set();
    const { data, error } = await (supabase as any).rpc("leave_monthly_cap_flags", {
      p_request_ids: requestIds,
    });
    if (error) throw new Error(error.message || "Could not check the monthly limit.");
    return new Set(
      (data ?? [])
        .filter((row: any) => row.exceeds_monthly_limit)
        .map((row: any) => row.request_id as string),
    );
  },
  // Raw transaction history for the leave ledger/history view.
  async ledger(employeeId: string): Promise<
    {
      id: string;
      typeName: string;
      changeDays: number;
      transactionType: string;
      reason: string;
      createdAt: string;
      durationType: "full" | "half";
      half: "first" | "second" | null;
    }[]
  > {
    if (!isSupabaseConfigured || !supabase) return fromFixture([]);
    const resolved = await requireEmployeeId(employeeId);
    const { data, error } = await (supabase as any)
      .from("leave_ledger")
      .select(
        "id,change_days,transaction_type,reason,created_at,leave_types(name),leave_requests!leave_request_id(duration_type,half)",
      )
      .eq("employee_id", resolved)
      .order("created_at", { ascending: false });
    if (error) throw error;
    return (data ?? []).map((r: any) => ({
      id: r.id,
      typeName: r.leave_types?.name ?? "Leave",
      changeDays: Number(r.change_days ?? 0),
      transactionType: r.transaction_type ?? "",
      reason: r.reason ?? "",
      createdAt: r.created_at ?? "",
      durationType: r.leave_requests?.duration_type === "half" ? "half" : "full",
      half:
        r.leave_requests?.half === "first" || r.leave_requests?.half === "second"
          ? r.leave_requests.half
          : null,
    }));
  },
  async apply(payload: {
    type: string;
    from: string;
    to: string;
    reason: string;
    durationType?: "full" | "half";
    half?: "first" | "second" | null;
  }) {
    if (!isSupabaseConfigured || !supabase)
      return fromFixture({ ...payload, status: "pending" as const });
    const employeeId = await requireEmployeeId();
    const { data: leaveType, error: leaveTypeError } = await supabase
      .from("leave_types")
      .select("id")
      .ilike("name", `%${payload.type}%`)
      .maybeSingle();
    if (leaveTypeError) throw new Error(leaveTypeError.message || "Could not submit the request.");
    const isHalf = payload.durationType === "half";
    // total_days is NEVER trusted from the client -- the
    // enforce_leave_request_integrity trigger always recomputes it
    // server-side from duration_type/half/dates and overwrites whatever
    // is sent here. The value below is only a non-zero placeholder so it
    // passes the insert's own column constraints before the trigger runs.
    const endDate = isHalf ? payload.from : payload.to;
    const placeholderDays = isHalf
      ? 0.5
      : Math.round((new Date(payload.to).getTime() - new Date(payload.from).getTime()) / 86400000) +
        1;
    const { data, error } = await (supabase as any)
      .from("leave_requests")
      .insert({
        employee_id: employeeId,
        leave_type_id: leaveType?.id ?? null,
        start_date: payload.from,
        end_date: endDate,
        total_days: placeholderDays,
        duration_type: isHalf ? "half" : "full",
        half: isHalf ? payload.half ?? null : null,
        reason: payload.reason,
        status: "pending",
      })
      .select("*, employees(first_name,last_name), leave_types(name)")
      .single();
    if (error) throw new Error(error.message || "Could not submit the request.");
    void logAudit("leave_request_create", "leave_requests", data.id, null, {
      total_days: data.total_days,
      status: "pending",
    });
    return mapLeave(data);
  },
  async decide(id: string, decision: "approved" | "rejected", rejectionReason?: string) {
    if (!isSupabaseConfigured || !supabase) return fromFixture({ id, status: decision });
    const client = supabase as unknown as {
      rpc: (
        fn: string,
        args: Record<string, unknown>,
      ) => Promise<{ error: { message?: string } | null }>;
    };
    const { error } = await client.rpc("decide_leave_request", {
      p_request_id: id,
      p_decision: decision,
      p_rejection_reason: rejectionReason?.trim() ? rejectionReason.trim() : null,
    });
    if (error) throw new Error(error.message || "Could not record the decision.");
    const { data, error: readError } = await supabase
      .from("leave_requests")
      .select(
        "*, employees(first_name,last_name), leave_types(name), approved_by_profile:approved_by(full_name)",
      )
      .eq("id", id)
      .single();
    if (readError) throw new Error(readError.message || "Could not record the decision.");
    void logAudit("leave_request_decide", "leave_requests", id, null, { status: decision });
    return mapLeave(data);
  },
  async cancel(id: string) {
    if (!isSupabaseConfigured || !supabase)
      return fromFixture({ id, status: "cancelled" as const });
    const client = supabase as unknown as {
      rpc: (
        fn: string,
        args: Record<string, unknown>,
      ) => Promise<{ error: { message?: string } | null }>;
    };
    const { error } = await client.rpc("cancel_leave_request", {
      p_request_id: id,
    });
    if (error) throw new Error(error.message || "Could not cancel the request.");
    const { data, error: readError } = await supabase
      .from("leave_requests")
      .select(
        "*, employees(first_name,last_name), leave_types(name), approved_by_profile:approved_by(full_name)",
      )
      .eq("id", id)
      .single();
    if (readError) throw new Error(readError.message || "Could not cancel the request.");
    void logAudit("leave_request_cancel", "leave_requests", id, null, { status: "cancelled" });
    return mapLeave(data);
  },
  /**
   * Permanently removes a cancelled or rejected leave request and its own
   * (already-net-zero) ledger rows. Calls delete_leave_request
   * (20261209110000_operational_manager_access.sql), which refuses a
   * pending/approved request outright -- cancel or reject it first so its
   * balance effect is already reversed before it can be deleted.
   */
  async deleteRequest(id: string) {
    if (!isSupabaseConfigured || !supabase) return;
    const client = supabase as unknown as {
      rpc: (
        fn: string,
        args: Record<string, unknown>,
      ) => Promise<{ error: { message?: string } | null }>;
    };
    const { error } = await client.rpc("delete_leave_request", { p_request_id: id });
    if (error) throw new Error(error.message || "Could not delete the request.");
    void logAudit("leave_request_delete", "leave_requests", id, null, null);
  },
};
