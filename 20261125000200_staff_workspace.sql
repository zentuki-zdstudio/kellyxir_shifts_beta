begin;

alter table public.kellyxir_staff_accounts add column if not exists password_ready boolean not null default true;

create table if not exists public.kellyxir_pending_invites (
  email text primary key,
  nonce uuid not null unique,
  full_name text not null,
  role text not null check (role in ('hpp','brigade')),
  phone text not null,
  expires_at timestamptz not null default (now() + interval '10 minutes')
);

create table if not exists public.kellyxir_workspace (
  singleton boolean primary key default true check (singleton),
  revision bigint not null default 0,
  payload jsonb not null default '{
    "shifts":[], "blocks":[], "events":[], "closures":{}, "requests":[],
    "generatedMonths":[], "published":[], "audit":[], "serial":200,
    "availabilityWindows":{}, "availabilityResponses":{},
    "availabilityDaySelections":{}, "recurringOff":{}, "sharePct":4
  }'
);
insert into public.kellyxir_workspace (singleton) values (true) on conflict do nothing;

alter table public.kellyxir_pending_invites enable row level security;
alter table public.kellyxir_workspace enable row level security;
revoke all on public.kellyxir_pending_invites, public.kellyxir_workspace from public, anon, authenticated;
grant select, insert, delete on public.kellyxir_pending_invites to service_role;
grant select on public.kellyxir_staff_accounts to service_role;

-- Register staff in the same Auth transaction that creates the invited user.
-- Only a server-generated reservation can assign a role.
create or replace function public.kellyxir_auth_staff_sync()
returns trigger language plpgsql security definer set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    with invite as (
      delete from public.kellyxir_pending_invites
      where email = lower(new.email) and expires_at > now()
        and nonce::text = (new.raw_user_meta_data->>'kellyxir_invite')
      returning *
    )
    insert into public.kellyxir_staff_accounts
      (user_id, email, full_name, role, phone, password_ready)
    select new.id, email, full_name, role, phone, false from invite;
  else
    update public.kellyxir_staff_accounts
      set email = lower(new.email),
          password_ready = password_ready or (
            new.encrypted_password is distinct from old.encrypted_password
            and coalesce(new.encrypted_password, '') <> ''
          ),
          updated_at = now()
      where user_id = new.id;
  end if;
  return new;
end;
$$;
revoke all on function public.kellyxir_auth_staff_sync() from public, anon, authenticated;

drop trigger if exists kellyxir_auth_staff_insert on auth.users;
create trigger kellyxir_auth_staff_insert after insert on auth.users
for each row execute function public.kellyxir_auth_staff_sync();
drop trigger if exists kellyxir_auth_staff_update on auth.users;
create trigger kellyxir_auth_staff_update after update of email, encrypted_password on auth.users
for each row when (old.email is distinct from new.email or old.encrypted_password is distinct from new.encrypted_password)
execute function public.kellyxir_auth_staff_sync();

create or replace function public.kellyxir_is_manager()
returns boolean language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1 from public.kellyxir_staff_accounts
    where user_id = (select auth.uid()) and active and password_ready and role = 'manager'
  )
$$;

create or replace function public.kellyxir_is_active()
returns boolean language sql stable security definer set search_path = ''
as $$
  select exists (
    select 1 from public.kellyxir_staff_accounts
    where user_id = (select auth.uid()) and active and password_ready
  )
$$;

create or replace function public.kellyxir_workspace_get()
returns jsonb language plpgsql stable security definer set search_path = ''
as $$
declare
  account public.kellyxir_staff_accounts%rowtype;
  row_data public.kellyxir_workspace%rowtype;
  payload jsonb;
  people jsonb;
  own_id text := auth.uid()::text;
