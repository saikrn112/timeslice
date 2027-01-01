// Drawing helpers shared by the pages.

const SVG = {
  play: '<svg viewBox="0 0 24 24" aria-hidden="true"><path class="solid" d="M8 5v14l11-7z"/></svg>',
  pause: '<svg viewBox="0 0 24 24" aria-hidden="true"><path class="solid" d="M7 5h3.5v14H7zM13.5 5H17v14h-3.5z"/></svg>',
  stop: '<svg viewBox="0 0 24 24" aria-hidden="true"><path class="solid" d="M7 7h10v10H7z"/></svg>',
  more: '<svg viewBox="0 0 24 24" aria-hidden="true"><circle class="solid" cx="6" cy="12" r="1.6"/><circle class="solid" cx="12" cy="12" r="1.6"/><circle class="solid" cx="18" cy="12" r="1.6"/></svg>',
  tasks: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M4 7l1.5 1.5L8 6M4 16l1.5 1.5L8 15M12 7.5h8M12 16.5h8"/></svg>',
  metrics: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M4 20h16M7 16v-4M12 16V6M17 16V9"/></svg>',
  settings: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M4 7h9M17 7h3M4 17h3M11 17h9"/><circle cx="15" cy="7" r="2"/><circle cx="9" cy="17" r="2"/></svg>',
  trash: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M5 7h14M10 4h4M7 7l1 13h8l1-13M10.5 11v5M13.5 11v5"/></svg>',
  down: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 5v14M6 13l6 6 6-6"/></svg>',
  up: '<svg viewBox="0 0 24 24" aria-hidden="true"><path d="M12 19V5M6 11l6-6 6 6"/></svg>',
  cut: '<svg viewBox="0 0 24 24" aria-hidden="true"><circle cx="6" cy="7" r="2.5"/><circle cx="6" cy="17" r="2.5"/><path d="M8 8.5L20 17M8 15.5L20 7"/></svg>',
};

export const two = n => String(n).padStart(2, '0');
export function duration(seconds) {
  const t = Math.max(0, Math.floor(seconds)), h = Math.floor(t / 3600), m = Math.floor(t % 3600 / 60);
  return h ? `${h}:${two(m)}:${two(t % 60)}` : `${m}:${two(t % 60)}`;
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
  const width = 64 * actions.length;
  const buttons = el('div', { class: 'swipe-actions', style: `width:${width}px`, inert: true }, ...actions.map(a =>
    el('button', { type: 'button', class: a.kind, icon: a.icon, 'aria-label': a.label, onclick: () => { slide(0); a.run(); } })));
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
