-- Booking and loyalty core for a multi-salon platform, written for Supabase (PostgreSQL 15+).
-- Every rule that matters is enforced here, in the database, so no client or screen can bypass it.

create extension if not exists btree_gist;

-- Functions are private unless granted below.
alter default privileges revoke execute on functions from public;

create table salons (
  id               uuid primary key default gen_random_uuid(),
  name             text not null,
  timezone         text not null default 'Europe/London',
  min_notice       interval not null default '2 hours',    -- earliest a customer may book ahead
  cancel_cutoff    interval not null default '24 hours',   -- latest a customer may cancel or move
  points_per_pound int not null default 1
);

create table staff (
  id       uuid primary key default gen_random_uuid(),
  salon_id uuid not null references salons,
  user_id  uuid unique,                                     -- auth.users id, when the person can sign in
  name     text not null,
  active   boolean not null default true
);

create table services (
  id           uuid primary key default gen_random_uuid(),
  salon_id     uuid not null references salons,
  name         text not null,
  duration_min int not null check (duration_min > 0 and duration_min % 15 = 0),
  buffer_min   int not null default 0 check (buffer_min >= 0),   -- clean-up time after the service
  price_pence  int not null check (price_pence >= 0),
  active       boolean not null default true
);

create table staff_services (
  staff_id   uuid not null references staff,
  service_id uuid not null references services,
  primary key (staff_id, service_id)
);

create table working_hours (
  staff_id uuid not null references staff,
  weekday  int not null check (weekday between 1 and 7),    -- ISO: 1 = Monday
  opens    time not null,
  closes   time not null,
  check (opens < closes),
  primary key (staff_id, weekday, opens)
);

create table time_off (
  id       uuid primary key default gen_random_uuid(),
  staff_id uuid not null references staff,
  during   tstzrange not null
);

create table customers (
  id       uuid primary key default gen_random_uuid(),
  salon_id uuid not null references salons,
  user_id  uuid,
  name     text not null,
  phone    text not null,
  unique (salon_id, phone),
  unique (salon_id, user_id)
);

create type appointment_status as enum ('booked', 'confirmed', 'completed', 'cancelled', 'no_show');

create table appointments (
  id          uuid primary key default gen_random_uuid(),
  salon_id    uuid not null references salons,
  staff_id    uuid not null references staff,
  service_id  uuid not null references services,
  customer_id uuid not null references customers,
  starts_at   timestamptz not null,
  ends_at     timestamptz not null,
  busy_until  timestamptz not null,                         -- ends_at plus the service buffer
  status      appointment_status not null default 'booked',
  price_pence int not null,
  created_at  timestamptz not null default now(),
  check (starts_at < ends_at and ends_at <= busy_until),
  -- The rule the whole platform rests on: one person cannot be in two places.
  -- Two requests for the same time cannot both commit, whatever the application does.
  constraint no_double_booking exclude using gist (
    staff_id with =, tstzrange(starts_at, busy_until) with &&
  ) where (status in ('booked', 'confirmed', 'completed'))
);

-- Loyalty points are an append-only ledger. The balance is always the sum of the rows.
create table loyalty_ledger (
  id             bigint generated always as identity primary key,
  salon_id       uuid not null references salons,
  customer_id    uuid not null references customers,
  appointment_id uuid references appointments,
  points         int not null check (points <> 0),
  reason         text not null check (reason in ('earned', 'redeemed', 'adjusted')),
  created_at     timestamptz not null default now()
);
create unique index one_award_per_appointment on loyalty_ledger (appointment_id) where reason = 'earned';

create function _ledger_is_append_only() returns trigger language plpgsql as $$
begin
  raise exception 'ledger_is_append_only';
end $$;
create trigger ledger_append_only before update or delete on loyalty_ledger
  for each row execute function _ledger_is_append_only();

-- ---------------------------------------------------------------------------------------------
-- Availability
-- ---------------------------------------------------------------------------------------------

create function _within_hours(p_staff uuid, p_tz text, p_starts timestamptz, p_ends timestamptz)
returns boolean language sql stable as $$
  select exists (
    select 1 from working_hours w
    where w.staff_id = p_staff
      and w.weekday = extract(isodow from p_starts at time zone p_tz)::int
      and (p_starts at time zone p_tz)::date = (p_ends at time zone p_tz)::date
      and (p_starts at time zone p_tz)::time >= w.opens
      and (p_ends at time zone p_tz)::time <= w.closes)
$$;

