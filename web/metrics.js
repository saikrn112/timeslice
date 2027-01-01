// The Metrics tab, laid out and worded as `MetricsScreen` in the installed app. The server sends every figure,
// computed by the Mac's own code; this file only draws them.

import { compact, el, ring, rings, svg, swipeable, two } from './ui.js';

const UNITS = ['D', 'W', 'M', '6M', 'Y', 'All'];
const DEVICE = ['#5E9CFF', '#C58AF9', '#4DD6A8', '#F2A65A', '#9AA5B1'];
const VERDICT = { over: 'var(--sys-red)', behind: 'var(--sys-orange)', onPace: 'var(--sys-green)', met: 'var(--sys-green)' };
const PERIOD = { day: 'd', week: 'wk', month: 'mo', once: 'once' };

let app;                          // what app.js lends us: call, keep, load, tap, canEdit, openSettings
let unit = 'D', at = null;        // `at` null means the period containing now
let data = null, failed = false, asked = 0;
let breakdown = 'tasks', newestFirst = true, inspected = null, stripFor = null;
const seen = new Map();

const hours = s => { const h = s / 3600; return `${h >= 10 ? h.toFixed(0) : h.toFixed(1)}h`; };
const percent = f => `${Math.round(f * 100)}%`;
/** `BudgetRows.duration`: hours and minutes, never days. */
function hm(seconds) {
  const t = Math.round(seconds);
  if (t <= 0) return '0';
  if (t < 60) return `${t}s`;
  const h = Math.floor(t / 3600), m = Math.floor(t % 3600 / 60);
  return !h ? `${m}m` : h >= 100 || !m ? `${h}h` : `${h}h ${m}m`;
}
const date = s => new Date(s * 1000);
const say = (d, options) => new Intl.DateTimeFormat('en-US', options).format(d);
const midnight = days => { const d = new Date(); d.setHours(0, 0, 0, 0); d.setDate(d.getDate() + days); return d.getTime() / 1000; };
const time = s => { const d = date(s); return `${two(d.getHours())}:${two(d.getMinutes())}`; };

/** `DateRange.label` */
function label(d) {
  const start = date(d.start), last = new Date(d.end * 1000 - 1000);
  const md = { month: 'short', day: 'numeric' }, my = { month: 'short', year: 'numeric' };
  switch (d.unit) {
    case 'D': return d.start === midnight(0) ? 'Today' : d.start === midnight(-1) ? 'Yesterday'
      : `${say(start, { weekday: 'short' })}, ${say(start, md)} ${start.getFullYear()}`;
    case 'W': return `${say(start, md)} – ${say(last, md)}, ${last.getFullYear()}`;
    case 'M': return `${say(start, { month: 'long', year: 'numeric' })}`;
    case '6M': return `${say(start, my)} – ${say(last, my)}`;
    case 'Y': return String(start.getFullYear());
    default: return 'All time';
  }
}
/** `PeriodCardView.caption` */
function caption(start) {
  const d = date(start);
  switch (unit) {
    case 'D': return start === midnight(0) ? 'Today' : start === midnight(-1) ? 'Yest.' : `${d.getDate()} ${say(d, { weekday: 'short' })}`;
    case 'W': return say(d, { month: 'short', day: 'numeric' });
    case 'M': return say(d, { month: 'short' });
    case '6M': return say(d, { month: 'short', year: '2-digit' });
    default: return String(d.getFullYear());
  }
}

// ---- Loading

const key = () => `${unit}:${at ?? 'now'}`;

/** Ask for the period on screen. An answer that arrives after another period was chosen is only remembered. */
export async function metricsPage(lent) {
  app = lent;
  if (seen.has(key())) data = seen.get(key());
  else if (at === null && data?.unit !== unit) data = await app.load(`metrics:${unit}`) ?? null;
  drawMetrics();
  const wanted = key(), ticket = ++asked, zone = Intl.DateTimeFormat().resolvedOptions().timeZone;
  try {
    const answer = await app.call(`metrics?unit=${unit}&tz=${encodeURIComponent(zone)}${at === null ? '' : `&at=${at}`}`);
    seen.set(wanted, answer);
    if (seen.size > 40) seen.delete(seen.keys().next().value);
    // The last copy of each present period is what opens with no connection.
    if (wanted.endsWith('now')) app.keep(`metrics:${answer.unit}`, answer);
    if (ticket !== asked) return;
    data = answer;
    failed = false;
  } catch {
    if (ticket !== asked) return;
    failed = true;
  }
  drawMetrics();
}
/** Something changed, so remembered periods may be wrong. */
export const forgetMetrics = () => seen.clear();

