-- Half Day leave support.
--
-- Adds a duration_type/half pair to leave_requests (existing rows default
-- to 'full', per explicit instruction: "existing records become Full
-- day"). Rewrites enforce_leave_request_integrity() so that:
--   * total_days is computed SERVER-SIDE from duration_type/half/dates,
--     never trusted from the client (explicit instruction).
--   * Half day requires start_date = end_date (a single date) and a half
--     ('first'/'second').
--   * The overlap check becomes half-aware: two different halves of the
--     same date are allowed (first half + second half = 1 full day);
--     the same half twice on the same date is blocked; any overlap with
--     a full-day request is blocked, exactly as before for full-day
--     ranges.
--   * Rejected, withdrawn (cancelled) and cancelled requests already do
--     not count as overlap (status in ('pending','approved') only,
--     unchanged).
--
-- leave_ledger_on_request_change() and leave_days_by_month() are NOT
-- changed: both are already fully generic over any total_days value,
-- including 0.5 (confirmed by reading their live bodies in
-- 20261127090000_leave_allow_exceeding_balance.sql and
-- 20261003120300_leave_monthly_cap.sql).
--
-- This file is written to disk only. It is NOT executed, pushed, or
-- applied by Claude Code -- run it yourself after reviewing it.

alter table public.leave_requests
  add column if not exists duration_type text not null default 'full',
  add column if not exists half text;

do $$
begin
  if not exists (
    select 1 from pg_constraint where conname = 'leave_requests_duration_type_check'
  ) then
    alter table public.leave_requests
      add constraint leave_requests_duration_type_check
      check (duration_type in ('full', 'half'));
  end if;
  if not exists (
    select 1 from pg_constraint where conname = 'leave_requests_half_check'
  ) then
    alter table public.leave_requests
      add constraint leave_requests_half_check
      check (half in ('first', 'second'));
  end if;
  if not exists (
    select 1 from pg_constraint where conname = 'leave_requests_half_matches_duration_check'
  ) then
    alter table public.leave_requests
      add constraint leave_requests_half_matches_duration_check
      check (
        (duration_type = 'half' and half is not null)
        or (duration_type = 'full' and half is null)
      );
  end if;
end $$;

-- ---------------------------------------------------------------------------
-- enforce_leave_request_integrity(): byte-for-byte identical to the live
-- version in 20261127100000_leave_monthly_cap_informational_only.sql
-- except for the three marked blocks (duration/half validation +
-- server-computed total_days, and the half-aware overlap check).
-- ---------------------------------------------------------------------------

create or replace function public.enforce_leave_request_integrity()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_limit numeric;
  v_change numeric;
  v_remaining numeric;
  v_year_start timestamptz;
  v_year_end timestamptz;
  v_span numeric;
begin
  if TG_OP = 'INSERT' then
    if new.employee_id is null then
      raise exception 'A leave request must belong to an employee.';
    end if;
    if new.leave_type_id is null then
      raise exception 'A leave type is required.';
    end if;
    if new.start_date is null or new.end_date is null then
      raise exception 'Leave start and end dates are required.';
    end if;
    if new.end_date < new.start_date then
      raise exception 'Leave end date cannot be before the start date.';
    end if;

    -- NEW: duration_type/half validation + server-authoritative
    -- total_days. The client-sent total_days is always ignored here --
    -- never trusted, per explicit instruction.
    if new.duration_type is null or btrim(new.duration_type) = '' then
      new.duration_type := 'full';
    end if;
    if new.duration_type not in ('full', 'half') then
      raise exception 'Duration must be Full day or Half day.';
    end if;

    if new.duration_type = 'half' then
      if new.half is null or new.half not in ('first', 'second') then
        raise exception 'First half or second half is required for a half day request.';
      end if;
      if new.start_date <> new.end_date then
        raise exception 'A half day request must be a single date.';
      end if;
      new.end_date := new.start_date;
      new.total_days := 0.5;
    else
      new.half := null;
      v_span := (new.end_date - new.start_date + 1)::numeric;
      new.total_days := v_span;
    end if;

    if new.total_days is null or new.total_days <= 0 then
      raise exception 'Leave must cover at least one day.';
    end if;

    if new.status is null or btrim(new.status) = '' then
      new.status := 'pending';
    elsif new.status <> 'pending' then
      raise exception 'New leave requests must start as pending.';
    end if;

    perform public.leave_lock_employee(new.employee_id);

    -- CHANGED: half-aware overlap check. Same date + different half is
    -- allowed (first half + second half = 1 full day); same date + same
    -- half, or any overlap against a full-day request, is blocked.
    -- Rejected/withdrawn/cancelled requests stay excluded via the
    -- unchanged status in ('pending','approved') filter.
    if exists (
      select 1
      from public.leave_requests lr
      where lr.employee_id = new.employee_id
        and lr.id is distinct from new.id
        and lr.status in ('pending', 'approved')
        and lr.start_date is not null
        and lr.end_date is not null
        and lr.start_date <= new.end_date
        and lr.end_date >= new.start_date
        and not (
          new.duration_type = 'half'
          and lr.duration_type = 'half'
          and lr.start_date = new.start_date
          and lr.end_date = new.end_date
          and lr.half is distinct from new.half
        )
    ) then
      raise exception 'This leave overlaps another pending or approved request.';
    end if;

    select lt.annual_limit
      into v_limit
    from public.leave_types lt
    where lt.id = new.leave_type_id;

    if not found then
      raise exception 'Leave type not found.';
    end if;

    v_year_start := date_trunc('year', now() at time zone 'Asia/Kolkata') at time zone 'Asia/Kolkata';
    v_year_end := (date_trunc('year', now() at time zone 'Asia/Kolkata') + interval '1 year') at time zone 'Asia/Kolkata';

    select coalesce(sum(ll.change_days), 0)
      into v_change
    from public.leave_ledger ll
    where ll.employee_id = new.employee_id
      and ll.leave_type_id = new.leave_type_id
      and ll.created_at >= v_year_start
      and ll.created_at < v_year_end;

    v_remaining := coalesce(v_limit, 0) + v_change;

    -- Unchanged from 20261127090000: the annual balance check is
    -- informational only (excess_days), never blocking.
    new.excess_days := greatest(new.total_days - greatest(v_remaining, 0), 0);

    -- REMOVED (unchanged from 20261127100000): the monthly cap no longer
    -- blocks submission. See leave_monthly_cap_preview() for the
    -- informational-only equivalent.

    return new;
  end if;

  if old.employee_id is distinct from new.employee_id
     or old.leave_type_id is distinct from new.leave_type_id
     or old.start_date is distinct from new.start_date
     or old.end_date is distinct from new.end_date
     or old.total_days is distinct from new.total_days
     or old.duration_type is distinct from new.duration_type
     or old.half is distinct from new.half
  then
    raise exception 'Leave employee, type, dates, and days cannot be changed after submission.';
  end if;

  if old.status is not distinct from new.status then
    return new;
  end if;

  perform public.leave_lock_employee(new.employee_id);

  if new.status = 'cancelled' then
    if old.status = 'rejected' then
      raise exception 'A rejected leave request cannot be cancelled.';
    end if;
    if old.status not in ('pending', 'approved') then
      raise exception 'Only a pending or approved leave request can be cancelled.';
    end if;
    if new.employee_id is not distinct from public.current_employee_id() then
      return new;
    end if;
    if not public.can_manage_employee(new.employee_id) then
      raise exception 'You can only cancel your own leave, or leave for an employee you manage.';
    end if;
    return new;
  end if;

  if old.status = 'cancelled' and new.status in ('approved', 'rejected') then
    raise exception 'A cancelled leave request cannot be approved or rejected.';
  end if;
  if old.status = 'rejected' and new.status = 'approved' then
    raise exception 'A rejected leave request cannot be approved.';
  end if;
  if old.status is distinct from 'pending' or new.status not in ('approved', 'rejected') then
    raise exception 'Only a pending leave request can be approved or rejected.';
  end if;

  if new.employee_id is not distinct from public.current_employee_id() then
    raise exception 'You cannot decide your own leave request.';
  end if;
  if not public.can_manage_employee(new.employee_id) then
    raise exception 'Only the team lead, department head, HR, or an admin can decide this request.';
  end if;

  if new.status = 'rejected' and nullif(btrim(coalesce(new.rejection_reason, '')), '') is null then
    raise exception 'A rejection reason is required.';
  end if;

  new.approved_by := auth.uid();
  new.approved_at := now();
  if new.status = 'approved' then
    new.rejection_reason := null;
  else
    new.rejection_reason := btrim(new.rejection_reason);
  end if;

  return new;
end;
$$;

revoke all on function public.enforce_leave_request_integrity() from public, anon;
grant execute on function public.enforce_leave_request_integrity() to authenticated, service_role;

notify pgrst, 'reload schema';