create function _available_slots(p_salon uuid, p_service uuid, p_day date, p_staff uuid, p_now timestamptz)
returns table (staff_id uuid, starts_at timestamptz) language sql stable as $$
  with svc as (
    select s.id, s.duration_min, s.buffer_min, sa.timezone, sa.min_notice
    from services s join salons sa on sa.id = s.salon_id
    where s.id = p_service and s.salon_id = p_salon and s.active
  ), candidate as (
    select st.id as staff_id, g as starts_at,
           g + make_interval(mins => svc.duration_min) as ends_at,
           g + make_interval(mins => svc.duration_min + svc.buffer_min) as busy_until,
           svc.min_notice
    from svc
    join staff st on st.salon_id = p_salon and st.active and (p_staff is null or st.id = p_staff)
    join staff_services ss on ss.staff_id = st.id and ss.service_id = svc.id
    join working_hours w on w.staff_id = st.id and w.weekday = extract(isodow from p_day)::int
    cross join lateral generate_series(
      (p_day + w.opens) at time zone svc.timezone,
      (p_day + w.closes) at time zone svc.timezone - make_interval(mins => svc.duration_min),
      interval '15 minutes') g
  )
  select c.staff_id, c.starts_at
  from candidate c
  where c.starts_at >= p_now + c.min_notice
    and not exists (
      select 1 from appointments a
      where a.staff_id = c.staff_id and a.status in ('booked', 'confirmed', 'completed')
        and tstzrange(a.starts_at, a.busy_until) && tstzrange(c.starts_at, c.busy_until))
    and not exists (
      select 1 from time_off t
      where t.staff_id = c.staff_id and t.during && tstzrange(c.starts_at, c.ends_at))
  order by c.starts_at, c.staff_id
$$;

-- ---------------------------------------------------------------------------------------------
-- Booking, moving and cancelling. The p_now argument exists so the rules can be tested at any date.
-- ---------------------------------------------------------------------------------------------

create function _book(p_salon uuid, p_service uuid, p_customer uuid, p_starts timestamptz, p_staff uuid,
                      p_now timestamptz) returns uuid language plpgsql as $$
declare
  v_salon salons; v_svc services; v_staff uuid; v_id uuid; v_ends timestamptz; v_busy timestamptz;
begin
  select * into v_salon from salons where id = p_salon;
  select * into v_svc from services where id = p_service and salon_id = p_salon and active;
  if not found then raise exception 'unknown_service'; end if;
  if not exists (select 1 from customers where id = p_customer and salon_id = p_salon) then
    raise exception 'unknown_customer';
  end if;
  if date_trunc('minute', p_starts) <> p_starts or extract(minute from p_starts)::int % 15 <> 0 then
    raise exception 'invalid_start';
  end if;
  if p_starts < p_now + v_salon.min_notice then raise exception 'too_short_notice'; end if;
  v_ends := p_starts + make_interval(mins => v_svc.duration_min);
  v_busy := v_ends + make_interval(mins => v_svc.buffer_min);
  -- With no stylist chosen, try each eligible one, least busy that day first.
  for v_staff in
    select st.id from staff st
    join staff_services ss on ss.staff_id = st.id and ss.service_id = p_service
    where st.salon_id = p_salon and st.active and (p_staff is null or st.id = p_staff)
      and _within_hours(st.id, v_salon.timezone, p_starts, v_ends)
      and not exists (select 1 from time_off t where t.staff_id = st.id and t.during && tstzrange(p_starts, v_ends))
    order by (select count(*) from appointments a
              where a.staff_id = st.id and a.status in ('booked', 'confirmed')
                and (a.starts_at at time zone v_salon.timezone)::date = (p_starts at time zone v_salon.timezone)::date),
             st.id
  loop
    begin
      -- Bookings for one stylist are taken one at a time. The constraint is still the guarantee;
      -- the lock only stops simultaneous inserts from deadlocking on it. It is taken inside this
      -- block so that it is released if this stylist turns out to be taken.
      perform pg_advisory_xact_lock(hashtextextended(v_staff::text, 0));
      insert into appointments (salon_id, staff_id, service_id, customer_id, starts_at, ends_at, busy_until, price_pence)
      values (p_salon, v_staff, p_service, p_customer, p_starts, v_ends, v_busy, v_svc.price_pence)
      returning id into v_id;
      return v_id;
    exception when exclusion_violation then
      null;   -- someone took this stylist a moment ago: try the next one
    end;
  end loop;
  raise exception 'slot_unavailable';
end $$;