function go(nextUnit, nextAt) {
  unit = nextUnit;
  at = nextAt;
  inspected = null;
  if (!seen.has(key())) { failed = false; if (nextUnit !== data?.unit) data = null; }
  metricsPage(app);
}
function step(delta) {
  const to = delta < 0 ? data?.previous : data?.next;
  if (to != null) go(unit, delta > 0 && data.strip.at(-1)?.start === to ? null : to);
}

/** `DateRange.swipeDelta`: content follows the finger, and a mostly vertical drag is just scrolling. */
function browses(node) {
  let from = null;
  node.addEventListener('touchstart', e => { from = [e.touches[0].clientX, e.touches[0].clientY]; }, { passive: true });
  node.addEventListener('touchend', e => {
    if (!from) return;
    const dx = e.changedTouches[0].clientX - from[0], dy = e.changedTouches[0].clientY - from[1];
    from = null;
    if (Math.hypot(dx, dy) >= 24 && Math.abs(dx) > Math.abs(dy) * 1.5) step(dx < 0 ? 1 : -1);
  });
  return node;
}

// ---- Drawing

const section = (title, sub, accessory, ...content) => el('section', { class: 'block' },
  el('div', { class: 'title' }, el('h2', {}, title), sub ? el('small', {}, sub) : null, el('span', { class: 'gap' }), accessory),
  el('div', { class: 'panel' }, ...content));
const nothing = text => el('p', { class: 'nothing' }, text);
const dot = color => el('i', { class: 'spot', color });

function strip(d) {
  const top = Math.max(...d.strip.map(c => c.total), 1);
  return el('div', { class: 'strip' }, ...d.strip.map(card => {
    const chosen = card.start === d.start, total = card.total > 0 ? compact(card.total) : '–';
    return el('button', { type: 'button', class: chosen ? 'period chosen' : 'period', 'aria-pressed': String(chosen),
      onclick: () => go(unit, card === d.strip.at(-1) ? null : card.start) },
      el('span', {}, caption(card.start)),
      el('span', { class: 'dial' }, rings(46, `${caption(card.start)}, ${total}`,
        ring(46, 5, card.total / top, chosen ? 'var(--sys-blue)' : 'var(--sys-green)')),
        el('b', { class: card.total > 0 ? '' : 'none' }, total)));
  }));
}

function hero(d) {
  const stat = (name, value, tint) => el('div', {}, el('b', { style: `color:var(--sys-${tint})` }, value), el('small', {}, name));
  return el('div', { class: 'panel hero' },
    el('div', { class: 'headline' },
      el('span', { class: 'dial' }, rings(74, `${percent(d.focus)} focus`, ring(74, 8, d.focus, 'var(--sys-purple)')),
        el('span', {}, el('b', {}, percent(d.focus)), el('small', {}, 'focus'))),
      el('div', { class: 'big' }, el('b', {}, hours(d.total)), el('span', { class: 'clip' }, `tracked ${label(d).toLowerCase()}`),
        el('small', {}, `${hours(d.deep)} in blocks of ${d.deepMinutes}m or more`))),
    el('hr'),
    el('div', { class: 'stats' }, ...(d.unit === 'D'
      ? [stat('Switches', String(d.switches), 'orange'), stat('Longest', compact(d.longest), 'teal')]
      : [stat('Avg/day', hours(d.perDay), 'teal'), stat('Best day', hours(d.bestDay), 'blue'), stat('Active', `${d.activeDays}d`, 'orange')])),
    d.capacity?.total > 0 ? capacity(d) : null);
}

function capacity(d) {
  const { total, asked: wants, over } = d.capacity;
  const wanted = Math.max(0, wants - d.total), spent = Math.min(1, d.total / total);
  const share = Math.min(1 - spent, wanted / total);
  const done = d.total > 0 ? `${hm(d.total)} done` : 'nothing tracked yet';
  const text = over ? `${done} · the plan asks for ${hm(wants)} of this day's ${hm(total)} waking hours`
    : wanted > 60 ? `${done} · ${hm(wanted)} still wanted · ${hm(Math.max(0, total - d.total - wanted))} free of ${hm(total)} waking`
    : `${done} · nothing else planned · ${hm(Math.max(0, total - d.total))} free of ${hm(total)} waking`;
  return el('div', { class: 'capacity' },
    el('div', { class: 'bar' }, ...d.tasks.map(t => el('i', { color: t.color, style: `width:${t.seconds / total * 100}%` })),
      share > 0 ? el('i', { class: 'owed', style: `width:${share * 100}%` }) : null),
    el('small', { class: over ? 'over' : '' }, text));
}

