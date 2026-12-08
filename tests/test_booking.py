from concurrent.futures import ThreadPoolExecutor

import psycopg
import pytest

from conftest import MONDAY, NOW, book, run, signed_in


def slots(db, staff=None, service=None, day=MONDAY, now=NOW):
    return run(db.dsn, "select staff_id::text, starts_at from _available_slots(%s,%s,%s,%s,%s)",
               (db.salon, service or db.cut, day, staff, now))


def outcomes(fn, n):
    def attempt(i):
        try:
            return ("ok", fn(i))
        except psycopg.Error as e:
            return ("error", str(e).splitlines()[0])
    with ThreadPoolExecutor(n) as pool:
        return list(pool.map(attempt, range(n)))


# ---- availability -------------------------------------------------------------------------------

def test_open_day_then_one_booking_removes_exactly_the_overlapping_slots(db):
    assert len(slots(db, db.ana)) == 30                      # 09:00 to 16:15, every 15 minutes
    book(db, "2027-03-01 10:00+00")                          # 45 min cut + 15 min buffer: busy 10:00-11:00
    left = [s.strftime("%H:%M") for _, s in slots(db, db.ana)]
    assert len(left) == 23
    assert "09:00" in left and "11:00" in left
    assert not {"09:15", "10:00", "10:45"} & set(left)       # each would run into the booking or its buffer
    assert len(slots(db, db.ben)) == 30                      # the other stylist is unaffected


def test_buffer_is_respected_and_the_slot_right_after_it_is_free(db):
    book(db, "2027-03-01 10:00+00")
    with pytest.raises(psycopg.Error, match="slot_unavailable"):
        book(db, "2027-03-01 10:45+00", customer=db.dan)
    book(db, "2027-03-01 11:00+00", customer=db.dan)


def test_hours_time_off_notice_and_ownership_are_enforced(db):
    for starts, error in [("2027-03-01 16:30+00", "slot_unavailable"),      # would end after closing
                          ("2027-02-28 10:00+00", "slot_unavailable"),      # Sunday: not a working day
                          ("2027-03-01 10:05+00", "invalid_start"),
                          ("2027-02-20 13:00+00", "too_short_notice")]:
        with pytest.raises(psycopg.Error, match=error):
            book(db, starts)
    run(db.dsn, "insert into time_off (staff_id, during) values (%s, '[2027-03-01 12:00+00, 2027-03-01 14:00+00)')",
        (db.ana,))
    with pytest.raises(psycopg.Error, match="slot_unavailable"):
        book(db, "2027-03-01 13:00+00")
    assert all(s.hour not in (12, 13) for _, s in slots(db, db.ana))
    with pytest.raises(psycopg.Error, match="unknown_service"):
        book(db, "2027-03-01 10:00+00", service=db.other_cut)                # another salon's service
    with pytest.raises(psycopg.Error, match="unknown_customer"):
        book(db, "2027-03-01 10:00+00", customer=db.other_customer)


def test_opening_time_follows_local_clock_across_the_change_to_summer_time(db):
    before = slots(db, db.ana, day="2027-03-22")[0][1]       # Monday before the clocks change
    after = slots(db, db.ana, day="2027-03-29")[0][1]        # Monday after
    assert (before.utctimetuple().tm_hour, after.utctimetuple().tm_hour) == (9, 8)   # 09:00 local both days


# ---- concurrency --------------------------------------------------------------------------------

def test_twenty_people_booking_the_same_slot_exactly_one_wins(db):
    got = outcomes(lambda i: book(db, "2027-03-01 10:00+00"), 20)
    assert sum(kind == "ok" for kind, _ in got) == 1
    assert all("slot_unavailable" in msg for kind, msg in got if kind == "error")
    assert run(db.dsn, "select count(*) from appointments")[0][0] == 1


def test_any_stylist_booking_fills_each_stylist_once_and_never_overbooks(db):
    got = outcomes(lambda i: book(db, "2027-03-01 10:00+00", staff=None), 12)
    assert sum(kind == "ok" for kind, _ in got) == 2         # two stylists do cuts
    assert all("slot_unavailable" in msg for kind, msg in got if kind == "error")
    assert run(db.dsn, "select count(distinct staff_id), count(*) from appointments")[0] == (2, 2)


def test_overlapping_start_times_cannot_both_be_booked(db):
    times = ["2027-03-01 10:00+00", "2027-03-01 10:15+00", "2027-03-01 10:30+00", "2027-03-01 10:45+00"]
    got = outcomes(lambda i: book(db, times[i % 4]), 16)
    assert sum(kind == "ok" for kind, _ in got) == 1
    assert all("slot_unavailable" in msg for kind, msg in got if kind == "error")


# ---- cancelling and moving ----------------------------------------------------------------------

def test_customer_cancel_cutoff_and_the_slot_reopens(db):
    appt = book(db, "2027-03-01 10:00+00")
    with pytest.raises(psycopg.Error, match="too_late_to_cancel"):
        run(db.dsn, "select _cancel(%s, false, '2027-02-28 11:00+00')", (appt,))    # 23 hours before
    run(db.dsn, "select _cancel(%s, true, '2027-02-28 11:00+00')", (appt,))          # staff may
    assert len(slots(db, db.ana)) == 30
    book(db, "2027-03-01 10:00+00", customer=db.dan)


