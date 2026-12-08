import os
import uuid
from contextlib import contextmanager
from pathlib import Path
from types import SimpleNamespace

import psycopg
import pytest

ROOT = Path(__file__).resolve().parent.parent
ADMIN = os.environ.get("TEST_DATABASE_URL", "postgresql://postgres@127.0.0.1:55432/postgres")
NOW = "2027-02-20T12:00:00+00"      # the tests' fixed "current time"
MONDAY = "2027-03-01"               # London is on UTC this day


@pytest.fixture(scope="session")
def dsn():
    name = f"booking_lab_{uuid.uuid4().hex[:10]}"
    with psycopg.connect(ADMIN, autocommit=True) as c:
        c.execute(f"create database {name}")
    url = ADMIN.rsplit("/", 1)[0] + "/" + name
    with psycopg.connect(url, autocommit=True) as c:
        c.execute((ROOT / "tests" / "supabase_stub.sql").read_text())
        c.execute((ROOT / "db" / "001_schema.sql").read_text())
    yield url
    with psycopg.connect(ADMIN, autocommit=True) as c:
        c.execute(f"drop database {name} with (force)")


@pytest.fixture
def db(dsn):
    ids = SimpleNamespace(**{k: str(uuid.uuid4()) for k in (
        "salon", "other_salon", "ana", "ben", "zed", "cut", "colour", "other_cut",
        "cara", "dan", "other_customer", "ana_user", "cara_user", "dan_user", "zed_user")})
    with psycopg.connect(dsn, autocommit=True) as c:
        c.execute("truncate salons, staff, services, staff_services, working_hours, time_off, customers, "
                  "appointments, loyalty_ledger restart identity cascade")
        c.execute("insert into salons (id, name) values (%s, 'Riverside Hair'), (%s, 'Other Salon')",
                  (ids.salon, ids.other_salon))
        c.execute("insert into staff (id, salon_id, user_id, name) values (%s,%s,%s,'Ana'), (%s,%s,null,'Ben'), "
                  "(%s,%s,%s,'Zed')", (ids.ana, ids.salon, ids.ana_user, ids.ben, ids.salon,
                                       ids.zed, ids.other_salon, ids.zed_user))
        c.execute("insert into services (id, salon_id, name, duration_min, buffer_min, price_pence) values "
                  "(%s,%s,'Cut',45,15,3500), (%s,%s,'Colour',120,15,9000), (%s,%s,'Cut',45,15,3000)",
                  (ids.cut, ids.salon, ids.colour, ids.salon, ids.other_cut, ids.other_salon))
        c.execute("insert into staff_services values (%s,%s), (%s,%s), (%s,%s), (%s,%s)",
                  (ids.ana, ids.cut, ids.ben, ids.cut, ids.ana, ids.colour, ids.zed, ids.other_cut))
        for person in (ids.ana, ids.ben, ids.zed):
            c.execute("insert into working_hours select %s, d, '09:00', '17:00' from generate_series(1, 6) d", (person,))
        c.execute("insert into customers (id, salon_id, user_id, name, phone) values (%s,%s,%s,'Cara','07000000001'), "
                  "(%s,%s,%s,'Dan','07000000002'), (%s,%s,null,'Eve','07000000003')",
                  (ids.cara, ids.salon, ids.cara_user, ids.dan, ids.salon, ids.dan_user,
                   ids.other_customer, ids.other_salon))
    ids.dsn = dsn
    return ids


def run(dsn, sql, params=()):
    """One statement on its own connection. Returns rows, or raises the database error."""
    with psycopg.connect(dsn, autocommit=True, options="-c timezone=UTC") as c:
        cur = c.execute(sql, params)
        return cur.fetchall() if cur.description else []


@contextmanager
def signed_in(dsn, user_id=None):
    """A connection that behaves like a Supabase request from this user (or an anonymous visitor)."""
    with psycopg.connect(dsn, autocommit=True, options="-c timezone=UTC") as c:
        c.execute("select set_config('request.jwt.claim.sub', %s, false)", (user_id or "",))
        c.execute("set role authenticated" if user_id else "set role anon")
        yield c


def book(db, starts, service=None, customer=None, staff="ana", now=NOW):
    staff_id = getattr(db, staff) if staff else None
    return str(run(db.dsn, "select _book(%s,%s,%s,%s,%s,%s)",
                   (db.salon, service or db.cut, customer or db.cara, starts, staff_id, now))[0][0])