function budgets(d) {
  const inner = d.unit === 'D' && d.current ? 'today' : d.unit.toLowerCase();
  const pair = (got, goal, symbol, over, tint, big) => el('span', { class: big ? 'pair main clip' : 'pair clip' },
    el('b', { style: `color:${tint}` }, hm(got)), ` / ${symbol}${hm(goal)} `, el('small', {}, over));
  return el('section', { class: 'block' },
    el('div', { class: 'title' }, el('h2', {}, 'Budgets'), el('small', {}, `outer: period · inner: ${label(d).toLowerCase()}`),
      el('span', { class: 'gap' }), el('button', { type: 'button', class: 'link', onclick: () => app.openSettings() }, 'Edit')),
    ...d.budgets.map(b => {
      const tint = VERDICT[b.verdict], own = /^#[0-9a-f]{6}$/i.test(b.color) ? b.color : '#8E8E93', symbol = b.floor ? '≥' : '≤';
      const standing = b.floor
        ? b.left > 0 ? [`${hm(b.left)} left`, tint, b.perDay != null ? `${hm(b.perDay)}/day` : 'period over'] : ['met', VERDICT.met, `+${hm(b.over)}`]
        : b.over > 0 ? [`${hm(b.over)} over`, VERDICT.over, `limit ${hm(b.goal)}`] : [`${hm(b.left)} left`, tint, 'under limit'];
      return el('div', { class: 'panel budget' },
        el('span', { class: 'dial' }, rings(60, `${percent(b.fraction)} of the period, ${percent(b.rangeFraction)} of ${inner}`,
          ring(60, 6, b.fraction, tint, { pace: b.pace }), ring(60, 4.5, b.rangeFraction, own, { inset: 8.5 })),
          el('b', { style: `color:${tint}` }, percent(b.fraction))),
        el('div', { class: 'what' }, el('span', { class: 'name clip' }, dot(b.color), b.name),
          pair(b.actual, b.goal, symbol, PERIOD[b.period], tint, true),
          pair(b.rangeActual, b.rangeGoal, symbol, inner, own, false)),
        el('div', { class: 'standing' }, el('b', { style: `color:${standing[1]}` }, standing[0]), el('small', {}, standing[2])));
    }));
}

function timeline(d) {
  if (!d.blocks.length) return section('Day timeline', null, null, nothing('Nothing tracked on this day'));
  const lanes = Math.max(...d.blocks.map(b => b.lane)) + 1, height = lanes > 1 ? Math.max(14, 58 / lanes) : 30;
  const place = b => `left:${b.from / 24 * 100}%;width:max(1.5px,${(b.to - b.from) / 24 * 100}%)`;
  const hour = h => `${two(Math.floor(h))}:${two(Math.floor((h - Math.floor(h)) * 60))}`;
  const chosen = d.blocks.find(b => b.from === inspected);
  const several = d.devices.length > 1;
  const names = [...new Map(d.blocks.map(b => [b.name, b.color]))].sort((a, b) => a[0] < b[0] ? -1 : 1);
  return section('Day timeline', lanes > 1 ? 'overlapping blocks' : null, null,
    el('div', { class: 'day', style: `height:${lanes * (height + 2)}px` },
      ...[6, 12, 18].map(h => el('i', { class: 'rule', style: `left:${h / 24 * 100}%` })),
      ...d.blocks.map(b => el('button', { type: 'button', color: b.color, tabindex: -1, 'aria-label': `${b.name}, ${hour(b.from)} to ${hour(b.to)}`,
        style: `${place(b)};top:${b.lane * (height + 2)}px;height:${Math.max(3, height - 2)}px`,
        onclick: () => { inspected = b.from; drawMetrics(); } }))),
    several ? el('div', { class: 'band' }, ...d.blocks.map(b =>
      el('i', { color: DEVICE[b.device % DEVICE.length], style: place(b) }))) : null,
    el('div', { class: 'axis' }, ...['12a', '3a', '6a', '9a', '12p', '3p', '6p', '9p'].map(t => el('span', {}, t))),
    several ? el('div', { class: 'legend' }, ...d.devices.map((x, i) =>
      el('span', {}, el('i', { class: 'flat', color: DEVICE[i % DEVICE.length] }), x.name, ' ', el('code', {}, compact(x.seconds))))) : null,
    el('div', { class: 'legend' }, ...names.map(([name, color]) => el('span', {}, el('i', { color }), name))),
    chosen ? el('div', { class: 'inspector' }, dot(chosen.color), el('span', { class: 'clip' }, chosen.name),
      el('small', { class: 'clip' }, d.devices[chosen.device]?.name), el('span', { class: 'gap' }),
      el('code', {}, `${hour(chosen.from)}–${hour(chosen.to)}`), el('code', { class: 'strong' }, compact((chosen.to - chosen.from) * 3600)))
      : el('small', { class: 'hint' }, 'Tap a block to inspect it.'));
}

