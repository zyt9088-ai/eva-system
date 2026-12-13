-- Roles + RLS for نظام قيّم
-- Safe to re-run: every statement is idempotent (create-if-not-exists / drop-if-exists / create-or-replace).

-- 1. profiles table -----------------------------------------------------
-- Every authenticated @mngdp.com user gets a row here (see handle_new_user
-- below). Role defaults to 'employee' unless pre-invited as admin/specialist.
create table if not exists public.profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  email text not null,
  full_name text,
  role text not null default 'employee' check (role in ('admin', 'specialist', 'employee', 'executive')),
  created_at timestamptz not null default now()
);

-- widen the allowed roles if this table already existed from an earlier run
alter table public.profiles drop constraint if exists profiles_role_check;
-- 'executive' = المدير العام التنفيذي ونوابه. They sign the final approval on
-- direct purchase requests; the roster of who holds the position (and who is
-- currently standing in) lives in public.direct_purchase_executives.
alter table public.profiles add constraint profiles_role_check
  check (role in ('admin', 'specialist', 'employee', 'executive'));
alter table public.profiles alter column role set default 'employee';

-- helper used by policies below (must exist before any policy references it)
create or replace function public.is_admin()
returns boolean
language sql
security definer set search_path = public
stable
as $$
  select exists (
    select 1 from public.profiles where id = auth.uid() and role = 'admin'
  );
$$;

-- 1b. pending invites ------------------------------------------------------
-- Lets an admin pre-assign an elevated role (admin/specialist) to an
-- @mngdp.com email BEFORE that person ever signs in. Consumed automatically
-- on first login. Anyone NOT pre-invited still gets in, just as 'employee'.
create table if not exists public.pending_invites (
  email text primary key check (email ~* '^[^@\s]+@mngdp\.com$'),
  role text not null default 'specialist' check (role in ('admin', 'specialist', 'executive')),
  invited_by uuid references auth.users (id),
  created_at timestamptz not null default now()
);

-- widen the allowed invite roles if this table already existed from an earlier
-- run — the inline check above only applies when the table is created fresh
alter table public.pending_invites drop constraint if exists pending_invites_role_check;
alter table public.pending_invites add constraint pending_invites_role_check
  check (role in ('admin', 'specialist', 'executive'));

alter table public.pending_invites enable row level security;

drop policy if exists "admin manages invites" on public.pending_invites;
create policy "admin manages invites" on public.pending_invites
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- Whenever a new user signs in via Azure: always create a profile. Uses the
-- pre-invited role if one exists, otherwise defaults to 'employee' — anyone
-- in the organization can log in, just scoped to their permissions.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer set search_path = public
as $$
declare
  invited_role text;
begin
  -- Only the agency's own accounts may exist. Raising (rather than skipping
  -- the profile row) aborts the auth.users insert itself, so an account from
  -- any other domain, or one with no email at all, never gets a session —
  -- policies that only ask "is this user authenticated?" would otherwise let
  -- it straight in. Existing accounts are untouched: this runs on insert only.
  if new.email is null or new.email !~* '^[^@\s]+@mngdp\.com$' then
    raise exception 'Only @mngdp.com accounts can sign in to this system'
      using errcode = '42501';
  end if;

  -- Invites are typed by hand and Azure may report the address in a different
  -- case, so both sides are compared lower-cased.
  select role into invited_role from public.pending_invites where lower(email) = lower(new.email);

  insert into public.profiles (id, email, full_name, role)
  values (
    new.id,
    new.email,
    coalesce(new.raw_user_meta_data ->> 'full_name', new.raw_user_meta_data ->> 'name'),
    coalesce(invited_role, 'employee')
  )
  on conflict (id) do nothing;

  delete from public.pending_invites where lower(email) = lower(new.email);

  return new;
end;
$$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created
  after insert on auth.users
  for each row execute procedure public.handle_new_user();