def test_failed_move_keeps_the_original_and_a_move_may_overlap_its_own_old_time(db):
    mine = book(db, "2027-03-01 10:00+00")
    book(db, "2027-03-01 14:00+00", customer=db.dan)
    with pytest.raises(psycopg.Error, match="slot_unavailable"):
        run(db.dsn, "select _reschedule(%s, '2027-03-01 14:30+00', false, %s)", (mine, NOW))
    assert run(db.dsn, "select starts_at from appointments where id = %s", (mine,))[0][0].hour == 10
    run(db.dsn, "select _reschedule(%s, '2027-03-01 10:15+00', false, %s)", (mine, NOW))
    assert run(db.dsn, "select extract(minute from starts_at)::int from appointments where id = %s", (mine,))[0][0] == 15


# ---- loyalty ------------------------------------------------------------------------------------

def test_points_are_awarded_once_however_often_the_visit_is_completed(db):
    appt = book(db, "2027-03-01 10:00+00")
    got = outcomes(lambda i: run(db.dsn, "select _complete(%s)", (appt,))[0][0], 8)
    assert all(kind == "ok" for kind, _ in got)
    assert run(db.dsn, "select loyalty_balance(%s)", (db.cara,))[0][0] == 35        # a 35.00 cut, 1 point per pound


def test_concurrent_redemptions_cannot_overdraw_the_balance(db):
    run(db.dsn, "insert into loyalty_ledger (salon_id, customer_id, points, reason) values (%s,%s,100,'adjusted')",
        (db.salon, db.cara))
    got = outcomes(lambda i: run(db.dsn, "select _redeem(%s, 30)", (db.cara,))[0][0], 10)
    assert sum(kind == "ok" for kind, _ in got) == 3
    assert all("insufficient_points" in msg for kind, msg in got if kind == "error")
    assert run(db.dsn, "select loyalty_balance(%s)", (db.cara,))[0][0] == 10


def test_ledger_rows_cannot_be_changed_or_removed(db):
    run(db.dsn, "insert into loyalty_ledger (salon_id, customer_id, points, reason) values (%s,%s,5,'adjusted')",
        (db.salon, db.cara))
    for sql in ("update loyalty_ledger set points = 500", "delete from loyalty_ledger"):
        with pytest.raises(psycopg.Error, match="ledger_is_append_only"):
            run(db.dsn, sql)


# ---- who can see and do what --------------------------------------------------------------------

def test_customers_staff_and_visitors_see_only_what_is_theirs(db):
    book(db, "2027-03-01 10:00+00", customer=db.cara)
    book(db, "2027-03-01 11:00+00", customer=db.dan)
    run(db.dsn, "select _book(%s,%s,%s,'2027-03-01 10:00+00',%s,%s)",
        (db.other_salon, db.other_cut, db.other_customer, db.zed, NOW))
    count = "select count(*) from appointments"
    with signed_in(db.dsn, db.cara_user) as c:
        assert c.execute(count).fetchone()[0] == 1
        assert c.execute("select count(*) from customers").fetchone()[0] == 1
    with signed_in(db.dsn, db.ana_user) as c:
        assert c.execute(count).fetchone()[0] == 2           # her salon's two, not the other salon's
    with signed_in(db.dsn, db.zed_user) as c:
        assert c.execute(count).fetchone()[0] == 1
    with signed_in(db.dsn, db.cara_user) as c:               # stylist names are public, their logins are not
        assert c.execute("select count(*) from (select name from staff where salon_id = %s) s", (db.salon,)).fetchone()[0] == 2
        with pytest.raises(psycopg.Error, match="permission denied"):
            c.execute("select user_id from staff")
    with signed_in(db.dsn) as c:                             # not signed in
        assert c.execute("select count(*) from available_slots(%s,%s,'2030-03-04')", (db.salon, db.cut)).fetchone()[0] == 60
        with pytest.raises(psycopg.Error, match="permission denied"):
            c.execute(count)


def test_people_can_only_act_through_their_own_identity(db):
    with signed_in(db.dsn, db.cara_user) as c:
        mine = c.execute("select book_my_appointment(%s,%s,'2030-03-04 10:00+00')", (db.salon, db.cut)).fetchone()[0]
        for sql, error in [("select _book(%s,%s,%s,'2030-03-04 12:00+00',null,now())", "permission denied"),
                           ("insert into appointments select * from appointments", "permission denied"),
                           ("select staff_complete(%s)", "not_your_salon")]:
            params = (db.salon, db.cut, db.dan) if "_book" in sql else ((mine,) if "%s" in sql else ())
            with pytest.raises(psycopg.Error, match=error):
                c.execute(sql, params)
    with signed_in(db.dsn, db.dan_user) as c:
        with pytest.raises(psycopg.Error, match="not_your_appointment"):
            c.execute("select cancel_my_appointment(%s)", (mine,))
    with signed_in(db.dsn, db.zed_user) as c:                # staff of a different salon
        with pytest.raises(psycopg.Error, match="not_your_salon"):
            c.execute("select staff_complete(%s)", (mine,))
    with signed_in(db.dsn, db.ana_user) as c:
        assert c.execute("select staff_complete(%s)", (mine,)).fetchone()[0] == 35
    with signed_in(db.dsn, db.cara_user) as c:
        assert c.execute("select loyalty_balance(%s)", (db.cara,)).fetchone()[0] == 35
        assert c.execute("select loyalty_balance(%s)", (db.dan,)).fetchone()[0] == 0   # cannot read another's