begin
  select * into account from public.kellyxir_staff_accounts where user_id = auth.uid() and active;
  if not found then return null; end if;
  if not account.password_ready then
    return jsonb_build_object('account', to_jsonb(account));
  end if;

  select * into row_data from public.kellyxir_workspace where singleton;
  payload := row_data.payload;
  select coalesce(jsonb_agg(
    case when account.role = 'manager' or p.user_id = account.user_id then to_jsonb(p)
      else jsonb_build_object('user_id', p.user_id, 'full_name', p.full_name,
                              'role', p.role, 'active', p.active)
    end order by p.full_name, p.user_id
  ), '[]') into people
  from public.kellyxir_staff_accounts p where p.role <> 'manager' or p.user_id = account.user_id;

  if account.role <> 'manager' then
    payload := jsonb_build_object(
      'shifts', payload->'shifts',
      'sharePct', payload->'sharePct',
      'published', payload->'published',
      'availabilityWindows', payload->'availabilityWindows',
      'recurringOff', jsonb_build_object(own_id, coalesce(payload->'recurringOff'->own_id, '[]')),
      'availabilityDaySelections', jsonb_build_object(own_id, coalesce(payload->'availabilityDaySelections'->own_id, '{}')),
      'availabilityResponses', (
        select coalesce(jsonb_object_agg(m.key, jsonb_build_object(own_id, m.value->own_id)), '{}')
        from jsonb_each(payload->'availabilityResponses') m where m.value ? own_id
      ),
      'blocks', (
        select coalesce(jsonb_agg(b), '[]')
        from jsonb_array_elements(payload->'blocks') b where b->>'person' = own_id
      ),
      'requests', (
        select coalesce(jsonb_agg(r), '[]')
        from jsonb_array_elements(payload->'requests') r where r->>'person' = own_id
      ),
      'events', (
        select coalesce(jsonb_agg(e - array['note','checklist','checked','items']), '[]')
        from jsonb_array_elements(payload->'events') e where e->'calendarPublished' = 'true'
      ),
      'closures', (
        select coalesce(jsonb_object_agg(c.key, case
          when jsonb_typeof(c.value->'snapshot'->'rows') = 'array' then
            jsonb_set(c.value, '{snapshot,rows}', (
              select coalesce(jsonb_agg(jsonb_set(r, '{p}',
                (r->'p') - array['email','phone','photo'])), '[]')
              from jsonb_array_elements(c.value->'snapshot'->'rows') r
            ))
          else c.value end), '{}')
        from jsonb_each(payload->'closures') c
        where account.role = 'hpp' and exists (
          select 1 from jsonb_array_elements(payload->'shifts') s
          where s->>'person' = own_id and s->>'date' = c.key
        )
      )
    );
  end if;
  return jsonb_build_object('account', to_jsonb(account), 'revision', row_data.revision,
                            'state', payload, 'people', people);
end;
$$;

create or replace function public.kellyxir_workspace_save(p_revision bigint, p_changes jsonb)
returns boolean language plpgsql security definer set search_path = ''
as $$
declare
  row_data public.kellyxir_workspace%rowtype;
  role_name text;
  own_id text := auth.uid()::text;
  local_day text := to_char(timezone('Europe/Prague', now()), 'YYYY-MM-DD');
  next_payload jsonb;
  today_month text := left(local_day, 7) || '-01';
  date_key text;
  field text;
  change_value jsonb;
  entry jsonb;
  previous jsonb;
  status text;
  row_id text;
  changed_months text[] := '{}';