-- backfill: create a profile for every existing auth.users row that doesn't
-- have one yet (covers anyone who logged in before this migration existed,
-- including the old invite-only version that skipped uninvited accounts).
insert into public.profiles (id, email, full_name, role)
select
  u.id,
  u.email,
  coalesce(u.raw_user_meta_data ->> 'full_name', u.raw_user_meta_data ->> 'name'),
  coalesce(pi.role, 'employee')
from auth.users u
left join public.pending_invites pi on pi.email = u.email
on conflict (id) do nothing;

delete from public.pending_invites
where email in (select email from public.profiles);

-- 2. enable RLS -----------------------------------------------------------
alter table public.profiles enable row level security;
alter table public.evaluations enable row level security;
alter table public.vendors enable row level security;
alter table public.evaluators enable row level security;
alter table public.evf_criteria enable row level security;
alter table public.evaluated_items enable row level security;

-- 3. profiles policies ------------------------------------------------------
drop policy if exists "read own profile" on public.profiles;
create policy "read own profile" on public.profiles
  for select to authenticated using (id = auth.uid() or public.is_admin());

drop policy if exists "admin manages profiles" on public.profiles;
create policy "admin manages profiles" on public.profiles
  for update to authenticated using (public.is_admin()) with check (public.is_admin());

-- 4. evaluations + child tables ---------------------------------------------
-- Leftover "Allow All" policies (role public, every command, using true) were
-- found on these tables in production — created by hand during early setup,
-- outside this file. Policies are OR-ed together, so each one silently
-- overrode every policy below and let anyone holding the public anon key,
-- signed in or not, read, change or delete every evaluation. Drop them so only
-- the policies in this file apply.
do $$
declare
  t text;
begin
  foreach t in array array['evaluations', 'vendors', 'evaluators', 'evf_criteria', 'evaluated_items']
  loop
    execute format('drop policy if exists "Allow All" on public.%I', t);
  end loop;
end $$;

