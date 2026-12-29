-- Run once in the Supabase SQL editor on a new project.
create table events (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null default auth.uid() references auth.users,
  name text not null,
  starts_at timestamptz not null
);
create table event_staff (
  event_id uuid references events on delete cascade,
  user_id uuid references auth.users,
  primary key (event_id, user_id)
);
create table tickets (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references events,
  number int not null,
  code text not null unique default replace(gen_random_uuid()::text, '-', ''),
  unique (event_id, number)
);
-- Every scan is kept, including rejected repeats (audit trail).
create table scans (
  id uuid primary key,              -- made on the phone, so re-syncing is safe
  ticket_id uuid not null references tickets,
  staff_id uuid not null references auth.users,
  scanned_at timestamptz not null,  -- phone's clock
  received_at timestamptz not null default now(),
  accepted boolean not null
);
create table walk_ins (
  id uuid primary key,
  event_id uuid not null references events,
  staff_id uuid not null default auth.uid() references auth.users,
  people int not null check (people > 0),
  cash_usd numeric(10,2) not null default 0 check (cash_usd >= 0), -- 0 = guest
  created_at timestamptz not null default now()
);

create function owns_event(e uuid) returns boolean
language sql stable security definer set search_path = public as
$$ select exists (select 1 from events where id = e and owner_id = auth.uid()) $$;

create function works_event(e uuid) returns boolean
language sql stable security definer set search_path = public as
$$ select owns_event(e) or exists
   (select 1 from event_staff where event_id = e and user_id = auth.uid()) $$;

alter table events enable row level security;
alter table event_staff enable row level security;
alter table tickets enable row level security;
alter table scans enable row level security;
alter table walk_ins enable row level security;

create policy owner_all on events for all
  using (owner_id = auth.uid()) with check (owner_id = auth.uid());
create policy staff_read on events for select using (works_event(id));
create policy owner_all on event_staff for all
  using (owns_event(event_id)) with check (owns_event(event_id));
create policy staff_read on tickets for select using (works_event(event_id));
create policy owner_add on tickets for insert with check (owns_event(event_id));
create policy staff_read on scans for select using (exists
  (select 1 from tickets t where t.id = ticket_id and works_event(t.event_id)));
create policy staff_read on walk_ins for select using (works_event(event_id));
create policy staff_add on walk_ins for insert
  with check (works_event(event_id) and staff_id = auth.uid());

grant select, insert, update, delete on events, event_staff to authenticated;
grant select, insert on tickets, walk_ins to authenticated;
grant select on scans to authenticated;

-- The only way to record a scan. Locks the ticket so two gates can't both win.
create function check_in(scan_id uuid, ticket_code text, at timestamptz)
returns text language plpgsql security definer set search_path = public as $$
declare t tickets; first boolean;
begin
  select * into t from tickets where code = ticket_code for update;
  if t.id is null or not works_event(t.event_id) then return 'unknown'; end if;
  select s.accepted into first from scans s where s.id = scan_id;
  if found then return case when first then 'ok' else 'used' end; end if;
  first := not exists (select 1 from scans where ticket_id = t.id and accepted);
  insert into scans values (scan_id, t.id, auth.uid(), at, now(), first);
  return case when first then 'ok' else 'used' end;
end $$;
revoke execute on function check_in from public, anon;
grant execute on function check_in to authenticated;
