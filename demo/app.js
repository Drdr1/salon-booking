// Booking demo: the real schema running on PostgreSQL in the browser (PGlite).
// Every action goes through the same functions and security rules a hosted Supabase project would use.
import { PGlite } from 'pglite'
import { btree_gist } from 'pglite/btree_gist'

const SALON = '00000000-0000-0000-0000-000000000001'
const TZ = 'Europe/London'
const USERS = {
  cara: { uid: '00000000-0000-0000-0000-0000000000e1', staff: false },
  ana: { uid: '00000000-0000-0000-0000-0000000000f1', staff: true },
}
const MESSAGES = {
  slot_unavailable: 'That time is no longer free. Pick another.',
  too_short_notice: 'Visits need at least 2 hours of notice.',
  too_late_to_cancel: 'Online cancelling closes 24 hours before a visit. Ask the salon to cancel it.',
  too_late_to_move: 'Online changes close 24 hours before a visit. Ask the salon to move it.',
  insufficient_points: 'This customer does not have enough points.',
  not_cancellable: 'This visit can no longer be cancelled.',
}

const app = document.getElementById('app')
const state = { user: 'cara', service: null, staff: '', day: null, slot: null, moving: null, note: null }
let pg

const esc = (s) => String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]))
const fmt = (opts) => new Intl.DateTimeFormat('en-GB', { timeZone: TZ, ...opts })
const time = (d) => fmt({ hour: '2-digit', minute: '2-digit' }).format(new Date(d))
const dayLong = (d) => fmt({ weekday: 'long', day: 'numeric', month: 'long' }).format(new Date(d))
const money = (pence) => '£' + (pence / 100).toFixed(2)
const isoDay = (d) => fmt({ year: 'numeric', month: '2-digit', day: '2-digit' }).format(d).split('/').reverse().join('-')
const nextDays = () => Array.from({ length: 7 }, (_, i) => new Date(Date.now() + i * 86400000))

// Run queries as the person chosen in the header, exactly as a signed-in request would.
async function as(fn) {
  return pg.transaction(async (tx) => {
    await tx.query("select set_config('request.jwt.claim.sub', $1, true)", [USERS[state.user].uid])
    await tx.exec('set local role authenticated')
    return fn(tx)
  })
}
const rows = (sql, params = []) => as((tx) => tx.query(sql, params)).then((r) => r.rows)

async function act(fn, done) {
  try {
    await fn()
    state.note = { good: true, text: done }
  } catch (e) {
    const key = Object.keys(MESSAGES).find((k) => String(e.message).includes(k))
    state.note = { good: false, text: key ? MESSAGES[key] : String(e.message) }
  }
  state.slot = null
  await render()
}

