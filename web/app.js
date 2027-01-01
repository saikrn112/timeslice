// The phone side of `iphone-cloud`. It never decides anything about time: every tap is queued with the
// moment it happened, shown at once, and sent. The server applies it by the same rules the Mac app uses,
// and its answer replaces what is on screen. With no connection the queue simply waits.

import { act, ask, compact, el, group, holdable, line, pullable, redrawSheets, sheet, sheetOpen, stopwatch, swipeable, typing } from './ui.js';
import { parse, rank, search } from './search.js';
import { settingsSections, taskSheet } from './sheets.js';
import { drawFeedback, fetchNotes, openChange } from './feedback.js';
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

/** The changes that aren't the timer. True when `tap` was one. */
function edit(s, tap) {
  const task = s.tasks.find(t => t.uid === tap.task), home = s.groups.find(g => g.uid === tap.project), tag = s.tags.find(t => t.uid === tap.tag);
  switch (tap.type) {
    case 'setting': s.settings[tap.key] = Number(tap.value); return true;
    case 'deviceLabel': s.device = tap.name || 'iphone-cloud'; for (const d of s.devices) if (d.id === 'iphone-cloud') d.label = s.device; return true;
    case 'setColor': if (task) { task.own = tap.value; if (!task.projectID) task.color = tap.value; } return true;
    case 'setGroup': if (task) { task.projectID = home?.uid ?? null; task.project = home?.name ?? null; task.color = home?.color ?? task.own; } return true;
    case 'addGroup': if (!home) s.groups.push({ uid: tap.project, name: tap.name, color: s.palette[s.groups.length % s.palette.length], tags: [] }); return true;
    case 'addTag': if (!tag) s.tags.push({ uid: tap.tag, name: tap.name, color: s.palette[s.tags.length % s.palette.length] }); return true;
    case 'renameTag': if (tag) tag.name = tap.name; return true;
    case 'deleteTag': s.tags = s.tags.filter(t => t !== tag); for (const g of s.groups) g.tags = g.tags.filter(t => t !== tap.tag); return true;
    case 'tagProject': if (home) home.tags = [...home.tags.filter(t => t !== tap.tag), ...(tap.on ? [tap.tag] : [])]; return true;
    case 'setTarget': case 'deleteSession': case 'addNote': case 'editNote': case 'tagNote': case 'resolveNote': case 'deleteNote': case 'addShot': case 'deleteShot': return true;
  }
  return false;
}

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
      const { name, token } = parse(tap.name), home = token && s.groups.find(g => g.name.toLowerCase() === token.toLowerCase());
      if (!find(tap.task)) s.tasks.unshift({ uid: tap.task, name, project: home?.name ?? (token || null), projectID: home?.uid ?? null,
        color: home?.color ?? '#8E8E93', own: '#8E8E93', finished: false, archived: false, quiet: false, quietDays: -1, past: false, last: at, today: 0, total: 0, elsewhere: null });
      continue;
    }
    if (edit(s, tap)) continue;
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
    } else if (tap.type === 'delete') {
      if (s.running?.task === tap.task) s.running = null;
      if (s.current === tap.task) s.current = null;
      s.tasks = s.tasks.filter(t => t !== task);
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

const zone = () => Intl.DateTimeFormat().resolvedOptions().timeZone;

class Refused extends Error {}

async function call(path, body, patience = 10000) {
  const abort = new AbortController();
  const timer = setTimeout(() => abort.abort(), patience);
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
      // A picture goes with what came before it and nothing after, so a slow one holds up no more than it must.
      const shot = taps.findIndex(t => t.type === 'addShot');
      const batch = shot < 0 ? [...taps] : taps.slice(0, shot + 1);
      const answer = batch.length
        ? await call('taps', { taps: batch, clientNow: Date.now() / 1000,
                               timeZone: zone() }, shot < 0 ? 10000 : 90000)
        : await call(`state?tz=${encodeURIComponent(zone())}`);
      // Forget the taps only now that the server has them. If the reply had been lost they would be sent
      // again, and the server recognises repeats by id.
      for (const tap of batch) await store('taps', 'readwrite', s => s.delete(tap.seq));
      taps = taps.filter(t => !batch.includes(t));
      await accept(answer);
      online = true;
      problem = null;
    } while (taps.length);
    remeasure();
    if (tab === 'feedback') fetchNotes(lent);
  } catch (error) {
    online = error instanceof Refused;
    problem = online ? error.message : null;
  } finally {
    sending = false;
    settle();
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
  const draw = () => { node.textContent = stopwatch(base + clock() - from); };
  node.classList.add('live');
  draw();
  ticking.push(draw);
  return node;
}

