// Drawing helpers shared by the pages.

const SVG = {
  play: '<svg viewBox="0 0 24 24" aria-hidden="true"><path class="solid" d="M8 5v14l11-7z"/></svg>',
  pause: '<svg viewBox="0 0 24 24" aria-hidden="true"><path class="solid" d="M7 5h3.5v14H7zM13.5 5H17v14h-3.5z"/></svg>',
  toggleOn: '<svg viewBox="0 0 24 24" aria-hidden="true"><circle class="solid" cx="12" cy="12" r="10"/><path class="cutout" d="M8.6 8h2.3v8H8.6zM13.1 8h2.3v8h-2.3z"/></svg>',
  toggleOff: '<svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="9.3"/><path class="solid" d="M10 8.2v7.6l6-3.8z"/></svg>',
  search: '<svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="10.5" cy="10.5" r="6.5"/><path d="M15.5 15.5L21 21"/></svg>',
  clear: '<svg viewBox="0 0 24 24" aria-hidden="true"><circle class="solid" cx="12" cy="12" r="10"/><path class="cross" d="M8.5 8.5l7 7M15.5 8.5l-7 7"/></svg>',
  create: '<svg viewBox="0 0 24 24" aria-hidden="true"><circle class="solid" cx="12" cy="12" r="10"/><path class="cross" d="M12 7.5v9M7.5 12h9"/></svg>',
  send: '<svg viewBox="0 0 24 24" aria-hidden="true"><circle class="solid" cx="12" cy="12" r="10"/><path class="cross" d="M12 17V7.5M8 11l4-4 4 4"/></svg>',
  moon: '<svg viewBox="0 0 24 24" aria-hidden="true"><path class="solid" d="M19.5 15.6A8.6 8.6 0 0 1 8.4 4.5a8.6 8.6 0 1 0 11.1 11.1z"/><path d="M15 4h5l-5 6h5"/></svg>',
  archive: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M3.5 5h17v4h-17zM5 9v10h14V9M9.5 12.5h5"/></svg>',
  check: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M5 12.5l4.5 4.5L19 7"/></svg>',
  undo: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M8 4L4 8l4 4M4 8h10a5.5 5.5 0 0 1 0 11H9"/></svg>',
  info: '<svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="9"/><path d="M12 11v5.5M12 7.6v.1"/></svg>',
  feedback: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M5 4h14v11l-5 5H5zM14 20v-5h5M8.5 8.5h7M8.5 12h4"/></svg>',
  mac: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M5.5 5.5h13v10h-13zM2.5 18.5h19"/></svg>',
  desktop: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M3.5 4.5h17v11.5h-17zM12 16v4M8.5 20h7"/></svg>',
  phone: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M7.5 3h9v18h-9zM10.8 18.5h2.4"/></svg>',
  both: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M13 16H4V6h13v2M2 19h11M16 11h5.5v9.5H16z"/></svg>',
  photo: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M13 5H3.5v14h17v-8M4 17l5-5 4 4 2.5-2.5L20 17M18.5 3v5M16 5.5h5"/></svg>',
  paste: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M8 6H5v14h9v-3M9 4h10v13H9zM12 4v2h4V4"/></svg>',
  pencil: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M5 19l1-4L16.5 4.5l3 3L9 18z"/></svg>',
  circle: '<svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="9"/></svg>',
  done: '<svg viewBox="0 0 24 24" aria-hidden="true"><circle class="solid" cx="12" cy="12" r="10"/><path class="cross" d="M7.5 12.3l3 3 6-6.3"/></svg>',
  commit: '<svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="9"/><path d="M8 12.3l3 3 5.3-6"/></svg>',
  target: '<svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="9"/><circle cx="12" cy="12" r="5"/><circle class="solid" cx="12" cy="12" r="1.6"/></svg>',
  tag: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M4 4h8l8.5 8.5-8 8L4 12zM8 8v.1"/></svg>',
  sync: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M20 10a8 8 0 0 0-14.5-2.5M4 14a8 8 0 0 0 14.5 2.5M5 3.5v4.3h4.3M19 20.5v-4.3h-4.3"/></svg>',
  plus: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 5v14M5 12h14"/></svg>',
  minus: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M5 12h14"/></svg>',
  right: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M9 5l7 7-7 7"/></svg>',
  chevron: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M5 9l7 7 7-7"/></svg>',
  stop: '<svg viewBox="0 0 24 24" aria-hidden="true"><path class="solid" d="M7 7h10v10H7z"/></svg>',
  more: '<svg viewBox="0 0 24 24" aria-hidden="true"><circle class="solid" cx="6" cy="12" r="1.6"/><circle class="solid" cx="12" cy="12" r="1.6"/><circle class="solid" cx="18" cy="12" r="1.6"/></svg>',
  tasks: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M4 7l1.5 1.5L8 6M4 16l1.5 1.5L8 15M12 7.5h8M12 16.5h8"/></svg>',
  metrics: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M4 20h16M7 16v-4M12 16V6M17 16V9"/></svg>',
  settings: '<svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="12" cy="12" r="3.2"/><path d="M12 2.8l1 2.7 2.3 1 2.6-1.2 1.8 1.8-1.2 2.6 1 2.3 2.7 1-2.7 1-1 2.3 1.2 2.6-1.8 1.8-2.6-1.2-2.3 1-1 2.7-1-2.7-2.3-1-2.6 1.2-1.8-1.8 1.2-2.6-1-2.3-2.7-1 2.7-1 1-2.3-1.2-2.6 1.8-1.8 2.6 1.2 2.3-1z"/></svg>',
  trash: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M5 7h14M10 4h4M7 7l1 13h8l1-13M10.5 11v5M13.5 11v5"/></svg>',
  down: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 5v14M6 13l6 6 6-6"/></svg>',
  up: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 19V5M6 11l6-6 6 6"/></svg>',
  cut: '<svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="6" cy="7" r="2.5"/><circle cx="6" cy="17" r="2.5"/><path d="M8 8.5L20 17M8 15.5L20 7"/></svg>',
};