begin
  if jsonb_typeof(p_changes) is distinct from 'object' or pg_column_size(p_changes) > 6000000 then
    raise exception 'Invalid workspace update' using errcode = '22023';
  end if;
  select * into row_data from public.kellyxir_workspace where singleton for update;
  select role into role_name from public.kellyxir_staff_accounts
  where user_id = auth.uid() and active and password_ready;
  if not found then raise exception 'Active account required' using errcode = '42501'; end if;

  if row_data.revision is distinct from p_revision then return false; end if;
  next_payload := row_data.payload;

  if role_name = 'manager' then
    next_payload := next_payload || (p_changes - array['people','account']);
  else
    -- An employee can write only their availability, their pending requests,
    -- and, for HPP, till inputs on days on which they are assigned.
    if p_changes ? 'recurring' then
      change_value := p_changes->'recurring';
      if jsonb_typeof(change_value) <> 'array' or jsonb_array_length(change_value) > 7 or exists (
        select 1 from jsonb_array_elements(change_value) item
        where item not in ('0','1','2','3','4','5','6')
      ) then raise exception 'Invalid recurring availability'; end if;
      next_payload := jsonb_set(next_payload, array['recurringOff',own_id], change_value);
    end if;

    if p_changes ? 'selections' then
      change_value := p_changes->'selections';
      if jsonb_typeof(change_value) <> 'object' or exists (
        select 1 from jsonb_each(change_value) item
        where item.key !~ '^\d{4}-\d{2}-\d{2}$' or item.value <> '"yes"'
      ) then raise exception 'Invalid availability selections'; end if;
      next_payload := jsonb_set(next_payload, array['availabilityDaySelections',own_id], change_value);
    end if;

    for date_key, change_value in select * from jsonb_each(coalesce(p_changes->'responses','{}')) loop
      if date_key !~ '^\d{4}-\d{2}-01$' then raise exception 'Invalid availability month'; end if;
      if change_value = 'null'::jsonb then
        next_payload := next_payload #- array['availabilityResponses',date_key,own_id];
      elsif next_payload->'availabilityWindows'->date_key->'open' = 'true' and date_key >= today_month then
        entry := coalesce(next_payload->'availabilityResponses'->date_key, '{}');
        entry := jsonb_set(entry, array[own_id], jsonb_build_object('at', floor(extract(epoch from now()) * 1000)));
        next_payload := jsonb_set(next_payload, array['availabilityResponses',date_key], entry);
      else raise exception 'Availability window is closed';
      end if;
    end loop;

    if p_changes ? 'blocks' then
      for change_value in select * from jsonb_array_elements(p_changes->'blocks') loop
        if change_value->>'person' is distinct from own_id or not coalesce(
          change_value->>'id' ~ '^[a-zA-Z0-9-]{1,64}$'
          and change_value->>'date' ~ '^\d{4}-\d{2}-\d{2}$'
          and change_value->>'start' ~ '^([01]\d|2[0-3]):[0-5]\d$'
          and change_value->>'end' ~ '^([01]\d|2[0-3]):[0-5]\d$'
          and change_value->>'kind' in ('hard','soft'), false
        ) then raise exception 'Invalid time restriction'; end if;
      end loop;
      next_payload := jsonb_set(next_payload, '{blocks}', (
        select coalesce(jsonb_agg(b), '[]') from (
          select b from jsonb_array_elements(next_payload->'blocks') b
          where b->>'person' <> own_id or b ? 'sourceRequest'
          union all
          select jsonb_build_object('id', b->'id', 'person', own_id, 'date', b->'date',
            'start', b->'start', 'end', b->'end', 'kind', b->'kind', 'note', left(b->>'note',160))
            || case when b->>'availabilityRule' in ('from','off','no') then jsonb_build_object('availabilityRule',b->'availabilityRule') else '{}' end
          from jsonb_array_elements(p_changes->'blocks') b where not b ? 'sourceRequest'
        ) rows
      ));
    end if;

    for row_id in select * from jsonb_array_elements_text(coalesce(p_changes->'unassign','[]')) loop
      select s into entry from jsonb_array_elements(next_payload->'shifts') s
        where s->>'id' = row_id and s->>'person' = own_id and s->>'date' >= local_day;
      if not found or coalesce(next_payload->'closures'->(entry->>'date')->>'status','') in ('submitted','approved') then
        raise exception 'Shift assignment is locked';
      end if;
      changed_months := array_append(changed_months, left(entry->>'date',7) || '-01');
      next_payload := jsonb_set(next_payload, '{shifts}', (
        select jsonb_agg(case when s->>'id' = row_id then s || '{"person":null}' else s end order by n)
        from jsonb_array_elements(next_payload->'shifts') with ordinality as x(s,n)
      ));
    end loop;
    if cardinality(changed_months) > 0 then
      next_payload := jsonb_set(next_payload, '{published}', (next_payload->'published') - changed_months);
    end if;

    for row_id, change_value in select * from jsonb_each(coalesce(p_changes->'requests','{}')) loop
      select r into previous from jsonb_array_elements(next_payload->'requests') r where r->>'id' = row_id;
      if change_value = 'null'::jsonb then
        if not found or previous->>'person' <> own_id or previous->>'status' <> 'pending' then
          raise exception 'Request is locked';
        end if;
        next_payload := jsonb_set(next_payload, '{requests}', (
          select coalesce(jsonb_agg(r), '[]') from jsonb_array_elements(next_payload->'requests') r
          where r->>'id' <> row_id
        ));
      else
        if found or row_id !~ '^[a-zA-Z0-9-]{1,64}$' or not coalesce(
          change_value->>'date' ~ '^\d{4}-\d{2}-\d{2}$' and change_value->>'date' >= local_day and (
            change_value->>'type' in ('claim','release') or (
              role_name = 'hpp' and change_value->>'type' in ('leave','vacation')
              and change_value->>'end' ~ '^\d{4}-\d{2}-\d{2}$' and change_value->>'end' >= change_value->>'date'
              and (change_value->>'end')::date - (change_value->>'date')::date <= 31
            )
          ), false
        ) then raise exception 'Invalid request'; end if;
        if change_value->>'type' in ('claim','release') and not exists (
          select 1 from jsonb_array_elements(next_payload->'shifts') s
          where s->>'id' = change_value->>'shiftId' and s->>'date' = change_value->>'date' and
            ((change_value->>'type' = 'claim' and s->>'person' is null) or
             (change_value->>'type' = 'release' and s->>'person' = own_id))
        ) then raise exception 'Shift unavailable'; end if;
        entry := jsonb_strip_nulls(jsonb_build_object(
          'id', row_id, 'person', own_id, 'status', 'pending', 'type', change_value->'type',
          'date', change_value->'date', 'end', change_value->'end', 'shiftId', change_value->'shiftId',
          'reason', left(change_value->>'reason',80), 'note', left(change_value->>'note',160),
          'created', floor(extract(epoch from now()) * 1000)
        ));
        next_payload := jsonb_set(next_payload, '{requests}', (next_payload->'requests') || entry);
      end if;
    end loop;

    for date_key, change_value in select * from jsonb_each(coalesce(p_changes->'closures','{}')) loop
      previous := coalesce(next_payload->'closures'->date_key, '{}');
      status := change_value->>'status';
      if role_name <> 'hpp' or date_key !~ '^\d{4}-\d{2}-\d{2}$' or date_key > local_day
        or coalesce(previous->>'status','') in ('submitted','approved')
        or status is null or status not in ('draft','submitted') or not exists (
          select 1 from jsonb_array_elements(next_payload->'shifts') s
          where s->>'date' = date_key and s->>'person' = own_id
        ) then raise exception 'Closure is locked' using errcode = '42501';
      end if;
      entry := jsonb_build_object('date', date_key, 'status', status, 'submittedBy',
        case when status = 'submitted' then own_id end, 'note', left(coalesce(change_value->>'note',''),300));
      foreach field in array array['opening','cash','card','tipCash','tipCard','counted','terminal'] loop
        if jsonb_typeof(change_value->field) is distinct from 'number' or (change_value->>field) !~ '^\d{1,12}$' then
          raise exception 'Invalid till amount';
        end if;
        entry := entry || jsonb_build_object(field, change_value->field);
      end loop;
      if jsonb_typeof(change_value->'payouts') is distinct from 'object' then raise exception 'Invalid payouts'; end if;
      for row_id in select jsonb_object_keys(change_value->'payouts') loop
        if not exists (
          select 1 from jsonb_array_elements(next_payload->'shifts') s
          join public.kellyxir_staff_accounts p on p.user_id::text = s->>'person'
          where s->>'date' = date_key and p.user_id::text = row_id and p.role = 'brigade'
        ) and not coalesce(previous->'payouts' ? row_id, false) then raise exception 'Invalid payout recipient'; end if;
        foreach field in array array['cash','base','tip','bonus','confirmedAt'] loop
          if (field = 'cash' or (change_value->'payouts'->row_id) ? field) and (
            jsonb_typeof(change_value->'payouts'->row_id->field) is distinct from 'number'
            or (change_value->'payouts'->row_id->>field) !~ '^\d{1,15}$'
          ) then raise exception 'Invalid payout amount'; end if;
        end loop;
      end loop;
      entry := entry || jsonb_build_object('payouts', (
        select coalesce(jsonb_object_agg(id, jsonb_strip_nulls(jsonb_build_object(
          'cash', p->'cash', 'base', p->'base', 'tip', p->'tip',
          'bonus', p->'bonus', 'confirmedAt', p->'confirmedAt'))), '{}')
        from jsonb_each(change_value->'payouts') as payouts(id,p)
      ));
      if status = 'draft' then
        entry := entry || jsonb_build_object('returnReason', previous->'returnReason', 'returnedAt', previous->'returnedAt');
      end if;
      next_payload := jsonb_set(next_payload, array['closures',date_key], entry);
    end loop;
  end if;

  update public.kellyxir_workspace set payload = next_payload,
    revision = revision + 1 where singleton;
  return true;