/** Start a task, or pause it when it is the one running. */
const toggle = uid => view()?.running?.task === uid ? tap('pause') : tap('start', { task: uid });
/** The phone's list: nothing archived, and nothing finished before today. */
const listed = s => s.tasks.filter(t => !t.archived && !t.past);

function nowCard(s) {
  const task = s.tasks.find(t => t.uid === s.current), running = s.running;
  const time = el('div', { class: task ? 'clock' : 'clock none' }, task ? compact(task.today) : '—');
  if (running && task) live(time, task.today, running.from);
  const taken = !running && task && s.takenOverBy;
  $('now').replaceChildren(
    el('div', { class: 'what' },
      el('div', { class: 'name' }, el('span', { class: 'dot', color: task?.color }), el('span', { class: 'clip' }, task?.name ?? 'Nothing running')),
      time, el('div', { class: taken ? 'note taken' : 'note' }, taken ? `paused · ${s.takenOverBy} took over`
        : running ? 'tracking · today' : task ? 'paused · today' : 'tap Start')),
    ...(tracking ? [
      task ? el('button', { class: 'round stop', type: 'button', icon: 'stop', 'aria-label': 'Stop tracking', onclick: () => tap('stop') }) : '',
      el('button', { class: running ? 'round pause' : 'round', type: 'button', icon: running ? 'pause' : 'play', 'aria-label': running ? 'Pause timer' : 'Start timer',
        onclick: () => { const uid = s.current ?? listed(s)[0]?.uid; if (uid) toggle(uid); } }),
    ] : []));
}

function row(s, task) {
  const running = s.running?.task === task.uid ? s.running : null;
  const seconds = scope === 'today' ? task.today : task.total;
  const time = el('time', { class: seconds > 0 ? '' : 'zero' }, compact(seconds));
  if (running && scope === 'today') live(time, task.today, running.from);
  const classes = ['row', running && 'running', s.current === task.uid && 'current', task.finished && 'finished', task.quiet && !task.finished && 'quiet'];
  const body = el('div', { class: classes.filter(Boolean).join(' '), color: task.color, 'data-task': task.uid, 'data-project': task.projectID ?? 'inbox' },
    el('button', { class: 'go', type: 'button', disabled: !tracking, 'aria-label': `${running ? 'Pause' : 'Start'} ${task.name}`, onclick: () => toggle(task.uid) },
      el('span', { class: 'dot' }),
      el('span', { class: 'names' }, el('span', { class: 'clip' }, task.name),
        task.elsewhere ? el('small', { class: 'clip elsewhere' }, `running on ${task.elsewhere}`) : task.project ? el('small', { class: 'clip' }, task.project) : null),
      task.quiet && !task.finished ? el('span', { class: 'moon', icon: 'moon', role: 'img', 'aria-label': task.quietDays >= 0 ? `Quiet for ${task.quietDays} days` : 'Never tracked' }) : null,
      el('span', { class: 'gap' }), time),
    task.finished || !tracking ? null : el('button', { class: running ? 'toggle on' : 'toggle', type: 'button', tabindex: -1, 'aria-hidden': true,
      icon: running ? 'toggleOn' : 'toggleOff', onclick: () => toggle(task.uid) }));
  if (!tracking) return el('div', { class: 'swipe' }, body);
  holdable(body, {
    menu: () => [{ label: 'Details', icon: 'info', run: () => taskSheet(lent, task.uid) }],
    ghost: () => el('div', {}, el('span', { class: 'dot', color: task.color }), task.name),
    over: target => { for (const other of $('list').querySelectorAll('[data-project]')) other.classList.toggle('drop', Boolean(target) && other.dataset.project === target.dataset.project); },
    drop: target => { if (target.dataset.task !== task.uid && target.dataset.project !== (task.projectID ?? 'inbox')) tap('setGroup', { task: task.uid, ...(target.dataset.project === 'inbox' ? {} : { project: target.dataset.project }) }); },
  });
  // The first action sits at the outer edge, as in `swipeActions`.
  return swipeable(body, [
    { kind: 'archive', icon: 'archive', label: 'Archive', run: () => tap('archive', { task: task.uid }) },
    { kind: 'done', icon: task.finished ? 'undo' : 'check', label: task.finished ? 'Mark unfinished' : 'Mark finished', run: () => tap(task.finished ? 'unfinish' : 'finish', { task: task.uid }) },
  ]);
}