-- No policies for `anon`: the evaluator page (/eval/[id]) goes through
-- server-side API routes that require a signed-in session.
--
-- Every request is isolated by its owner (finding #6 in
-- docs/security-remediation-plan.md). Before this, the child tables were
-- readable by every signed-in employee and writable by every specialist,
-- whoever owned the request, and any specialist could update any request.
--   read          admin, the specialist who created the request, or anyone
--                 whose email matches an evaluator on it (/my-tasks,
--                 /eval/[id], and staff who sit on someone else's committee).
--   insert/update admin, or the specialist who created the request.
--   delete        the request itself: admin only. Its child rows: admin or
--                 the creating specialist, because editing a request replaces
--                 them (delete + re-insert), which is not deleting it.
-- Evaluator submissions are written by app/api/public-eval/[id]/submit with
-- the service_role key after it checks the caller, so evaluators need no
-- write access here.
alter table public.evaluations add column if not exists created_by uuid references auth.users (id) on delete set null;

create or replace function public.is_specialist()
returns boolean
language sql
security definer set search_path = public
stable
as $$
  select exists (
    select 1 from public.profiles where id = auth.uid() and role = 'specialist'
  );
$$;

-- The child-table policies have to look at the parent request, and the
-- parent's read policy looks at evaluators. Written as plain subqueries the
-- two would call each other forever ("infinite recursion detected in
-- policy"). These helpers run as the table owner, so the lookups inside them
-- skip RLS and the loop never starts. They only ever answer for the caller
-- (auth.uid()), so exposing them reveals nothing the caller can't already see.
--
-- Emails are compared trimmed and lower-cased (finding #12): Azure may report
-- the account as "Name.Surname@mngdp.com" while the evaluator was typed in
-- lower case. Existing evaluator rows are deliberately not rewritten to
-- normalise them: submissions are keyed by the evaluator's position in the
-- list (finding #20), and updating a row can change the order the rows come
-- back in.
create or replace function public.is_listed_evaluator(eval_id uuid)
returns boolean
language sql
security definer set search_path = public
stable
as $$
  select exists (
    select 1 from public.evaluators e
    join public.profiles p on p.id = auth.uid()
    where e.evaluation_id = eval_id
      and lower(btrim(e.email)) = lower(btrim(p.email))
  );
$$;

create or replace function public.can_manage_evaluation(eval_id uuid)
returns boolean
language sql
security definer set search_path = public
stable
as $$
  select public.is_admin()
    or (
      public.is_specialist()
      and exists (
        select 1 from public.evaluations
        where id = eval_id and created_by = auth.uid()
      )
    );
$$;

create or replace function public.can_read_evaluation(eval_id uuid)
returns boolean
language sql
security definer set search_path = public
stable
as $$
  select public.can_manage_evaluation(eval_id) or public.is_listed_evaluator(eval_id);
$$;

-- evaluations itself checks its own columns directly rather than calling
-- can_manage_evaluation(id): that helper looks the row up again, and on
-- insert ... returning (supabase-js .insert().select()) the row being
-- inserted isn't visible to it yet, so the creator would be refused.
drop policy if exists "authenticated can read" on public.evaluations;
drop policy if exists "role scoped read" on public.evaluations;
create policy "role scoped read" on public.evaluations
  for select to authenticated using (
    public.is_admin()
    or (created_by = auth.uid() and public.is_specialist())
    or public.is_listed_evaluator(id)
  );

drop policy if exists "admin and specialist can write" on public.evaluations;
drop policy if exists "owner can insert" on public.evaluations;
create policy "owner can insert" on public.evaluations
  for insert to authenticated with check (
    public.is_admin() or (created_by = auth.uid() and public.is_specialist())
  );

-- The with check also stops a specialist handing their request to someone
-- else by rewriting created_by.
drop policy if exists "admin and specialist can update" on public.evaluations;
drop policy if exists "owner can update" on public.evaluations;
create policy "owner can update" on public.evaluations
  for update to authenticated
  using (public.is_admin() or (created_by = auth.uid() and public.is_specialist()))
  with check (public.is_admin() or (created_by = auth.uid() and public.is_specialist()));

-- Only admin can permanently delete a whole evaluation request.
drop policy if exists "admin can delete" on public.evaluations;
create policy "admin can delete" on public.evaluations
  for delete to authenticated using (public.is_admin());

-- Evaluator submissions (app/api/public-eval/[id]/submit). The route used to
-- read item_evaluations, add the caller's entry and write the whole object
-- back, so two evaluators submitting at the same moment could each wipe out
-- the other's entry (finding #9). This locks the request row and merges only
-- the one entry, so simultaneous submissions are applied one after the other.
-- Returns the request's status afterwards; 'APPROVED' means nothing was
-- written. A request that doesn't exist raises no_data_found.
-- It takes the evaluator index on trust — the route checks the caller's
-- session against that index first and then calls this with the service_role
-- key — so nobody else may execute it.
create or replace function public.submit_evaluator_entry(
  p_evaluation_id uuid,
  p_index int,
  p_entry jsonb
)
returns text
language plpgsql
security definer set search_path = public
as $$
declare
  v_status text;
  v_items jsonb;
  v_count int;
begin
  select status, coalesce(item_evaluations, '{}'::jsonb)
  into v_status, v_items
  from public.evaluations
  where id = p_evaluation_id
  for update;

  if not found then
    raise exception 'evaluation % not found', p_evaluation_id using errcode = 'no_data_found';
  end if;

  if v_status = 'APPROVED' then
    return v_status;
  end if;

  -- The app treats item_evaluations as an object keyed "0", "1", ...; turn
  -- anything else into that shape so the merge below can't nest or append.
  if jsonb_typeof(v_items) = 'array' then
    select coalesce(jsonb_object_agg((t.ord - 1)::text, t.elem), '{}'::jsonb)
    into v_items
    from jsonb_array_elements(v_items) with ordinality as t(elem, ord)
    where t.elem <> 'null'::jsonb;
  elsif jsonb_typeof(v_items) <> 'object' then
    v_items := '{}'::jsonb;
  end if;

  v_items := v_items || jsonb_build_object(p_index::text, p_entry);

  -- Same rule the route applied: once every evaluator slot has an entry, a
  -- request still in preparation becomes EVALUATED.
  select count(*) into v_count from public.evaluators where evaluation_id = p_evaluation_id;
  if v_status in ('PENDING', 'قيد التجهيز')
     and not exists (
       select 1 from generate_series(0, greatest(v_count, 1) - 1) as s(i)
       where not (v_items ? s.i::text)
     ) then
    v_status := 'EVALUATED';
  end if;

  update public.evaluations
  set item_evaluations = v_items, status = v_status
  where id = p_evaluation_id;

  return v_status;
end;
$$;

revoke execute on function public.submit_evaluator_entry(uuid, int, jsonb) from public, anon, authenticated;
grant execute on function public.submit_evaluator_entry(uuid, int, jsonb) to service_role;

-- Child tables: every rule follows the parent request.
do $$
declare
  t text;
begin
  foreach t in array array['vendors', 'evaluators', 'evf_criteria', 'evaluated_items']
  loop
    -- names used by earlier versions of this file
    execute format('drop policy if exists "authenticated can read" on public.%I', t);
    execute format('drop policy if exists "admin and specialist can write" on public.%I', t);
    execute format('drop policy if exists "admin and specialist can update" on public.%I', t);
    execute format('drop policy if exists "admin can delete" on public.%I', t);
    execute format('drop policy if exists "admin and specialist can delete" on public.%I', t);

    execute format('drop policy if exists "read with the evaluation" on public.%I', t);
    execute format(
      'create policy "read with the evaluation" on public.%I for select to authenticated using (public.can_read_evaluation(evaluation_id))',
      t
    );

    execute format('drop policy if exists "evaluation owner can insert" on public.%I', t);
    execute format(
      'create policy "evaluation owner can insert" on public.%I for insert to authenticated with check (public.can_manage_evaluation(evaluation_id))',
      t
    );

    execute format('drop policy if exists "evaluation owner can update" on public.%I', t);
    execute format(
      'create policy "evaluation owner can update" on public.%I for update to authenticated using (public.can_manage_evaluation(evaluation_id)) with check (public.can_manage_evaluation(evaluation_id))',
      t
    );

    execute format('drop policy if exists "evaluation owner can delete" on public.%I', t);
    execute format(
      'create policy "evaluation owner can delete" on public.%I for delete to authenticated using (public.can_manage_evaluation(evaluation_id))',
      t
    );
  end loop;
end $$;

-- 6. employee directory ----------------------------------------------------
-- Admin-maintained directory of organization staff (name/phone/department/
-- email), used to search-select evaluators when creating an evaluation
-- request instead of typing names manually. Read is open to any
-- authenticated user (specialists need it for the picker); writes (manual
-- edits or bulk import) are admin-only.
create table if not exists public.employee_directory (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  phone text,
  department text,
  email text not null unique,
  created_at timestamptz not null default now()
);

alter table public.employee_directory enable row level security;

drop policy if exists "authenticated can read directory" on public.employee_directory;
create policy "authenticated can read directory" on public.employee_directory
  for select to authenticated using (true);

drop policy if exists "admin manages directory" on public.employee_directory;
create policy "admin manages directory" on public.employee_directory
  for all to authenticated using (public.is_admin()) with check (public.is_admin());

-- 7. vendor attachment storage ----------------------------------------------
-- Vendor proposal PDFs uploaded during create/edit. attachment_path is the
-- storage object key (independent of the vendor row's id, so it survives
-- edit's delete+reinsert cycle for vendors).
alter table public.vendors add column if not exists attachment_path text;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
-- 31457280 bytes = 30 MB — kept in sync with MAX_ATTACHMENT_BYTES in
-- components/features/evaluations/create-eval-modal.tsx.
values ('vendor-attachments', 'vendor-attachments', false, 31457280, array['application/pdf'])
on conflict (id) do update set
  file_size_limit = excluded.file_size_limit,
  allowed_mime_types = excluded.allowed_mime_types,
  public = excluded.public;

-- storage.objects already has RLS enabled by default in every Supabase
-- project, and the SQL editor's role doesn't own that table — don't try to
-- toggle it here (fails with "must be owner of table objects").

-- admin/specialist upload; read and delete follow the evaluation the file
-- belongs to, the same as its vendor rows (path is
-- "{evaluation_id}/{uuid}.pdf", so the first path segment is the evaluation
-- id). The id is compared as text rather than cast to uuid, so an object
-- whose folder isn't a uuid simply matches nothing instead of failing the
-- whole query.
drop policy if exists "staff can upload vendor attachments" on storage.objects;
create policy "staff can upload vendor attachments" on storage.objects
  for insert to authenticated with check (
    bucket_id = 'vendor-attachments'
    and (public.is_admin() or exists (select 1 from public.profiles where id = auth.uid() and role = 'specialist'))
  );

-- Before, any specialist could delete any request's files and read every
-- vendor's proposal; now only the request's owner (or admin) can.
drop policy if exists "staff can delete vendor attachments" on storage.objects;
create policy "staff can delete vendor attachments" on storage.objects
  for delete to authenticated using (
    bucket_id = 'vendor-attachments'
    and (
      public.is_admin()
      or exists (
        select 1 from public.evaluations ev
        -- must be storage.objects.name (i.e. "objects.name"), not a bare
        -- `name`, so it can't be read as a column of the subquery's tables.
        where ev.id::text = (storage.foldername(objects.name))[1]
          and public.can_manage_evaluation(ev.id)
      )
    )
  );

drop policy if exists "org can read vendor attachments" on storage.objects;
create policy "org can read vendor attachments" on storage.objects
  for select to authenticated using (
    bucket_id = 'vendor-attachments'
    and (
      public.is_admin()
      or exists (
        select 1 from public.evaluations ev
        -- objects.name, not a bare `name`: see the delete policy above.
        where ev.id::text = (storage.foldername(objects.name))[1]
          and public.can_read_evaluation(ev.id)
      )
    )
  );

-- 8. legacy tables: vendor_scores, pm_exclusions ---------------------------
-- Not created by these migrations and never written by the app: scores live in
-- evaluations.item_evaluations, and hooks/useEvaluations.ts only embeds this
-- table in its select (mapEvaluationRow ignores it). It was found carrying an
-- "Allow All" policy for role public (anon included), so anyone holding the
-- public anon key could read, change or delete it. Lock it down: the open
-- policy goes, admins keep read access for reference, and no write policy
-- exists. The existing rows are kept. Guarded so the file still runs on a
-- project where the table doesn't exist.
do $$
begin
  if to_regclass('public.vendor_scores') is not null then
    execute 'alter table public.vendor_scores enable row level security';
    execute 'drop policy if exists "Allow All" on public.vendor_scores';
    execute 'drop policy if exists "admin can read vendor scores" on public.vendor_scores';
    execute 'create policy "admin can read vendor scores" on public.vendor_scores
      for select to authenticated using (public.is_admin())';
  end if;
end $$;

-- pm_exclusions: same story — not part of this app (no code or migration has
-- ever referenced it), found in production with the same "Allow All" policy
-- for role public. Locked down the same way; its rows are kept.
do $$
begin
  if to_regclass('public.pm_exclusions') is not null then
    execute 'alter table public.pm_exclusions enable row level security';
    execute 'drop policy if exists "Allow All" on public.pm_exclusions';
    execute 'drop policy if exists "admin can read pm exclusions" on public.pm_exclusions';
    execute 'create policy "admin can read pm exclusions" on public.pm_exclusions
      for select to authenticated using (public.is_admin())';
  end if;
end $$;

-- 5. seed the first admin --------------------------------------------------
-- update public.profiles set role = 'admin' where email = 'your-email@yourdomain.com';