/** Bars with the value axis on the right, as Swift Charts draws them. */
function bars(values, names, height, soft) {
  const most = Math.max(...values.map(v => v / 3600));
  const step = [.25, .5, 1, 2, 5, 10, 20, 25, 50, 100, 200, 250, 500, 1000].find(s => most / s <= 4) ?? 2000;
  const top = Math.ceil(most / step) * step, W = 340, H = height, foot = 16, plot = H - foot, wide = W - 30, slot = wide / values.length;
  const bar = Math.max(1.5, Math.min(slot - 2, slot * .8)), y = h => plot - h / top * (plot - 8);
  const lines = Array.from({ length: Math.round(top / step) + 1 }, (_, i) => i * step);
  const every = Math.ceil(values.length / 7);
  return svg('svg', { viewBox: `0 0 ${W} ${H}`, class: 'bars', role: 'img',
    'aria-label': values.map((v, i) => v > 0 ? `${names[i].full ?? names[i].short}: ${hm(v)}` : null).filter(Boolean).join(', ') },
    ...lines.flatMap(h => [svg('line', { x1: 0, x2: wide, y1: y(h), y2: y(h) }), svg('text', { x: wide + 5, y: y(h) + 3 }, String(h))]),
    ...values.map((v, i) => v > 0 ? svg('path', { class: soft ? 'soft' : '',
      d: (() => { const x = i * slot + (slot - bar) / 2, t = y(v / 3600), r = Math.min(2, bar / 2, plot - t);
        return `M${x} ${plot}V${t + r}q0 ${-r} ${r} ${-r}h${bar - 2 * r}q${r} 0 ${r} ${r}V${plot}z`; })() },
      svg('title', {}, `${names[i].full ?? names[i].short}: ${hm(v)}`)) : null),
    ...names.map((n, i) => i % every ? null : svg('text', { x: i * slot + slot / 2, y: H - 3, 'text-anchor': 'middle' }, n.short)));
}

function hoursChart(d) {
  const months = d.unit === 'Y' || d.unit === 'All';
  const names = d.bars.map(b => {
    const day = date(b.start);
    return d.unit === 'W' ? { short: say(day, { weekday: 'short' }), full: say(day, { weekday: 'long' }) }
      : d.unit === 'M' ? { short: String(day.getDate()), full: say(day, { month: 'short', day: 'numeric' }) }
      : months ? { short: say(day, { month: 'short' }), full: say(day, { month: 'long', year: 'numeric' }) }
      : { short: say(day, { month: 'short', day: 'numeric' }) };
  });
  return section(months ? 'Hours per month' : 'Hours per day', null, null, d.bars.some(b => b.seconds > 0)
    ? bars(d.bars.map(b => b.seconds), names, 108) : nothing('Nothing tracked in this range'));
}

function weekdays(d) {
  const names = ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday'].map(n => ({ short: n[0], full: n }));
  return section('Weekday pattern', null, null, d.weekdays.some(s => s > 0) ? bars(d.weekdays, names, 92, true) : nothing('Not enough data yet'));
}

