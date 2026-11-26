-- Kellyxír staff identity registry. Apply ONLY to the intended Kellyxír Supabase project.
-- A first manager must be invited in Supabase Auth and explicitly bootstrapped
-- by an authorized project administrator; never auto-promote the first visitor.
create table if not exists public.kellyxir_staff_accounts (
  user_id uuid primary key references auth.users(id) on delete cascade,
  email text not null unique,
  full_name text not null,
  role text not null check (role in ('manager','hpp','brigade')),
  phone text not null default '',
  active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

alter table public.kellyxir_staff_accounts enable row level security;

create or replace function public.kellyxir_is_manager()
returns boolean language sql stable security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.kellyxir_staff_accounts s
    where s.user_id = (select auth.uid())
      and s.role = 'manager' and s.active = true
  )
$$;

revoke all on function public.kellyxir_is_manager() from public;
grant execute on function public.kellyxir_is_manager() to authenticated;

create or replace function public.kellyxir_is_active()
returns boolean language sql stable security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.kellyxir_staff_accounts s
    where s.user_id = (select auth.uid()) and s.active = true
  )
$$;
revoke all on function public.kellyxir_is_active() from public;
grant execute on function public.kellyxir_is_active() to authenticated;

-- Drop/recreate idempotently so a later run does not multiply policies.
drop policy if exists "kellyxir_staff_read" on public.kellyxir_staff_accounts;
create policy "kellyxir_staff_read"
on public.kellyxir_staff_accounts for select to authenticated
using ((user_id=(select auth.uid()) and active) or (select public.kellyxir_is_manager()));

-- No browser-facing insert/update/delete policies: identity, role and activation
-- are controlled only from a server-side Edge Function using a secret key.
revoke insert, update, delete on public.kellyxir_staff_accounts from anon, authenticated;
grant select on public.kellyxir_staff_accounts to authenticated;

-- For the initial manager ONLY, an authorized database admin can run:
-- insert into public.kellyxir_staff_accounts (user_id,email,full_name,role)
-- select id,email,'Manažer','manager' from auth.users
-- where email='REAL_MANAGER_EMAIL' on conflict (user_id) do nothing;