const clearSearch = () => { $('query').value = ''; $('query').blur(); render(); };
function createFrom(text) {
  if (!parse(text).name) return;
  const task = crypto.randomUUID();
  clearSearch();
  tap('add', { task, name: text }).then(() => tap('start', { task }));
}

// ---- Pages

const PAGES = { tasks: 'Timeslice', metrics: 'Metrics', feedback: 'Feedback', settings: 'Settings' };
let tab = 'tasks';
$('tabs').append(...Object.keys(PAGES).map(name => el('button', { type: 'button', id: `tab-${name}`, onclick: () => show(name) },
  el('span', { icon: name }), name === 'tasks' ? 'Tasks' : PAGES[name], name === 'feedback' ? el('i', { id: 'badge', hidden: true }) : null)));

const lent = { call, keep, load, tap: (type, extra) => tap(type, extra), view, taps: () => taps, tab: () => tab, sheet, canEdit: () => tracking,
  syncSections, nudgeRows,
  openSettings: () => sheet(shut => ({ title: 'Settings', right: el('button', { type: 'button', class: 'nav-button strong', onclick: shut }, 'Done'), body: settingsSections(lent) })) };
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
  if (name === 'feedback') fetchNotes(lent);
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

/** Draw after an answer, unless that would pull a row out from under a finger or close an open swipe. */
let owed = false;
function settle() {
  owed = touching || Boolean(document.querySelector('.swipe.open, .swipe.dragging, .menu-layer, .ghost'));
  if (!owed) render();
}
addEventListener('touchend', () => setTimeout(() => { if (owed) settle(); }, 400), { passive: true });

function render() {
  const s = view();
  ticking = [];
  $('scope-now').value = scope;
  $('scope-name').textContent = scope === 'today' ? 'Today' : 'All Time';
  const text = $('query').value.trim();
  $('clear').hidden = !$('query').value;

  const banner = $('banner');
  const waiting = taps.length ? `${taps.length} change${taps.length > 1 ? 's' : ''} waiting` : null;
  const trouble = s && !s.sync.signedIn ? 'Google Drive is signed out. See Settings.' : null;
  banner.hidden = false;
  if (!tracking) banner.replaceChildren('View only. ', el('button', { type: 'button', onclick: async () => {
    tracking = true; await keep('tracking', true); render();
  } }, 'Track time from here'));
  else if (problem) banner.textContent = [problem, waiting].filter(Boolean).join(' · ');
  else if (!online) banner.textContent = ['Offline', waiting].filter(Boolean).join(' · ');
  // The installed app asks the first time it arms one. A web page may only ask from a tap.
  else if (installed && canPush && Notification.permission === 'default' && s?.running && s.settings.promptsEnabled) {
    banner.replaceChildren('Break and “still paused” nudges need notifications. ', el('button', { type: 'button', onclick: allowPush }, 'Turn on'));
  } else if (trouble) banner.textContent = trouble;
  else banner.hidden = true;
  const notes = Math.max(0, (s?.openNotes ?? 0) + openChange(taps));
  $('badge').textContent = notes;
  $('badge').hidden = !notes;
  redrawSheets();
  if (tab === 'feedback') return drawFeedback(lent);
  if (tab === 'settings') { if (!typing($('settings'))) $('settings').replaceChildren(...settingsSections(lent)); return; }
  if (tab !== 'tasks') return;

  const list = $('list');
  $('now').hidden = !s || Boolean(text) || !s.tasks.length;
  if (!s) return list.replaceChildren(el('p', { class: 'empty' }, online ? 'Loading…' : 'Can’t reach Timeslice. Is Tailscale on?'));
  nowCard(s);
  const mine = listed(s), archived = s.tasks.filter(t => t.archived), typed = parse(text);
  const found = text ? search(text, mine, s.groups) : mine.filter(t => scope === 'all' || !t.quiet);
  const put = text ? rank(typed.name, archived) : archived;
  const fresh = typed.name && !found.some(t => t.name.toLowerCase() === typed.name.toLowerCase());
  list.replaceChildren(...[
    !s.tasks.length ? el('div', { class: 'card none' }, el('b', {}, 'No tasks yet'), el('small', {}, 'Add one below.')) : null,
    text && fresh && tracking ? el('button', { class: 'card create', type: 'button', onclick: () => createFrom(text) }, el('span', { class: 'plus', icon: 'create' }),
      el('span', { class: 'names' }, el('span', { class: 'clip' }, `Create “${typed.name}”`), el('small', {}, typed.token == null ? 'in Inbox' : `in ${typed.token}`))) : null,
    ...found.map(t => row(s, t)),
    put.length ? el('button', { class: 'fold', type: 'button', 'aria-expanded': String(showArchived), onclick: () => { showArchived = !showArchived; render(); } },
      el('span', { icon: showArchived ? 'chevron' : 'right' }), `Archived (${put.length})`) : null,
    put.length && showArchived ? el('div', { class: 'card stored' }, ...put.map(t => el('div', {}, el('span', { class: 'dot', color: t.color }), el('span', { class: 'clip' }, t.name),
      el('span', { class: 'gap' }), el('time', {}, compact(t.total)),
      tracking ? el('button', { type: 'button', icon: 'undo', 'aria-label': `Unarchive ${t.name}`, onclick: () => tap('unarchive', { task: t.uid }) }) : null))) : null,
  ].filter(Boolean));
}

