// The phone side of `iphone-cloud`. It never decides anything about time: every tap is queued with the
// moment it happened, shown at once, and sent. The server applies it by the same rules the Mac app uses,
// and its answer replaces what is on screen. With no connection the queue simply waits.

import { compact, duration, el } from './ui.js';
import { drawMetrics, forgetMetrics, metricsPage } from './metrics.js';

const VERSION = '__VERSION__';
const $ = id => document.getElementById(id);

// ---- Storage. IndexedDB under our own name: every app on this address shares one origin.

const db = await new Promise((resolve, reject) => {
  const open = indexedDB.open('timeslice', 1);
  open.onupgradeneeded = () => {
    open.result.createObjectStore('taps', { keyPath: 'seq', autoIncrement: true });
    open.result.createObjectStore('kv');
  };
  open.onsuccess = () => resolve(open.result);
  open.onerror = () => reject(open.error);
});
const store = (name, mode, run) => new Promise((resolve, reject) => {
  const tx = db.transaction(name, mode);
  const request = run(tx.objectStore(name));
  tx.oncomplete = () => resolve(request?.result);
  tx.onerror = tx.onabort = () => reject(tx.error);
});
const load = key => store('kv', 'readonly', s => s.get(key));
const keep = (key, value) => store('kv', 'readwrite', s => s.put(value, key));

// ---- State

let server = await load('state') ?? null;      // the last answer
let skew = await load('skew') ?? 0;            // server clock minus this one, in seconds
let taps = await store('taps', 'readonly', s => s.getAll());
let online = true, problem = null, sending = false;
let scope = 'today', showArchived = false;
const installed = matchMedia('(display-mode: standalone)').matches || navigator.standalone === true;
// A stray browser tab must not take over the timer. The Home Screen app tracks; anything else asks first.
let tracking = await load('tracking') ?? installed;

const clock = () => Date.now() / 1000 + skew;

/** What the screen shows: the last answer with the waiting taps played on top. */
function view() {
  if (!server) return null;
  const s = structuredClone(server);
  const find = uid => s.tasks.find(t => t.uid === uid);
  const settle = at => {
    if (!s.running) return;
    const task = find(s.running.task);
    const seconds = Math.max(0, at - s.running.from);
    if (task) { task.today += seconds; task.total += seconds; }
    s.running = null;
    s.pausedSince = at;
  };
  // Past midnight on a cached answer, yesterday's totals are not today's.
  const midnight = new Date((clock() - skew) * 1000).setHours(0, 0, 0, 0) / 1000 + skew;
  if (midnight > s.dayStart + 1) {
    for (const t of s.tasks) t.today = 0;
    if (s.running) s.running.from = Math.max(s.running.from, midnight);
    s.dayStart = midnight;
  }
  for (const tap of taps) {
    const at = tap.at + skew;
    if (tap.type === 'add') {
      const [name, project] = tap.name.split(/(?:^|\s)\/(?=\S)/);
      if (!find(tap.task)) s.tasks.unshift({ uid: tap.task, name: name.trim(), project: project?.trim() ?? null,
        color: '#8E8E93', finished: false, archived: false, quiet: false, today: 0, total: 0, elsewhere: null });
      continue;
    }
    if (tap.type === 'pause' || tap.type === 'stop') {
      settle(at);
      if (tap.type === 'stop') { s.current = null; s.pausedSince = null; }
      s.takenOverBy = null;
      continue;
    }
    const task = find(tap.task);
    if (!task) continue;
    if (tap.type === 'start') {
      if (s.running?.task === tap.task) continue;
      settle(at);
      s.running = { task: tap.task, from: Math.max(at, s.dayStart), since: at };
      s.current = tap.task;
      s.pausedSince = s.takenOverBy = null;
      task.quiet = false;
      s.tasks = [task, ...s.tasks.filter(t => t !== task)];
    } else if (tap.type === 'finish' || tap.type === 'archive') {
      if (s.running?.task === tap.task) settle(at);
      if (s.current === tap.task) s.current = null;
      task[tap.type === 'finish' ? 'finished' : 'archived'] = true;
    } else if (tap.type === 'unfinish') task.finished = false;
    else if (tap.type === 'unarchive') task.archived = false;
    else if (tap.type === 'rename') task.name = tap.name;
  }
  return s;
}

