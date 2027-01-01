// The Feedback tab: `FeedbackScreen`. Notes come from their own request, since they change far less often than the timer.

import { el, segments, swipeable, typing } from './ui.js';

const PLATFORMS = [['macos', 'macOS', 'mac'], ['ios', 'iOS', 'phone'], ['both', 'Both', 'both']];
let app, notes = [], loaded = false;
let platform = 'ios', filter = 'open', about = null, resolved = null, editing = null, pending = [];

const page = document.getElementById('feedback');
const list = el('div', { class: 'notes' }), composer = el('section', { class: 'composer' });
const draft = el('textarea', { rows: 1, placeholder: 'What\'s wrong?', 'aria-label': 'New note', oninput: () => { grow(draft); send.disabled = !draft.value.trim(); } });
const send = el('button', { type: 'button', class: 'send', icon: 'send', 'aria-label': 'Add note', disabled: true, onclick: add });
const tools = el('div', { class: 'tools' }), waiting = el('div', { class: 'shots' });
const picker = el('input', { type: 'file', accept: 'image/*', multiple: true, hidden: true, onchange: async () => {
  const files = [...picker.files].slice(0, 4), note = picker.dataset.note;
  picker.value = '';
  for (const file of files) { const png = await shrink(file).catch(() => null); if (png) attach(png, note); }
} });
composer.append(el('div', { class: 'draft' }, draft, send), tools, waiting, picker);

const grow = box => { box.style.height = 'auto'; box.style.height = `${Math.min(box.scrollHeight, 130)}px`; };
const pick = note => { if (note) picker.dataset.note = note; else delete picker.dataset.note; picker.click(); };
const attach = (png, note) => { if (note) app.tap('addShot', { note, value: png }); else { pending.push(png); drawComposer(); } };

/** PNG, at most 1600 on the long side, as `ImageBytes` stores them. */
async function shrink(file) {
  const image = await createImageBitmap(file), scale = Math.min(1, 1600 / Math.max(image.width, image.height));
  const canvas = el('canvas', { width: Math.max(1, Math.round(image.width * scale)), height: Math.max(1, Math.round(image.height * scale)) });
  canvas.getContext('2d').drawImage(image, 0, 0, canvas.width, canvas.height);
  return canvas.toDataURL('image/png').split(',')[1];
}
async function paste() {
  for (const item of await navigator.clipboard.read().catch(() => [])) {
    const type = item.types.find(t => t.startsWith('image/'));
    if (type) attach(await shrink(await item.getType(type)));
  }
}

/** The list with the waiting taps on top. */
function current() {
  const all = structuredClone(notes);
  for (const tap of app.taps()) {
    if (tap.type === 'addNote' && !all.some(n => n.uid === tap.note)) {
      all.unshift({ uid: tap.note, number: Math.max(0, ...all.map(n => n.number)) + 1, text: tap.name, at: tap.at, open: true, platform: tap.value ?? null, device: null, shots: [] });
    }
    const note = all.find(n => n.uid === tap.note);
    if (tap.type === 'deleteNote') all.splice(all.indexOf(note), note ? 1 : 0);
    else if (tap.type === 'deleteShot') for (const n of all) n.shots = n.shots.filter(x => x.uid !== tap.value);
    else if (!note) continue;
    else if (tap.type === 'editNote') note.text = tap.name.trim() || note.text;
    else if (tap.type === 'tagNote') note.platform = tap.value ?? null;
    else if (tap.type === 'resolveNote') note.open = !tap.on;
    else if (tap.type === 'addShot') note.shots.push({ uid: null, data: tap.value });
  }
  return all;
}
export const openChange = taps => taps.reduce((n, t) => n + (t.type === 'addNote' ? 1 : t.type === 'resolveNote' ? (t.on ? -1 : 1) : 0), 0);

const pill = (title, icon, on, run, trailing) => el('button', { type: 'button', class: 'pill', 'aria-pressed': String(on), onclick: run },
  el('span', { class: 'glyph', icon }), title, trailing != null ? el('code', {}, trailing) : null);

function thumb(src, { remove, open } = {}) {
  return el('span', { class: 'thumb' }, src ? el('img', { src, alt: 'Screenshot', onclick: open }) : el('span', { class: 'glyph', icon: 'photo' }),
    remove ? el('button', { type: 'button', icon: 'clear', 'aria-label': 'Remove picture', onclick: remove }) : null);
}
const look = src => app.sheet(shut => ({ title: '', right: el('button', { type: 'button', class: 'nav-button strong', onclick: shut }, 'Done'), body: [el('div', { class: 'full' }, el('img', { src, alt: 'Screenshot' }))] }));

function add() {
  const note = crypto.randomUUID(), text = draft.value.trim();
  if (!text) return;
  // Each awaited, so a picture never reaches the server ahead of its note.
  const shots = pending;
  app.tap('addNote', { note, name: text, value: platform ?? undefined }).then(async () => { for (const value of shots) await app.tap('addShot', { note, value }); });
  draft.value = '';
  pending = [];
  resolved = null;
  send.disabled = true;
  grow(draft);
  draft.blur();
  drawComposer();
}