// ---- Nudges. The server holds the clock, since a web page that isn't open can't.

const canPush = 'PushManager' in window && 'Notification' in window;
let pushNote = null;
async function subscribe() {
  const worker = await navigator.serviceWorker.ready, { key } = await call('push');
  const bytes = Uint8Array.from(atob(key.replaceAll('-', '+').replaceAll('_', '/')), c => c.charCodeAt(0));
  let phone = await worker.pushManager.getSubscription();
  // Made for another server key, so useless to this one.
  if (phone && String(new Uint8Array(phone.options.applicationServerKey ?? [])) !== String(bytes)) { await phone.unsubscribe(); phone = null; }
  phone ??= await worker.pushManager.subscribe({ userVisibleOnly: true, applicationServerKey: bytes });
  await call('push', phone.toJSON());
}
/** Must start from a tap: iOS refuses to ask otherwise. */
async function allowPush() {
  pushNote = null;
  if (await Notification.requestPermission() === 'granted') await subscribe().catch(e => { pushNote = e instanceof Refused ? e.message : 'Couldn’t turn notifications on. Try again.'; });
  render();
}
function nudgeRows() {
  if (!canPush) return [line('Notifications', el('small', {}, installed ? 'not supported here' : 'open from the Home Screen'))];
  const state = Notification.permission;
  return [state === 'default' ? act('Turn on notifications', allowPush) : line('Notifications', el('small', {}, state === 'granted' ? 'on' : 'off in iPhone Settings')),
    ...(pushNote ? [el('p', { class: 'line bad' }, pushNote)] : [])];
}
let asked = null;
/** iOS often opens the app without saying a notification was tapped. One that was sent, still applies and is
 *  no longer in Notification Centre was tapped, so it is asked then too. Once each. */
async function checkNudge(tapped = false) {
  if (!canPush || Notification.permission !== 'granted') return;
  const { last } = await call('push').catch(() => ({}));
  if (!last) return;
  const waiting = tapped ? [] : await (await navigator.serviceWorker.ready).getNotifications({ tag: last.kind });
  asked ??= await load('asked') ?? 0;
  if (waiting.length || last.due <= asked) return;
  asked = last.due;
  keep('asked', asked);
  answer(last.kind);
}
/** The notification's own buttons, asked in the app instead. */
function answer(kind) {
  const s = view();
  if (!s || !tracking) return;
  const task = s.tasks.find(t => t.uid === s.current);
  if (kind === 'break' && s.running) ask({ title: `${s.settings.breakEveryMinutes}m without a break`, message: `Pause for ${s.settings.breakRestMinutes}m, or keep going?`,
    cancel: 'Keep going', action: 'Take a break', run: () => tap('pause') });
  if (kind === 'paused' && task && !s.running) ask({ title: `${task.name} is still paused`, message: 'Resume it if you’re working — time isn’t being recorded.',
    cancel: 'Still on it', action: 'Resume', run: () => tap('start', { task: task.uid }) });
}

// ---- Settings that only make sense here: the server signs in to Google, not the phone