// ---- Talking to the server

class Refused extends Error {}

async function call(path, body) {
  const abort = new AbortController();
  const timer = setTimeout(() => abort.abort(), 10000);
  try {
    const response = await fetch(`api/${path}`, {
      method: body ? 'POST' : 'GET', signal: abort.signal, cache: 'no-store',
      headers: body ? { 'Content-Type': 'application/json' } : {},
      body: body && JSON.stringify(body),
    });
    // A Wi-Fi login page answers with HTML. Not ours, so it counts as offline.
    const answer = await response.json();
    if (!response.ok) throw new Refused(answer.error ?? `error ${response.status}`);
    return answer;
  } finally { clearTimeout(timer); }
}

async function accept(answer) {
  server = answer;
  skew = answer.now - Date.now() / 1000;
  // Under two seconds is network delay, not a wrong clock.
  if (Math.abs(skew) < 2) skew = 0;
  await keep('state', server);
  await keep('skew', skew);
  if (answer.version !== VERSION) registration?.update().catch(() => {});
}

/** Send what is waiting, or just ask for the latest. One at a time, so answers can't arrive out of order. */
async function refresh() {
  if (sending) return;
  sending = true;
  try {
    do {
      const batch = [...taps];
      const answer = batch.length
        ? await call('taps', { taps: batch, clientNow: Date.now() / 1000,
                               timeZone: Intl.DateTimeFormat().resolvedOptions().timeZone })
        : await call('state');
      // Forget the taps only now that the server has them. If the reply had been lost they would be sent
      // again, and the server recognises repeats by id.
      for (const tap of batch) await store('taps', 'readwrite', s => s.delete(tap.seq));
      taps = taps.filter(t => !batch.includes(t));
      await accept(answer);
      online = true;
      problem = null;
    } while (taps.length);
    remeasure();
  } catch (error) {
    online = error instanceof Refused;
    problem = online ? error.message : null;
  } finally {
    sending = false;
    render();
  }
}

async function tap(type, extra = {}) {
  if (!tracking) return;
  const entry = { id: crypto.randomUUID(), type, at: Date.now() / 1000, ...extra };
  // Saved before it is shown, so what is on screen is never something a reload could lose.
  entry.seq = await store('taps', 'readwrite', s => s.add(entry));
  taps.push(entry);
  render();
  refresh();
}

// ---- Drawing

let ticking = [];
function live(node, base, from) {
  const draw = () => { node.textContent = duration(base + clock() - from); };
  node.classList.add('live');
  draw();
  ticking.push(draw);
  return node;
}

function nowCard(s) {
  const task = s?.tasks.find(t => t.uid === s.current);
  const running = s?.running && s.running.task === task?.uid ? s.running : null;
  const time = el('div', { class: 'clock' }, task ? compact(task.today) : '0m');
  if (running) live(time, task.today, running.from);
  const taken = !running && task && s.takenOverBy;
  const note = running ? 'tracking · today' : !task ? 'tap a task to start'
    : taken ? `paused · ${s.takenOverBy} took over` : 'paused · today';
  $('now').replaceChildren(
    el('div', { class: 'what' },
      el('div', { class: 'name' }, el('span', { class: 'dot', color: task?.color }),
        el('span', { class: 'clip' }, task?.name ?? 'Nothing running')),
      time, el('div', { class: taken ? 'note taken' : 'note' }, note)),
    ...(task && tracking ? [
      el('button', { class: 'round stop', type: 'button', icon: 'stop', 'aria-label': 'Stop tracking', onclick: () => tap('stop') }),
      running
        ? el('button', { class: 'round pause', type: 'button', icon: 'pause', 'aria-label': `Pause ${task.name}`, onclick: () => tap('pause') })
        : el('button', { class: 'round', type: 'button', icon: 'play', 'aria-label': `Resume ${task.name}`, onclick: () => tap('start', { task: task.uid }) }),
    ] : []));
}

