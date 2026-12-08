-- Demo data: one salon, two stylists, three services, three customers and a few visits already booked.
insert into salons (id, name) values ('00000000-0000-0000-0000-000000000001', 'Riverside Hair');

insert into staff (id, salon_id, user_id, name) values
  ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-0000000000f1', 'Ana'),
  ('00000000-0000-0000-0000-0000000000a2', '00000000-0000-0000-0000-000000000001', null, 'Ben');

insert into services (id, salon_id, name, duration_min, buffer_min, price_pence) values
  ('00000000-0000-0000-0000-0000000000c1', '00000000-0000-0000-0000-000000000001', 'Blow dry', 30, 0, 2500),
  ('00000000-0000-0000-0000-0000000000c2', '00000000-0000-0000-0000-000000000001', 'Cut and finish', 45, 15, 3500),
  ('00000000-0000-0000-0000-0000000000c3', '00000000-0000-0000-0000-000000000001', 'Full colour', 120, 15, 9000);

insert into staff_services values
  ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000c1'),
  ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000c2'),
  ('00000000-0000-0000-0000-0000000000a1', '00000000-0000-0000-0000-0000000000c3'),
  ('00000000-0000-0000-0000-0000000000a2', '00000000-0000-0000-0000-0000000000c1'),
  ('00000000-0000-0000-0000-0000000000a2', '00000000-0000-0000-0000-0000000000c2');

insert into working_hours
  select s.id, d, '09:00', '17:00' from staff s cross join generate_series(1, 6) d;   -- Monday to Saturday

insert into customers (id, salon_id, user_id, name, phone) values
  ('00000000-0000-0000-0000-0000000000d1', '00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-0000000000e1', 'Cara Whitlock', '07000 000001'),
  ('00000000-0000-0000-0000-0000000000d2', '00000000-0000-0000-0000-000000000001', null, 'Dan Okafor', '07000 000002'),
  ('00000000-0000-0000-0000-0000000000d3', '00000000-0000-0000-0000-000000000001', null, 'Eve Lindqvist', '07000 000003');

insert into loyalty_ledger (salon_id, customer_id, points, reason) values
  ('00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-0000000000d1', 40, 'adjusted'),
  ('00000000-0000-0000-0000-000000000001', '00000000-0000-0000-0000-0000000000d2', 15, 'adjusted');

-- Other people's visits over the coming week, so the diary is not empty. Closed days are skipped.
do $$
declare r record;
begin
  for r in select * from (values
      (1, '10:00', 'a1', 'c2', 'd2'), (1, '13:30', 'a1', 'c3', 'd3'), (1, '11:15', 'a2', 'c1', 'd3'),
      (2, '09:30', 'a2', 'c2', 'd2'), (2, '14:00', 'a1', 'c2', 'd3'), (3, '10:30', 'a1', 'c3', 'd2'),
      (3, '15:00', 'a2', 'c2', 'd3'), (4, '12:00', 'a1', 'c1', 'd2'), (5, '09:00', 'a2', 'c2', 'd3')
    ) v(day_offset, at, staff, service, customer)
  loop
    begin
      perform _book('00000000-0000-0000-0000-000000000001',
                    ('00000000-0000-0000-0000-0000000000' || r.service)::uuid,
                    ('00000000-0000-0000-0000-0000000000' || r.customer)::uuid,
                    ((current_date + r.day_offset) + r.at::time) at time zone 'Europe/London',
                    ('00000000-0000-0000-0000-0000000000' || r.staff)::uuid,
                    now() - interval '30 days');
    exception when others then null;
    end;
  end loop;
end $$;
