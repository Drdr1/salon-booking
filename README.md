# salon-booking

The booking and loyalty rules for a multi-salon platform on Supabase, written as PostgreSQL and proven with tests that attack them concurrently.

Everything that must never go wrong is enforced in the database, so no screen, API client or bug in the front end can get round it.

## Try it

**Live demo: https://drdr1.github.io/salon-booking/**

The demo runs this exact schema on PostgreSQL inside your browser. Book a visit as a customer, move or cancel it, then switch to salon staff to see the diary, complete the visit and watch the loyalty points arrive. Nothing leaves the page, and it resets on reload.

## What it guarantees

| Rule | How it is enforced | Test |
| --- | --- | --- |
| A stylist is never double booked, buffers included | Exclusion constraint on the stylist and the busy time range | 20 simultaneous bookings of one slot: exactly 1 succeeds |
| "Any stylist" bookings never overbook | Tries each eligible stylist, least busy first | 12 simultaneous requests, 2 stylists: exactly 2 succeed |
| Slots respect working hours, time off, service length, buffer and minimum notice | One availability function used by booking and by the slot list | One booking removes exactly the 7 overlapping slots of 30 |
| Opening time follows the local clock across daylight saving | Times are built in the salon's time zone | 09:00 local before and after the change |
| Customers cannot cancel or move inside the cut-off; staff can | Checked in the function, not the screen | Cancel 23 hours before is refused |
| A failed move keeps the original appointment | The move is one statement | Move onto a taken slot leaves the booking where it was |
| Loyalty points are awarded once per visit | Append-only ledger with one award per appointment | Completing a visit 8 times at once awards once |
| Points cannot be overdrawn | Redemptions for a customer are judged one at a time | 10 simultaneous redemptions against 100 points: 3 succeed |
| Each salon sees only its own data, each customer only their own | Row-level security, identity from `auth.uid()` | Staff, customer, other-salon staff and anonymous visitor |

## Layout

- `db/001_schema.sql` is the whole thing: tables, the constraint, availability, booking, moving, cancelling, loyalty, the functions signed-in users may call, and the security policies.
- `tests/` runs 14 tests against a real PostgreSQL, each concurrent test on separate connections.
- `demo/` is the booking page. `demo/build.sh` assembles the static site that GitHub Pages serves.

## Run it

```bash
pip install pytest "psycopg[binary]"
TEST_DATABASE_URL=postgresql://postgres:postgres@localhost:5432/postgres pytest -q
```

The tests create and drop their own database. `tests/supabase_stub.sql` stands in for the `anon` and `authenticated` roles and `auth.uid()`, so no Supabase project is needed.

## Limits

- The demo page is a small sample front end, not a finished product. In the browser there is one user at a time, so the concurrency guarantees are shown by the tests, not by the demo.
- Payments, memberships and reporting are not modelled.
- It is tested on PostgreSQL 16 with a stub for Supabase's roles, not on a hosted Supabase project.
- A stylist's working hours cannot cross midnight.