function row(s, task) {
  const running = s.running?.task === task.uid ? s.running : null;
  const seconds = scope === 'today' ? task.today : task.total;
  const time = el('time', { class: seconds ? '' : 'zero' }, compact(seconds));
  if (running && scope === 'today') live(time, task.today, running.from);
  const under = task.elsewhere ? el('small', { class: 'clip elsewhere' }, `running on ${task.elsewhere}`)
    : task.project ? el('small', { class: 'clip' }, task.project) : null;
  const classes = ['row', running && 'running', s.current === task.uid && 'current',
                   task.finished && 'finished', task.archived && 'archived'].filter(Boolean).join(' ');
  return el('div', { class: classes, color: task.color },
    el('button', { class: 'go', type: 'button', disabled: !tracking || task.archived,
      'aria-label': `${running ? 'Pause' : 'Start'} ${task.name}`,
      onclick: () => {
        $('query').value = '';
        if (running) return tap('pause');
        if (task.finished) return sheet(() => taskSheet(task.uid));   // resuming a done task is deliberate
        tap('start', { task: task.uid });
      } },
      el('span', { class: 'dot' }),
      el('span', { class: 'names' }, el('span', { class: 'clip', style: 'display:block' }, task.name), under),
      time),
    tracking ? el('button', { class: 'icon', type: 'button', icon: 'more', 'aria-label': `Options for ${task.name}`,
      onclick: () => sheet(() => taskSheet(task.uid)) }) : null);
}

const card = rows => rows.length ? el('div', { class: 'card' }, ...rows) : null;

function createFrom(text) {
  const task = crypto.randomUUID();
  $('query').value = '';
  $('query').blur();
  tap('add', { task, name: text }).then(() => tap('start', { task }));
}

function matches(s, text) {
  const [name, project] = text.toLowerCase().split(/(?:^|\s)\/(?=\S)/).map(x => x.trim());
  return s.tasks.filter(t => (t.name.toLowerCase().includes(name) || (!project && t.project?.toLowerCase().includes(name)))
    && (!project || t.project?.toLowerCase().includes(project)));
}

// ---- Pages

const PAGES = { tasks: 'Timeslice', metrics: 'Metrics', settings: 'Settings' };
let tab = 'tasks';
$('tabs').append(...Object.keys(PAGES).map(name => el('button', { type: 'button', id: `tab-${name}`, onclick: () => show(name) },
  el('span', { icon: name }), name === 'tasks' ? 'Tasks' : PAGES[name], name === 'settings' ? el('i', { id: 'badge', hidden: true }) : null)));

const lent = { call, keep, load, tap: (type, extra) => tap(type, extra), canEdit: () => tracking, openSettings: () => show('settings') };
function show(name) {
  const again = tab === name;
  tab = document.body.dataset.tab = name;
  for (const page of Object.keys(PAGES)) {
    $(page).hidden = page !== name;
    if (page === name) $(`tab-${page}`).setAttribute('aria-current', 'page'); else $(`tab-${page}`).removeAttribute('aria-current');
  }
  $('heading').textContent = PAGES[name];
  $('scope').hidden = $('search').hidden = name !== 'tasks';
  if (!again) scrollTo(0, 0);
  if (name === 'metrics') metricsPage(lent);
  if (name === 'settings') $('settings').replaceChildren(...settingsPage());
  render();
}

/** What a period's figures depend on. The running block's own seconds aren't here: they always change. */
const basis = () => JSON.stringify([server?.running, server?.tasks]);
let measured = null, measuredAt = 0, touching = false;
addEventListener('touchstart', () => { touching = true; }, { passive: true });
for (const over of ['touchend', 'touchcancel']) addEventListener(over, e => { touching = e.touches.length > 0; }, { passive: true });
function remeasure() {
  const now = basis(), changed = now !== measured;
  if (changed) forgetMetrics();
  // Redrawing under a finger would drop its swipe. The next answer is seconds away.
  if (tab !== 'metrics' || document.hidden || touching || (!changed && Date.now() - measuredAt < 60000)) { if (changed) measuredAt = 0; return; }
  measured = now;
  measuredAt = Date.now();
  metricsPage(lent);
}