function where(d) {
  const rows = d[breakdown], most = rows[0]?.seconds;
  const links = ['tasks', 'projects', 'tags'].flatMap((name, i) => [i ? ' · ' : null,
    el('button', { type: 'button', class: 'link', 'aria-pressed': String(breakdown === name),
      onclick: () => { breakdown = name; drawMetrics(); } }, name[0].toUpperCase() + name.slice(1))]);
  return section('Where time went', null, el('span', { class: 'links' }, ...links.filter(Boolean)),
    ...(rows.length ? rows.map(r => el('div', { class: 'share' }, dot(r.color), el('span', { class: 'clip' }, r.name),
      el('span', { class: 'bar' }, el('i', { color: r.color, style: `width:max(2px,${r.seconds / most * 100}%)` })), el('code', {}, compact(r.seconds))))
      : [nothing('Nothing tracked in this range')]),
    breakdown === 'tags' && rows.length ? el('small', { class: 'hint' }, "tags overlap, so these don't sum to the total") : null);
}

function sessions(d) {
  const count = d.sessions.length < d.sessionTotal ? `${d.sessions.length} of ${d.sessionTotal} blocks` : `${d.sessionTotal} blocks`;
  const list = newestFirst ? d.sessions : [...d.sessions].reverse();
  const remove = s => {
    // Gone at once, as a deleted row should be. The tap is queued, so this also works offline.
    d.sessions = d.sessions.filter(x => x !== s);
    d.sessionTotal--;
    app.tap('deleteSession', { interval: s.uid, ...(s.clipped ? { from: s.start, to: s.end } : {}) });
    drawMetrics();
  };
  return section('Sessions', app.canEdit() ? `${count} · swipe to delete` : count,
    el('button', { type: 'button', class: 'order', icon: newestFirst ? 'down' : 'up', 'aria-label': newestFirst ? 'Newest first' : 'Oldest first',
      onclick: () => { newestFirst = !newestFirst; drawMetrics(); } }),
    ...(list.length ? list.map(s => {
      const row = el('div', { class: 'session' }, dot(s.color), el('span', { class: 'clip' }, s.name),
        s.clipped ? el('span', { class: 'cut', icon: 'cut', title: 'Continues outside this day' }) : null,
        s.device ? el('small', { class: 'clip' }, s.device) : null, el('span', { class: 'gap' }),
        el('code', {}, `${time(s.start)}–${s.running ? 'now' : time(s.end)}`), el('code', { class: 'strong' }, compact(s.end - s.start)));
      return app.canEdit() && !s.running
        ? swipeable(row, [{ kind: 'delete', icon: 'trash', label: `Delete ${s.name}, ${time(s.start)}`, run: () => remove(s) }], { full: true }) : row;
    }) : [nothing('No sessions on this day')]));
}

export function drawMetrics() {
  const page = document.getElementById('metrics');
  if (page.hidden) return;
  const d = data, before = page.querySelector('.strip')?.scrollLeft;
  const pills = el('div', { class: 'units', role: 'group', 'aria-label': 'Range' }, ...UNITS.map(u =>
    el('button', { type: 'button', 'aria-pressed': String(u === unit), onclick: () => {
      // Keep your place when changing granularity: the week containing the day you were on.
      if (u !== unit) go(u, d && !d.current ? d.start : null);
    } }, u)));
  if (!d) {
    page.replaceChildren(pills, el('p', { class: 'empty' }, failed ? 'Can’t reach Timeslice. Is Tailscale on?' : 'Loading…'));
    return;
  }
  const isDay = d.unit === 'D';
  page.replaceChildren(...[pills,
    failed ? el('p', { class: 'stale' }, `Last updated ${compact(Date.now() / 1000 - d.now)} ago`) : null,
    d.strip.length ? strip(d) : null,
    browses(el('div', { class: 'browse' }, hero(d), d.budgets.length ? budgets(d) : null, isDay ? timeline(d) : hoursChart(d), where(d))),
    isDay ? sessions(d) : browses(el('div', { class: 'browse' }, weekdays(d)))].filter(Boolean));
  // Centre the chosen card, but leave the strip alone when only the figures changed.
  const row = page.querySelector('.strip'), chosen = row?.querySelector('.chosen'), now = `${d.unit}:${d.start}`;
  if (chosen) {
    const centre = chosen.offsetLeft - (row.clientWidth - chosen.offsetWidth) / 2;
    if (stripFor === now) row.scrollLeft = before ?? centre;
    else {
      const glide = stripFor?.startsWith(`${d.unit}:`) && before != null;
      if (glide) row.scrollLeft = before;
      row.scrollTo({ left: centre, behavior: glide ? 'smooth' : 'instant' });
    }
  }
  stripFor = now;
}