create function _cancel(p_appt uuid, p_by_staff boolean, p_now timestamptz) returns void language plpgsql as $$
declare v appointments; v_cutoff interval;
begin
  select * into v from appointments where id = p_appt for update;
  if not found or v.status not in ('booked', 'confirmed') then raise exception 'not_cancellable'; end if;
  select cancel_cutoff into v_cutoff from salons where id = v.salon_id;
  if not p_by_staff and p_now > v.starts_at - v_cutoff then raise exception 'too_late_to_cancel'; end if;
  update appointments set status = 'cancelled' where id = p_appt;
end $$;

create function _reschedule(p_appt uuid, p_new_starts timestamptz, p_by_staff boolean, p_now timestamptz)
returns void language plpgsql as $$
declare v appointments; v_salon salons; v_svc services; v_ends timestamptz;
begin
  select * into v from appointments where id = p_appt for update;
  if not found or v.status not in ('booked', 'confirmed') then raise exception 'not_reschedulable'; end if;
  select * into v_salon from salons where id = v.salon_id;
  select * into v_svc from services where id = v.service_id;
  if not p_by_staff and p_now > v.starts_at - v_salon.cancel_cutoff then raise exception 'too_late_to_move'; end if;
  if date_trunc('minute', p_new_starts) <> p_new_starts or extract(minute from p_new_starts)::int % 15 <> 0 then
    raise exception 'invalid_start';
  end if;
  if not p_by_staff and p_new_starts < p_now + v_salon.min_notice then raise exception 'too_short_notice'; end if;
  v_ends := p_new_starts + make_interval(mins => v_svc.duration_min);
  if not _within_hours(v.staff_id, v_salon.timezone, p_new_starts, v_ends)
     or exists (select 1 from time_off t where t.staff_id = v.staff_id and t.during && tstzrange(p_new_starts, v_ends)) then
    raise exception 'slot_unavailable';
  end if;
  perform pg_advisory_xact_lock(hashtextextended(v.staff_id::text, 0));
  begin
    -- One statement: the old time is given up only if the new one is free.
    update appointments
    set starts_at = p_new_starts, ends_at = v_ends, busy_until = v_ends + make_interval(mins => v_svc.buffer_min)
    where id = p_appt;
  exception when exclusion_violation then
    raise exception 'slot_unavailable';
  end;
end $$;

-- ---------------------------------------------------------------------------------------------
-- Loyalty
-- ---------------------------------------------------------------------------------------------

create function loyalty_balance(p_customer uuid) returns int language sql stable as $$
  select coalesce(sum(points), 0)::int from loyalty_ledger where customer_id = p_customer
$$;

create function _complete(p_appt uuid) returns int language plpgsql as $$
declare v appointments; v_points int;
begin
  select * into v from appointments where id = p_appt for update;
  if not found or v.status not in ('booked', 'confirmed', 'completed') then raise exception 'not_completable'; end if;
  update appointments set status = 'completed' where id = p_appt;
  select (v.price_pence / 100) * points_per_pound into v_points from salons where id = v.salon_id;
  if v_points > 0 then
    insert into loyalty_ledger (salon_id, customer_id, appointment_id, points, reason)
    values (v.salon_id, v.customer_id, v.id, v_points, 'earned')
    on conflict (appointment_id) where reason = 'earned' do nothing;   -- completing twice awards once
  end if;
  return loyalty_balance(v.customer_id);
end $$;

create function _redeem(p_customer uuid, p_points int) returns int language plpgsql as $$
declare v_salon uuid;
begin
  if p_points <= 0 then raise exception 'invalid_points'; end if;
  -- Lock the customer so two redemptions at once are judged one after the other.
  select salon_id into v_salon from customers where id = p_customer for update;
  if not found then raise exception 'unknown_customer'; end if;
  if loyalty_balance(p_customer) < p_points then raise exception 'insufficient_points'; end if;
  insert into loyalty_ledger (salon_id, customer_id, points, reason) values (v_salon, p_customer, -p_points, 'redeemed');
  return loyalty_balance(p_customer);
end $$;

-- ---------------------------------------------------------------------------------------------
-- What signed-in people may call. Identity always comes from auth.uid(), never from an argument.
-- ---------------------------------------------------------------------------------------------

create function my_salon() returns uuid language sql stable security definer set search_path = public as $$
  select salon_id from staff where user_id = auth.uid() and active
$$;

create function available_slots(p_salon uuid, p_service uuid, p_day date, p_staff uuid default null)
returns table (staff_id uuid, starts_at timestamptz)
language sql stable security definer set search_path = public as $$
  select * from _available_slots(p_salon, p_service, p_day, p_staff, now())