let signIn = null;      // what the sign-in steps have to say, kept across redraws
function syncSections(s) {
  const sync = s.sync, rows = [];
  const attempt = async run => { try { await run(); signIn = { ...signIn, error: null }; } catch (e) { signIn = { ...signIn, error: e instanceof Refused ? e.message : 'Can’t reach the server' }; } render(); };
  if (sync.signedIn) rows.push(
    line('Google', el('span', { class: 'signed' }, el('span', { class: 'glyph', icon: 'done' }), 'Signed in')),
    act('Sync now', syncNow, { icon: 'sync' }),
    act('Sign out', () => ask({ title: 'Sign out of Google?', message: 'Signing in again needs a Mac or PC browser.', action: 'Sign out', danger: true,
      run: () => attempt(async () => accept(await call('google/signout', {}))) }), { danger: true }));
  else {
    const address = el('input', { placeholder: 'http://127.0.0.1:53682/?…', 'aria-label': 'Address Google sent you to', autocapitalize: 'none', autocorrect: 'off' });
    rows.push(signIn?.url ? el('a', { class: 'line act', href: signIn.url, target: '_blank', rel: 'noopener' }, 'Open Google sign-in')
      : act('Sign in with Google', () => attempt(async () => { signIn = { url: (await call('google/begin', {})).url }; })));
    if (signIn?.url) rows.push(el('div', { class: 'line' }, address), act('Finish', () => attempt(async () => { await accept(await call('google/finish', { address: address.value })); signIn = null; })));
  }
  const error = signIn?.error ?? sync.error;
  if (error) rows.push(el('p', { class: 'line bad' }, error));
  const parts = [group('Sync', ['Sync is off until you sign in. Data goes to your own Google Drive (appDataFolder scope), so Timeslice only ever sees files it created.',
    sync.signedIn ? null : 'Easiest on a Mac or PC: open the link and allow access. The last page won’t load. Copy its address and paste it here.',
    `Version ${VERSION.slice(0, 7)}`], ...rows)];
  if (!installed) parts.push(group('This browser', 'On your iPhone: in Safari, tap Share, then Add to Home Screen, and open Timeslice from that icon.',
    tracking ? act('Make this browser view only', async () => { tracking = false; await keep('tracking', false); render(); }) : line('View only')));
  return parts;
}
async function syncNow() {
  await call('sync', {}).catch(() => {});
  await new Promise(done => setTimeout(done, 2500));
  await refresh();
}

// ---- Wiring

$('scope-now').onchange = e => { scope = e.target.value; e.target.blur(); render(); };
$('query').oninput = render;
$('clear').onclick = clearSearch;
$('search').onsubmit = e => {
  e.preventDefault();
  const text = $('query').value.trim(), s = view();
  if (!text || !s || !tracking) return;
  const first = search(text, listed(s), s.groups)[0];
  if (!first) return createFrom(text);
  clearSearch();
  toggle(first.uid);
};
pullable(syncNow);

// 30 a second, as the installed app's clock, and only while there is one to see.
let drawn = 0;
(function tick(at = 0) {
  if (ticking.length && tab === 'tasks' && at - drawn > 30) { drawn = at; for (const draw of ticking) draw(); }
  requestAnimationFrame(tick);
})();
setInterval(() => { if (!document.hidden) refresh(); }, 10000);
document.addEventListener('visibilitychange', () => { if (!document.hidden) { render(); refresh().then(() => checkNudge()); registration?.update().catch(() => {}); } });
addEventListener('online', refresh);

let registration = null;
if ('serviceWorker' in navigator) {
  const controlled = Boolean(navigator.serviceWorker.controller);
  navigator.serviceWorker.addEventListener('controllerchange', () => {
    // A new build has taken over. Taps are already saved, so reloading loses nothing but half-typed text.
    if (controlled && !$('query').value && !sheetOpen() && !typing(document.body)) location.reload();
  });
  navigator.serviceWorker.register('sw.js', { updateViaCache: 'none' }).then(r => { registration = r; r.update().catch(() => {}); }).catch(() => {});
}
navigator.storage?.persist?.();
show('tasks');
const tapped = new URLSearchParams(location.search).has('nudge');
if (tapped) history.replaceState(null, '', './');
refresh().then(() => checkNudge(tapped));
navigator.serviceWorker?.addEventListener('message', e => { if (e.data?.nudge) refresh().then(() => checkNudge(true)); });
// A subscription can be replaced or lost without notice, so each launch says where this phone is now.
if (canPush && Notification.permission === 'granted') subscribe().catch(() => {});