function render() {
  const s = view();
  ticking = [];
  $('scope-today').setAttribute('aria-pressed', scope === 'today');
  $('scope-all').setAttribute('aria-pressed', scope === 'all');
  const text = $('query').value.trim();
  $('clear').hidden = !text;
  $('now').hidden = Boolean(text);

  const banner = $('banner');
  const waiting = taps.length ? `${taps.length} change${taps.length > 1 ? 's' : ''} waiting` : null;
  banner.hidden = false;
  if (!tracking) banner.replaceChildren('View only. ', el('button', { type: 'button', onclick: async () => {
    tracking = true; await keep('tracking', true); render();
  } }, 'Track time from here'));
  else if (problem) banner.textContent = [problem, waiting].filter(Boolean).join(' · ');
  else if (!online) banner.textContent = ['Offline', waiting].filter(Boolean).join(' · ');
  else banner.hidden = true;
  $('badge').hidden = !s || (s.sync.signedIn && !s.sync.error);
  if (tab !== 'tasks') return;

  nowCard(s);
  const list = $('list');
  if (!s) {
    list.replaceChildren(el('p', { class: 'empty' }, online ? 'Loading…' : 'Can’t reach Timeslice. Is Tailscale on?'));
  } else if (text) {
    const found = matches(s, text);
    const exact = found.some(t => t.name.toLowerCase() === text.toLowerCase());
    list.replaceChildren(...[
      !exact && tracking ? card([el('button', { class: 'create clip', type: 'button', onclick: () => createFrom(text) }, `Add “${text}”`)]) : null,
      card(found.map(t => row(s, t)))].filter(Boolean));
  } else {
    const active = s.tasks.filter(t => !t.archived && (scope === 'all' || !t.quiet || t.uid === s.current));
    const archived = s.tasks.filter(t => t.archived);
    list.replaceChildren(...[
      card(active.map(t => row(s, t))) ?? el('p', { class: 'empty' }, 'No tasks yet. Add one below.'),
      scope === 'all' && archived.length ? el('button', { class: 'fold', type: 'button', 'aria-expanded': String(showArchived),
        onclick: () => { showArchived = !showArchived; render(); } }, `${showArchived ? '▾' : '▸'} Archived (${archived.length})`) : null,
      scope === 'all' && showArchived ? card(archived.map(t => row(s, t))) : null].filter(Boolean));
  }
}

// ---- Sheets

let sheetContent = null;
function sheet(content) {
  sheetContent = content;
  $('sheet').replaceChildren(...content());
  if (!$('sheet').open) $('sheet').showModal();
}
const shut = () => $('sheet').close();
$('sheet').addEventListener('click', e => { if (e.target === $('sheet')) shut(); });

function taskSheet(uid) {
  const s = view(), task = s?.tasks.find(t => t.uid === uid);
  if (!task) return [el('p', {}, 'This task is gone.')];
  const act = (label, run) => el('button', { class: 'act', type: 'button', onclick: () => { shut(); run(); } }, label);
  const name = el('input', { value: task.name, 'aria-label': 'Name', maxlength: 200 });
  return [
    el('h2', { tabindex: -1, autofocus: true }, task.name),   // or the rename field takes focus and the keyboard covers the sheet
    el('dl', {}, el('dt', {}, 'Project'), el('dd', {}, task.project ?? 'Inbox'),
      el('dt', {}, 'Today'), el('dd', {}, compact(task.today)),
      el('dt', {}, 'All time'), el('dd', {}, compact(task.total))),
    el('form', { onsubmit: e => {
      e.preventDefault();
      const next = name.value.trim();
      shut();
      if (next && next !== task.name) tap('rename', { task: uid, name: next });
    } }, name),
    el('div', { class: 'card' },
      ...(task.archived ? [act('Unarchive', () => tap('unarchive', { task: uid }))] : [
        task.finished ? act('Reopen', () => tap('unfinish', { task: uid })) : act('Mark finished', () => tap('finish', { task: uid })),
        act('Archive', () => tap('archive', { task: uid }))]),
      act('Close', () => {})),
  ];
}