function drawComposer() {
  composer.hidden = !app.canEdit();
  tools.replaceChildren(...PLATFORMS.map(([id, label, icon]) => pill(label, icon, platform === id, () => { platform = platform === id ? null : id; drawComposer(); })),
    el('span', { class: 'gap' }), el('button', { type: 'button', class: 'tool', icon: 'photo', 'aria-label': 'Add picture', onclick: () => pick() }),
    ...(navigator.clipboard?.read ? [el('button', { type: 'button', class: 'tool', icon: 'paste', 'aria-label': 'Paste picture', onclick: paste })] : []));
  waiting.replaceChildren(...pending.map((png, i) => thumb(`data:image/png;base64,${png}`, { remove: () => { pending.splice(i, 1); drawComposer(); } })),
    ...(pending.length ? [el('small', {}, 'sent with the note')] : []));
}

const when = at => new Intl.DateTimeFormat(undefined, { month: 'short', day: 'numeric', hour: 'numeric', minute: '2-digit' }).format(at * 1000);

function row(note) {
  const busy = editing?.uid === note.uid, can = app.canEdit();
  const resolve = on => app.tap('resolveNote', { note: note.uid, on });
  const save = () => { const text = editing.box.value.trim(); editing = null; if (text && text !== note.text) app.tap('editNote', { note: note.uid, name: text }); else drawFeedback(app); };
  const src = shot => shot.data ? `data:image/png;base64,${shot.data}` : shot.ready ? `api/shot?uid=${shot.uid}` : null;
  const meta = el('div', { class: 'meta' }, el('span', { class: 'number' }, `#${note.number}`),
    note.platform && !busy ? el('span', { class: 'chip' }, el('span', { class: 'glyph', icon: PLATFORMS.find(p => p[0] === note.platform)?.[2] }), PLATFORMS.find(p => p[0] === note.platform)?.[1]) : null,
    when(note.at), note.device ? ` · ${note.device}` : null);
  const body = el('div', { class: note.open ? 'note-row' : 'note-row closed' },
    el('button', { type: 'button', class: 'tick', icon: note.open ? 'circle' : 'done', disabled: !can, 'aria-label': note.open ? 'Mark done' : 'Reopen',
      onclick: () => { resolved = note.open ? note.uid : null; resolve(note.open); } }),
    el('div', { class: 'words' },
      busy ? editing.box : el('p', {}, note.text),
      busy ? el('div', { class: 'pills' }, ...PLATFORMS.map(([id, label, icon]) => pill(label, icon, note.platform === id,
        () => app.tap('tagNote', { note: note.uid, value: note.platform === id ? undefined : id })))) : null,
      meta,
      note.shots.length || busy ? el('div', { class: 'shots' }, ...note.shots.map(shot => thumb(src(shot), {
        remove: busy && shot.uid ? () => app.tap('deleteShot', { value: shot.uid }) : null, open: () => look(src(shot)) })),
        busy ? el('button', { type: 'button', class: 'tool', icon: 'photo', 'aria-label': 'Add picture', onclick: () => pick(note.uid) }) : null) : null),
    can ? el('button', { type: 'button', class: 'tool edit', icon: busy ? 'commit' : 'pencil', 'aria-label': busy ? 'Save' : 'Edit', onclick: () => {
      if (busy) return save();
      editing = { uid: note.uid, box: el('textarea', { rows: 1, 'aria-label': 'Edit note', oninput: e => grow(e.target) }) };
      editing.box.value = note.text;
      drawFeedback(app);
      grow(editing.box);
      editing.box.focus();
    } }) : null);
  return can ? swipeable(body, [{ kind: 'delete', icon: 'trash', label: 'Delete note', run: () => { if (busy) editing = null; app.tap('deleteNote', { note: note.uid }); } }], { full: true }) : body;
}

export function drawFeedback(lent) {
  app = lent;
  if (!page.firstChild) { page.append(composer, list); drawComposer(); }
  composer.hidden = !app.canEdit();
  const focused = editing && document.activeElement === editing.box;
  const all = current(), half = all.filter(n => (filter === 'open') === n.open);
  const shown = half.filter(n => !about || n.platform === about || n.platform === 'both');
  const name = PLATFORMS.find(p => p[0] === about)?.[1];
  list.replaceChildren(...[
    resolved ? el('div', { class: 'undo' }, el('span', { class: 'glyph green', icon: 'done' }), 'Marked done', el('span', { class: 'gap' }),
      el('button', { type: 'button', onclick: () => { const note = resolved; resolved = null; app.tap('resolveNote', { note, on: false }); } }, 'Undo')) : null,
    segments([['open', 'Open'], ['done', 'Done']], filter, v => { filter = v; drawFeedback(app); }),
    el('div', { class: 'pills' }, ...PLATFORMS.slice(0, 2).map(([id, label, icon]) => pill(label, icon, about === id, () => { about = about === id ? null : id; drawFeedback(app); },
      half.filter(n => n.platform === id || n.platform === 'both').length))),
    el('div', { class: 'rows' }, ...(shown.length ? shown.map(row) : [el('p', { class: 'line quiet' },
      !loaded ? 'Loading…' : name ? `Nothing here for ${name}` : filter === 'open' ? 'Nothing open' : 'Nothing done yet')])),
  ].filter(Boolean));
  if (focused) editing.box.focus();
}

export async function fetchNotes(lent) {
  app = lent;
  if (!loaded) { const kept = await app.load('notes'); if (kept) { notes = kept; loaded = true; if (app.tab() === 'feedback') drawFeedback(app); } }
  try { notes = await app.call('notes'); loaded = true; await app.keep('notes', notes); } catch { return; }
  if (app.tab() === 'feedback' && !(typing(list) && !editing)) drawFeedback(app);
}