end;
$$;

create or replace function public.kellyxir_update_staff(p_user_id uuid, p_phone text, p_name text default null, p_role text default null)
returns boolean language plpgsql security definer set search_path = ''
as $$
begin
  if not public.kellyxir_is_active() then raise exception 'Active account required' using errcode = '42501'; end if;
  if length(p_phone) > 30 then raise exception 'Invalid phone'; end if;
  if p_user_id = auth.uid() then
    update public.kellyxir_staff_accounts set phone = p_phone, updated_at = now()
    where user_id = p_user_id and active;
  elsif public.kellyxir_is_manager() then
    if length(trim(p_name)) not between 2 and 80 or p_role not in ('hpp','brigade') then
      raise exception 'Invalid staff details';
    end if;
    update public.kellyxir_staff_accounts
    set phone = p_phone, full_name = trim(p_name), role = p_role, updated_at = now()
    where user_id = p_user_id and active and role <> 'manager';
  else
    raise exception 'Manager account required' using errcode = '42501';
  end if;
  return found;
end;
$$;

create or replace function public.kellyxir_remove_staff(p_user_id uuid)
returns boolean language plpgsql security definer set search_path = ''
as $$
declare
  data jsonb;
  today_key text := to_char(timezone('Europe/Prague', now()), 'YYYY-MM-DD');
  affected_months text[];