async function customerView() {
  const services = await rows('select id, name, duration_min, price_pence from services where salon_id = $1 order by price_pence', [SALON])
  const staff = await rows('select id, name from staff where salon_id = $1 and active order by name', [SALON])
  const offers = await rows('select staff_id, service_id from staff_services')
  const visits = await rows(`select a.id, a.starts_at, a.status, a.service_id, a.staff_id, s.name as service, st.name as stylist
    from appointments a join services s on s.id = a.service_id join staff st on st.id = a.staff_id
    where a.status in ('booked', 'confirmed', 'completed') order by a.starts_at`)
  const me = (await rows('select id, name, loyalty_balance(id) as points from customers'))[0]

  if (state.moving) { state.service = state.moving.service_id; state.staff = state.moving.staff_id }
  state.service ??= services[1].id
  state.day ??= isoDay(nextDays()[1])
  const able = staff.filter((p) => offers.some((o) => o.staff_id === p.id && o.service_id === state.service))
  if (state.staff && !able.some((p) => p.id === state.staff)) state.staff = ''
  const slots = await rows('select staff_id, starts_at from available_slots($1, $2, $3, $4)',
    [SALON, state.service, state.day, state.staff || null])
  const times = [...new Map(slots.map((s) => [new Date(s.starts_at).toISOString(), s])).keys()]
  const service = services.find((s) => s.id === state.service)
  const stylist = staff.find((p) => p.id === state.staff)

  const heading = state.moving
    ? `Pick a new time for your ${esc(state.moving.service)} with ${esc(state.moving.stylist)}`
    : 'Book a visit'
  app.innerHTML = `
  <section>
    <h2>${heading}</h2>
    ${state.moving ? '' : `
    <div class="options">${services.map((s) => `
      <label class="option ${s.id === state.service ? 'on' : ''}">
        <input type="radio" name="service" value="${s.id}" ${s.id === state.service ? 'checked' : ''}>
        <span>${esc(s.name)} <span class="muted">${s.duration_min} min</span></span><span>${money(s.price_pence)}</span>
      </label>`).join('')}</div>
    <h3>With</h3>
    <div class="row">
      <button class="chip" data-staff="" aria-pressed="${state.staff === ''}">Any stylist</button>
      ${able.map((p) => `<button class="chip" data-staff="${p.id}" aria-pressed="${state.staff === p.id}">${esc(p.name)}</button>`).join('')}
    </div>`}
    <h3>Day</h3>
    <div class="row days">${nextDays().map((d) => `
      <button class="chip" data-day="${isoDay(d)}" aria-pressed="${state.day === isoDay(d)}">
        ${fmt({ weekday: 'short' }).format(d)}<small>${fmt({ day: 'numeric', month: 'short' }).format(d)}</small></button>`).join('')}</div>
    <h3>Free times</h3>
    ${times.length ? `<div class="times">${times.map((t) => `
      <button data-slot="${t}" aria-pressed="${state.slot === t}">${time(t)}</button>`).join('')}</div>`
      : `<p class="muted">No free times on ${dayLong(state.day + 'T12:00:00Z')}. The salon is closed on Sundays, and visits need 2 hours of notice. Try another day.</p>`}
    ${state.slot ? `
    <div class="confirm ${state.moving ? 'moving' : ''}">
      <span><strong>${esc(service.name)}</strong> ${stylist ? 'with ' + esc(stylist.name) : 'with the first free stylist'},
        ${dayLong(state.slot)} at ${time(state.slot)}</span>
      <span class="row">
        ${state.moving ? '<button data-act="stop-move">Keep the old time</button>' : ''}
        <button class="primary" data-act="${state.moving ? 'move' : 'book'}">${state.moving ? 'Move visit' : 'Book visit'}</button>
      </span>
    </div>` : (state.moving ? '<p><button class="quiet" data-act="stop-move">Keep the old time</button></p>' : '')}
    ${state.note ? `<p class="msg ${state.note.good ? 'good' : 'bad'}">${esc(state.note.text)}</p>` : ''}
  </section>
  <aside>
    <h2>Your visits</h2>
    ${visits.length ? visits.map((v) => `
      <div class="visit mine">
        <strong>${esc(v.service)} with ${esc(v.stylist)}</strong>
        <span>${dayLong(v.starts_at)} at ${time(v.starts_at)}</span>
        ${v.status === 'completed' ? '<div class="muted">Completed</div>' : `
        <div class="row" style="margin-top:8px">
          <button data-act="start-move" data-id="${v.id}">Move</button>
          <button data-act="cancel" data-id="${v.id}">Cancel visit</button>
        </div>`}
      </div>`).join('') : '<p class="muted">You have no visits booked. Pick a service and a time to book one.</p>'}
    <h3>Loyalty points</h3>
    <div class="points">${me.points}</div>
    <p class="muted">You earn 1 point for every £1 once a visit is completed. Switch to Ana to complete a visit and watch this change.</p>
    <p class="muted">As a customer you can see free times and your own visits only. Other customers' bookings are hidden by the database.</p>
  </aside>`
  app.dataset.visits = JSON.stringify(visits)
}