export const two = n => String(n).padStart(2, '0');
/** `Format.durationHundredths`, for the clocks you watch. Truncated, or .99 would flash as .100. */
export function stopwatch(seconds) {
  const c = Math.floor(Math.max(0, seconds) * 100), t = Math.floor(c / 100), h = Math.floor(t / 3600), m = Math.floor(t % 3600 / 60);
  return `${h ? `${h}:${two(m)}` : m}:${two(t % 60)}.${two(c % 100)}`;
}
/** `BudgetRows.duration`: no minutes past 100 hours. */
export function budgeted(seconds) {
  const t = Math.round(seconds), h = Math.floor(t / 3600), m = Math.floor(t % 3600 / 60);
  return t <= 0 ? '0' : t < 60 ? `${t}s` : !h ? `${m}m` : h >= 100 || !m ? `${h}h` : `${h}h ${m}m`;
}
/** Matches the Mac's `Format.compact`. */
export function compact(seconds) {
  const t = Math.max(0, Math.round(seconds));
  if (t < 60) return `${t}s`;
  const m = Math.floor(t / 60), h = Math.floor(m / 60), d = Math.floor(h / 24);
  if (m < 60) return `${m}m`;
  if (h < 24) return m % 60 ? `${h}h ${m % 60}m` : `${h}h`;
  return h % 24 ? `${d}d ${h % 24}h` : `${d}d`;
}