begin
  if not public.kellyxir_is_manager() then raise exception 'Manager account required' using errcode = '42501'; end if;
  select payload into data from public.kellyxir_workspace where singleton for update;
  update public.kellyxir_staff_accounts set active = false, updated_at = now()
  where user_id = p_user_id and role <> 'manager' and active;
  if not found then return false; end if;
  select coalesce(jsonb_agg(case
    when s->>'person' = p_user_id::text and s->>'date' > today_key
      and coalesce(data->'closures'->(s->>'date')->>'status','') not in ('submitted','approved')
    then s || '{"person":null}' else s end order by n), '[]'),
    coalesce(array_agg(distinct left(s->>'date',7) || '-01')
      filter (where s->>'person' = p_user_id::text and s->>'date' > today_key
        and coalesce(data->'closures'->(s->>'date')->>'status','') not in ('submitted','approved')), '{}')
  into data, affected_months
  from jsonb_array_elements(data->'shifts') with ordinality as x(s,n);
  update public.kellyxir_workspace
  set payload = jsonb_set(jsonb_set(jsonb_set(payload, '{shifts}', data),
    '{published}', (payload->'published') - affected_months), '{requests}', (
      select coalesce(jsonb_agg(case when r->>'person' = p_user_id::text and r->>'status' = 'pending'
        then r || '{"status":"cancelled"}' else r end), '[]')
      from jsonb_array_elements(payload->'requests') r
    )), revision = revision+1 where singleton;
  return true;
end;
$$;

revoke all on function public.kellyxir_workspace_get(), public.kellyxir_workspace_save(bigint,jsonb),
  public.kellyxir_update_staff(uuid,text,text,text), public.kellyxir_remove_staff(uuid) from public, anon;
grant execute on function public.kellyxir_workspace_get(), public.kellyxir_workspace_save(bigint,jsonb),
  public.kellyxir_update_staff(uuid,text,text,text), public.kellyxir_remove_staff(uuid) to authenticated;

commit;