async function staffView() {
  state.day ??= isoDay(nextDays()[1])
  const diary = await rows(`select a.id, a.starts_at, a.ends_at, a.status, c.name as customer, s.name as service, st.name as stylist
    from appointments a join customers c on c.id = a.customer_id join services s on s.id = a.service_id
    join staff st on st.id = a.staff_id
    where (a.starts_at at time zone '${TZ}')::date = $1 and a.status <> 'cancelled' order by a.starts_at, st.name`, [state.day])
  const customers = await rows('select id, name, loyalty_balance(id) as points from customers order by name')
  app.innerHTML = `
  <section>
    <h2>Diary</h2>
    <div class="row days">${nextDays().map((d) => `
      <button class="chip" data-day="${isoDay(d)}" aria-pressed="${state.day === isoDay(d)}">
        ${fmt({ weekday: 'short' }).format(d)}<small>${fmt({ day: 'numeric', month: 'short' }).format(d)}</small></button>`).join('')}</div>
    ${diary.length ? `<table>
      <tr><th>Time</th><th>Customer</th><th>Service</th><th>Stylist</th><th></th></tr>
      ${diary.map((a) => `<tr class="${a.status === 'completed' ? 'done' : ''}">
        <td>${time(a.starts_at)} to ${time(a.ends_at)}</td><td>${esc(a.customer)}</td><td>${esc(a.service)}</td><td>${esc(a.stylist)}</td>
        <td>${a.status === 'completed' ? 'Completed' : `<span class="row">
          <button data-act="complete" data-id="${a.id}">Mark completed</button>
          <button data-act="staff-cancel" data-id="${a.id}">Cancel</button></span>`}</td></tr>`).join('')}
    </table>` : `<p class="muted" style="margin-top:16px">Nothing is booked for ${dayLong(state.day + 'T12:00:00Z')}.</p>`}
    ${state.note ? `<p class="msg ${state.note.good ? 'good' : 'bad'}">${esc(state.note.text)}</p>` : ''}
  </section>
  <aside>
    <h2>Customers</h2>
    <table>
      <tr><th>Name</th><th>Points</th><th></th></tr>
      ${customers.map((c) => `<tr><td>${esc(c.name)}</td><td>${c.points}</td>
        <td><button data-act="redeem" data-id="${c.id}">Redeem 10</button></td></tr>`).join('')}
    </table>
    <p class="muted" style="margin-top:14px">Staff see every booking for their own salon, and can cancel at any time. Completing a visit awards its points once.</p>
  </aside>`
}

async function render() {
  document.querySelectorAll('[data-user]').forEach((b) => b.setAttribute('aria-pressed', b.dataset.user === state.user))
  await (USERS[state.user].staff ? staffView() : customerView())
  state.note = null
}

document.addEventListener('change', async (e) => {
  if (e.target.name === 'service') { state.service = e.target.value; state.slot = null; await render() }
})

document.addEventListener('click', async (e) => {
  const b = e.target.closest('button')
  if (!b) return
  const d = b.dataset
  if (d.user) { Object.assign(state, { user: d.user, slot: null, moving: null }); return render() }
  if ('staff' in d) { state.staff = d.staff; state.slot = null; return render() }
  if (d.day) { state.day = d.day; state.slot = null; return render() }
  if (d.slot) { state.slot = d.slot; return render() }
  switch (d.act) {
    case 'book':
      return act(() => rows('select book_my_appointment($1, $2, $3, $4)', [SALON, state.service, state.slot, state.staff || null]),
        'Booked. Your visit is in the list.')
    case 'start-move':
      state.moving = JSON.parse(app.dataset.visits).find((v) => v.id === d.id)
      state.slot = null
      return render()
    case 'stop-move':
      state.moving = null; state.slot = null
      return render()
    case 'move': {
      const id = state.moving.id, to = state.slot
      state.moving = null
      return act(() => rows('select reschedule_my_appointment($1, $2)', [id, to]), 'Moved. Your old time is free again.')
    }
    case 'cancel':
      return act(() => rows('select cancel_my_appointment($1)', [d.id]), 'Cancelled. The time is free again.')
    case 'complete':
      return act(() => rows('select staff_complete($1)', [d.id]), 'Marked completed. Points were added to the customer.')
    case 'staff-cancel':
      return act(() => rows('select staff_cancel($1)', [d.id]), 'Cancelled. The time is free again.')
    case 'redeem':
      return act(() => rows('select staff_redeem($1, 10)', [d.id]), 'Redeemed 10 points.')
  }
})

async function boot() {
  pg = new PGlite({ extensions: { btree_gist } })
  for (const file of ['supabase_stub.sql', '001_schema.sql', 'seed.sql']) {
    await pg.exec(await (await fetch(file)).text())
  }
  await render()
}

boot().catch((e) => { app.innerHTML = `<p class="msg bad">The demo could not start: ${esc(e.message)}</p>` })