/** Elements, never HTML strings: task names are typed by people. */
export function el(tag, props = {}, ...children) {
  const node = document.createElement(tag);
  const { icon, color, ...rest } = props;
  for (const [key, value] of Object.entries(rest)) {
    if (key.startsWith('on')) node.addEventListener(key.slice(2), value);
    else if (key === 'class') node.className = value;
    else if (value != null && value !== false) node.setAttribute(key, value === true ? '' : value);
  }
  if (icon) node.innerHTML = SVG[icon];
  if (color && /^#[0-9a-f]{3,8}$/i.test(color)) node.style.setProperty('--c', color);
  node.append(...children.filter(c => c != null));
  return node;
}

const NS = 'http://www.w3.org/2000/svg';
export function svg(tag, props = {}, ...children) {
  const node = document.createElementNS(NS, tag);
  for (const [key, value] of Object.entries(props)) if (value != null) node.setAttribute(key, value);
  node.append(...children.filter(c => c != null));
  return node;
}

/** `ProgressRing`: a track, the progress from the top, a second darker lap past 100%, and where it should be. */
export function ring(size, width, fraction, color, { pace, inset = 0 } = {}) {
  const c = size / 2, r = c - inset, whole = 2 * Math.PI * r;
  const lap = (part, w, extra = {}) => part <= 0 ? null : svg('circle', { cx: c, cy: c, r, fill: 'none', stroke: color,
    'stroke-width': w, 'stroke-linecap': 'round', 'stroke-dasharray': `${whole * Math.min(part, 1)} ${whole}`,
    transform: `rotate(-90 ${c} ${c})`, ...extra });
  return [
    svg('circle', { cx: c, cy: c, r, class: 'track', 'stroke-width': width }),
    lap(fraction, width), lap(fraction - 1, width * .55, { class: 'lap' }),
    pace > .01 && pace < .99 ? svg('line', { class: 'pace', x1: c, x2: c, y1: c - r - 1.5, y2: c - r + width + 1.5,
      transform: `rotate(${pace * 360} ${c} ${c})` }) : null,
  ];
}
export const rings = (size, label, ...parts) =>
  svg('svg', { viewBox: `0 0 ${size} ${size}`, style: `width:${size}px;height:${size}px`, class: 'ring', role: 'img', 'aria-label': label }, ...parts.flat());

/**
 * The system's swipe on a row: a short swipe left parks the buttons, a long one runs the first when `full`.
 * The page keeps vertical scrolling (`touch-action: pan-y` on the row).
 */
let parked = null;
export function swipeable(row, actions, { full = false } = {}) {
  const width = (actions[0].icon ? 64 : 76) * actions.length;
  const buttons = el('div', { class: 'swipe-actions', style: `width:${width}px`, inert: true }, ...actions.map(a =>
    el('button', { type: 'button', class: a.kind, icon: a.icon, 'aria-label': a.label, onclick: () => { slide(0); a.run(); } }, a.icon ? null : a.label)));
  const outer = el('div', { class: 'swipe' }, buttons, row);
  let from = null, offset = 0, dragging = false;
  const slide = x => {
    offset = x;
    row.style.transform = x ? `translateX(${x}px)` : '';
    buttons.inert = !x;
    outer.classList.toggle('open', Boolean(x));
    if (x) parked = close; else if (parked === close) parked = null;
  };
  const close = () => slide(0);
  row.addEventListener('touchstart', e => {
    if (parked && parked !== close) parked();
    from = { x: e.touches[0].clientX - offset, y: e.touches[0].clientY };
    dragging = false;
  }, { passive: true });
  row.addEventListener('touchmove', e => {
    if (!from) return;
    const dx = e.touches[0].clientX - from.x, dy = e.touches[0].clientY - from.y;
    if (!dragging && Math.abs(dx - offset) < 10) return;
    if (!dragging && Math.abs(dy) > Math.abs(dx - offset)) { from = null; return; }
    dragging = true;
    outer.classList.add('dragging');
    slide(Math.min(0, dx));
  }, { passive: true });
  const end = () => {
    outer.classList.remove('dragging');
    if (dragging) {
      if (full && -offset > row.offsetWidth * .6) { slide(0); actions[0].run(); }
      else slide(-offset > width / 2 ? -width : 0);
    }
    from = null;
  };
  row.addEventListener('touchend', end);
  row.addEventListener('touchcancel', end);
  // The lift at the end of a swipe is not a tap on the row.
  row.addEventListener('click', e => { if (dragging || offset) { e.stopPropagation(); e.preventDefault(); if (!dragging) slide(0); dragging = false; } }, true);
  return outer;
}

/**
 * Press and hold, as `.contextMenu` with `.draggable`: holding opens the menu, moving while you hold drags
 * instead. Listens in the capture phase so a lifted row can't also start a swipe.
 */
export function holdable(node, { menu, ghost, over, drop }) {
  let timer = null, lifted = false, from = null, copy = null, target = null;
  const end = dropped => {
    clearTimeout(timer);
    timer = null;
    if (copy) { copy.remove(); copy = null; over(null); if (dropped && target) drop(target); }
    target = null;
  };
  node.addEventListener('touchstart', e => {
    const { clientX: x, clientY: y } = e.touches[0];
    from = { x, y };
    lifted = false;
    if (e.touches.length > 1) return end(false);
    timer = setTimeout(() => { lifted = true; openMenu(node, menu()); }, 500);
  }, { passive: true, capture: true });
  node.addEventListener('touchmove', e => {
    const { clientX: x, clientY: y } = e.touches[0], moved = Math.hypot(x - from.x, y - from.y);
    if (!lifted) { if (moved > 8) { clearTimeout(timer); timer = null; } return; }
    e.preventDefault();
    e.stopImmediatePropagation();
    if (!copy) {
      if (moved < 10) return;
      closeMenu();
      copy = ghost();
      copy.classList.add('ghost');
      document.body.append(copy);
    }
    copy.style.transform = `translate(${x - 24}px, ${y - 52}px)`;
    if (y < 120) scrollBy(0, -8); else if (y > innerHeight - 170) scrollBy(0, 8);
    target = document.elementFromPoint(x, y)?.closest('[data-task]') ?? null;
    over(target);
  }, { passive: false, capture: true });
  const lift = ok => e => {
    if (lifted) { e.preventDefault(); e.stopImmediatePropagation(); }
    end(ok);
  };
  node.addEventListener('touchend', lift(true), { capture: true });
  node.addEventListener('touchcancel', lift(false), { capture: true });
  node.addEventListener('contextmenu', e => { e.preventDefault(); if (!lifted && !timer) openMenu(node, menu()); });
}

let menuOpen = null;
export const closeMenu = () => { menuOpen?.remove(); menuOpen = null; };
function openMenu(near, items) {
  closeMenu();
  const box = near.getBoundingClientRect();
  const below = box.bottom + 8 + items.length * 46 < innerHeight - 90;
  const held = near.cloneNode(true);
  held.inert = true;
  held.style.cssText += `;top:${box.top}px;left:${box.left}px;width:${box.width}px`;
  menuOpen = el('div', { class: 'menu-layer', onclick: closeMenu }, held,
    el('div', { class: 'menu', style: below ? `top:${box.bottom + 8}px;left:${box.left}px` : `bottom:${innerHeight - box.top + 8}px;left:${box.left}px` },
      ...items.map(i => el('button', { type: 'button', onclick: i.run }, i.label, el('span', { icon: i.icon })))));
  document.body.append(menuOpen);
}

/** Pull to refresh. An app opened from the Home Screen has no reload button and no pull of its own. */
export function pullable(run) {
  const mark = el('div', { class: 'pull', 'aria-hidden': true }, el('span', { icon: 'sync' }));
  document.body.prepend(mark);
  let from = null, pulled = 0, busy = false;
  const place = (y, turn) => { mark.style.transform = `translate(-50%, ${y}px) rotate(${turn}deg)`; mark.style.opacity = Math.min(1, y / 60); };
  addEventListener('touchstart', e => {
    from = !busy && scrollY <= 0 && e.touches.length === 1 && !e.target.closest('dialog, #dock') ? { x: e.touches[0].clientX, y: e.touches[0].clientY } : null;
    pulled = 0;
  }, { passive: true });
  addEventListener('touchmove', e => {
    if (!from) return;
    const dy = e.touches[0].clientY - from.y;
    if (!pulled && Math.abs(e.touches[0].clientX - from.x) > Math.abs(dy)) { from = null; return; }
    pulled = scrollY > 0 ? 0 : Math.max(0, dy);
    place(Math.min(70, pulled * .5), pulled * 2);
  }, { passive: true });
  addEventListener('touchend', async () => {
    if (!from) return;
    from = null;
    if (pulled < 120) return place(0, 0);
    busy = true;
    mark.classList.add('busy');
    try { await run(); } finally { busy = false; mark.classList.remove('busy'); place(0, 0); }
  }, { passive: true });
}

// ---- Forms and sheets, shaped like SwiftUI's `Form`

export const group = (title, foot, ...rows) => el('section', { class: 'group' },
  title ? el('h3', {}, title) : null, el('div', { class: 'rows' }, ...rows), ...[foot].flat().filter(Boolean).map(f => el('p', { class: 'foot' }, f)));
export const line = (label, ...rest) => el('div', { class: 'line' }, label instanceof Node ? label : el('span', {}, label), el('span', { class: 'gap' }), ...rest);
export const act = (label, run, { icon, danger, disabled } = {}) => el('button', { type: 'button', class: danger ? 'line act danger' : 'line act', disabled, onclick: run },
  icon ? el('span', { class: 'glyph', icon }) : null, label);
export const titled = (title, caption) => el('span', { class: 'titled' }, el('span', {}, title), el('small', {}, caption));
export const stepper = (title, caption, value, down, up, disabled) => el('div', { class: disabled ? 'line off' : 'line' }, caption ? titled(title, caption) : el('span', {}, title), el('span', { class: 'gap' }),
  el('button', { type: 'button', class: 'step', icon: 'minus', 'aria-label': `${title}: less`, disabled, onclick: down }),
  el('code', { class: 'value' }, value),
  el('button', { type: 'button', class: 'step', icon: 'plus', 'aria-label': `${title}: more`, disabled, onclick: up }));
export function choose(label, options, value, pick) {
  const select = el('select', { 'aria-label': label, onchange: e => { e.target.blur(); pick(e.target.value); } },
    ...options.map(([v, text]) => el('option', { value: v, selected: v === value }, text)));
  return el('label', { class: 'line' }, el('span', {}, label), el('span', { class: 'gap' }), select);
}
export const segments = (options, value, pick) => el('div', { class: 'segments', role: 'group' }, ...options.map(([v, text]) =>
  el('button', { type: 'button', 'aria-pressed': String(v === value), onclick: () => pick(v) }, text)));
export const typing = root => root.contains(document.activeElement) && /^(INPUT|TEXTAREA|SELECT)$/.test(document.activeElement.tagName);

const sheets = [];
/** `content` is asked again after every change, and returns null when what it shows is gone. */
export function sheet(content) {
  const node = el('dialog', { class: 'sheet' });
  const entry = { node, draw: () => {
    const c = content(shut);
    if (!c) return shut();
    const top = node.scrollTop;
    node.replaceChildren(el('header', { class: 'nav' }, el('span', {}, c.left), el('h2', { tabindex: -1, autofocus: true }, c.title), el('span', {}, c.right)), ...c.body);
    node.scrollTop = top;
  } };
  const shut = () => { if (!sheets.includes(entry)) return; sheets.splice(sheets.indexOf(entry), 1); node.close(); node.remove(); };
  node.addEventListener('cancel', e => { e.preventDefault(); shut(); });
  node.addEventListener('click', e => { if (e.target === node) shut(); });
  // Dragging the title bar down closes it.
  let from = null;
  node.addEventListener('touchstart', e => { from = e.target.closest('.nav') ? e.touches[0].clientY : null; }, { passive: true });
  node.addEventListener('touchend', e => { if (from != null && e.changedTouches[0].clientY - from > 70) shut(); from = null; }, { passive: true });
  sheets.push(entry);
  document.body.append(node);
  entry.draw();
  node.showModal();
  return entry;
}
export const redrawSheets = () => { for (const s of [...sheets]) if (!typing(s.node)) s.draw(); };
export const sheetOpen = () => sheets.length > 0;
export const navButton = (label, run, strong, disabled) => el('button', { type: 'button', class: strong ? 'nav-button strong' : 'nav-button', disabled, onclick: run,
  ...(label === '+' ? { icon: 'plus', 'aria-label': 'Add' } : {}) }, label === '+' ? null : label);

/** An iOS alert: a title, perhaps one field, an action and Cancel. */
export function ask({ title, message, field, value = '', action, cancel = 'Cancel', danger, run }) {
  const input = field ? el('input', { value, placeholder: field, 'aria-label': field, maxlength: 200, autofocus: true, autocorrect: 'off' }) : null;
  const shut = () => { node.close(); node.remove(); };
  const go = e => { e.preventDefault(); const typed = input?.value.trim(); shut(); if (!field || typed) run(typed); };
  const node = el('dialog', { class: 'alert' }, el('form', { onsubmit: go }, el('h2', {}, title), message ? el('p', {}, message) : null, input,
    el('div', {}, el('button', { type: 'button', onclick: shut }, cancel), el('button', { type: 'submit', class: danger ? 'danger' : 'strong' }, action))));
  node.addEventListener('cancel', e => { e.preventDefault(); shut(); });
  document.body.append(node);
  node.showModal();
}