$$;

create function book_my_appointment(p_salon uuid, p_service uuid, p_starts timestamptz, p_staff uuid default null)
returns uuid language plpgsql security definer set search_path = public as $$
declare v_customer uuid;
begin
  select id into v_customer from customers where salon_id = p_salon and user_id = auth.uid();
  if not found then raise exception 'not_a_customer'; end if;
  return _book(p_salon, p_service, v_customer, p_starts, p_staff, now());
end $$;

create function _my_appointment(p_appt uuid) returns void language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from appointments a join customers c on c.id = a.customer_id
                 where a.id = p_appt and c.user_id = auth.uid()) then
    raise exception 'not_your_appointment';
  end if;
end $$;

create function cancel_my_appointment(p_appt uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _my_appointment(p_appt);
  perform _cancel(p_appt, false, now());
end $$;

create function reschedule_my_appointment(p_appt uuid, p_new_starts timestamptz) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _my_appointment(p_appt);
  perform _reschedule(p_appt, p_new_starts, false, now());
end $$;

create function _staff_owns(p_salon uuid) returns void language plpgsql security definer set search_path = public as $$
begin
  if p_salon is null or p_salon is distinct from my_salon() then raise exception 'not_your_salon'; end if;
end $$;

create function staff_complete(p_appt uuid) returns int
language plpgsql security definer set search_path = public as $$
begin
  perform _staff_owns((select salon_id from appointments where id = p_appt));
  return _complete(p_appt);
end $$;

create function staff_cancel(p_appt uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _staff_owns((select salon_id from appointments where id = p_appt));
  perform _cancel(p_appt, true, now());
end $$;

create function staff_redeem(p_customer uuid, p_points int) returns int
language plpgsql security definer set search_path = public as $$
begin
  perform _staff_owns((select salon_id from customers where id = p_customer));
  return _redeem(p_customer, p_points);
end $$;

-- ---------------------------------------------------------------------------------------------
-- Row-level security: a salon's staff see their salon, a customer sees their own records.
-- Nobody writes to these tables directly from the browser. Changes go through the functions above.
-- ---------------------------------------------------------------------------------------------

alter table salons enable row level security;
alter table staff enable row level security;
alter table services enable row level security;
alter table staff_services enable row level security;
alter table working_hours enable row level security;
alter table time_off enable row level security;
alter table customers enable row level security;
alter table appointments enable row level security;
alter table loyalty_ledger enable row level security;

create policy staff_read_salon on salons for select to authenticated using (id = my_salon());
create policy staff_read_staff on staff for select to authenticated using (salon_id = my_salon());
-- Anyone choosing a stylist may see who works at a salon and what they offer, but only the
-- public columns (see the column grant below), never which login belongs to whom.
create policy anyone_reads_active_staff on staff for select to anon, authenticated using (active);
create policy anyone_reads_staff_services on staff_services for select to anon, authenticated using (true);
create policy anyone_reads_services on services for select to anon, authenticated using (active);
create policy staff_read_hours on working_hours for select to authenticated
  using (staff_id in (select id from staff where salon_id = my_salon()));
create policy staff_read_time_off on time_off for select to authenticated
  using (staff_id in (select id from staff where salon_id = my_salon()));
create policy staff_read_customers on customers for select to authenticated using (salon_id = my_salon());
create policy customer_reads_self on customers for select to authenticated using (user_id = auth.uid());
create policy staff_read_appointments on appointments for select to authenticated using (salon_id = my_salon());
create policy customer_reads_own_appointments on appointments for select to authenticated
  using (customer_id in (select id from customers where user_id = auth.uid()));
create policy staff_read_ledger on loyalty_ledger for select to authenticated using (salon_id = my_salon());
create policy customer_reads_own_ledger on loyalty_ledger for select to authenticated
  using (customer_id in (select id from customers where user_id = auth.uid()));

grant select on salons, services, staff_services, working_hours, time_off, customers, appointments,
  loyalty_ledger to authenticated;
grant select (id, salon_id, name, active) on staff to anon, authenticated;
grant select on services, staff_services to anon;

grant execute on function available_slots(uuid, uuid, date, uuid) to anon, authenticated;
grant execute on function my_salon(), loyalty_balance(uuid), book_my_appointment(uuid, uuid, timestamptz, uuid),
  cancel_my_appointment(uuid), reschedule_my_appointment(uuid, timestamptz), staff_complete(uuid),
  staff_cancel(uuid), staff_redeem(uuid, int) to authenticated;