function settingsPage() {
  const sync = server?.sync;
  const status = !sync ? 'not connected yet' : !sync.signedIn ? 'signed out' : sync.error
    ?? (sync.last ? `synced ${compact(clock() - sync.last)} ago` : 'starting');
  const parts = [
    el('dl', {}, el('dt', {}, 'This device'), el('dd', {}, server?.device ?? 'iphone-cloud'),
      el('dt', {}, 'Google Drive'), el('dd', { class: sync?.error || (sync && !sync.signedIn) ? 'bad' : '' }, status),
      el('dt', {}, 'Waiting to send'), el('dd', {}, String(taps.length)),
      el('dt', {}, 'Version'), el('dd', {}, VERSION.slice(0, 12))),
  ];
  if (sync && !sync.signedIn) {
    const note = el('p', { role: 'status' });
    const address = el('input', { placeholder: 'http://127.0.0.1:53682/?…', 'aria-label': 'Address Google sent you to', autocapitalize: 'none', autocorrect: 'off' });
    const attempt = async run => { try { await run(); } catch (e) { note.className = 'bad'; note.textContent = e instanceof Refused ? e.message : 'Can’t reach the server'; } };
    const link = el('p');
    parts.push(el('h3', {}, 'Connect Google Drive (easiest on a Mac)'),
      el('p', {}, '1. Get the link, open it and allow access. The last page won’t load. That is expected.'),
      el('div', { class: 'card' }, el('button', { class: 'act', type: 'button', onclick: () => attempt(async () => {
        const { url } = await call('google/begin', {});
        link.replaceChildren(el('a', { href: url, target: '_blank', rel: 'noopener' }, 'Open Google sign-in'));
      }) }, 'Get sign-in link')), link,
      el('p', {}, '2. Copy that page’s address and paste it here.'), address,
      el('div', { class: 'card' }, el('button', { class: 'act', type: 'button', onclick: () => attempt(async () => {
        await accept(await call('google/finish', { address: address.value }));
        show('settings');
      }) }, 'Finish')), note);
  }
  if (!installed) parts.push(el('h3', {}, 'On your iPhone'),
    el('p', {}, 'In Safari, tap Share, then Add to Home Screen. Open it from that icon to track time.'));
  const actions = [];
  if (sync?.signedIn) actions.push(el('button', { class: 'act', type: 'button', onclick: async () => {
    await call('sync', {}).catch(() => {});
    setTimeout(async () => { await refresh(); if (tab === 'settings') show('settings'); }, 3000);
  } }, 'Sync now'));
  if (tracking && !installed) actions.push(el('button', { class: 'act', type: 'button', onclick: async () => {
    tracking = false; await keep('tracking', false); show('settings');
  } }, 'Make this browser view only'));
  if (actions.length) parts.push(el('h3', {}), el('div', { class: 'card' }, ...actions));
  return parts;
}

// ---- Wiring

$('scope-today').onclick = () => { scope = 'today'; render(); };
$('scope-all').onclick = () => { scope = 'all'; render(); };
$('query').oninput = render;
$('clear').onclick = () => { $('query').value = ''; render(); };
$('search').onsubmit = e => {
  e.preventDefault();
  const text = $('query').value.trim(), s = view();
  if (!text || !s || !tracking) return;
  const first = matches(s, text).find(t => !t.archived && !t.finished);
  if (!first) return createFrom(text);
  $('query').value = '';
  $('query').blur();
  if (s.running?.task === first.uid) render(); else tap('start', { task: first.uid });
};

setInterval(() => { if (!document.hidden) for (const draw of ticking) draw(); }, 250);
setInterval(() => { if (!document.hidden) refresh(); }, 10000);
document.addEventListener('visibilitychange', () => { if (!document.hidden) { render(); refresh(); registration?.update().catch(() => {}); } });
addEventListener('online', refresh);

let registration = null;
if ('serviceWorker' in navigator) {
  const controlled = Boolean(navigator.serviceWorker.controller);
  navigator.serviceWorker.addEventListener('controllerchange', () => {
    // A new build has taken over. Taps are already saved, so reloading loses nothing but half-typed text.
    if (controlled && !$('query').value && !$('sheet').open) location.reload();
  });
  navigator.serviceWorker.register('sw.js', { updateViaCache: 'none' }).then(r => { registration = r; r.update().catch(() => {}); }).catch(() => {});
}
navigator.storage?.persist?.();
show('tasks');
refresh();
