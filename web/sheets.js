// The sheets: `TaskDetailSheet`, `SettingsSheet`, `BudgetEditorSheet` and `TagEditorSheet`, in the same order and words.

import { act, ask, budgeted, choose, compact, el, group, line, navButton, segments, sheet, stepper, swipeable, titled } from './ui.js';

const spot = color => el('i', { class: 'spot', color });

// ---- A task

export function taskSheet(app, uid) {
  const before = app.view()?.tasks.find(t => t.uid === uid);
  if (!before) return;
  let name = before.name;
  sheet(shut => {
    const s = app.view(), task = s.tasks.find(t => t.uid === uid);
    if (!task) return null;
    const tap = (type, extra) => app.tap(type, { task: uid, ...extra });
    const commit = () => { const next = name.trim(); if (next && next !== task.name) tap('rename', { name: next }); };
    return {
      title: task.name,
      right: navButton('Done', () => { commit(); shut(); }, true),
      body: [
        group('Name', null, el('form', { class: 'line', onsubmit: e => { e.preventDefault(); e.target.firstChild.blur(); commit(); } },
          el('input', { value: name, 'aria-label': 'Name', maxlength: 200, oninput: e => { name = e.target.value; } }))),
        group('Project', null,
          choose('Project', [['', 'Inbox'], ...s.groups.map(g => [g.uid, g.name])], task.projectID ?? '', v => tap('setGroup', v ? { project: v } : {})),
          act('New project…', () => ask({ title: 'New project', field: 'Name', action: 'Create', run: text => {
            const project = s.groups.find(g => g.name.toLowerCase() === text.toLowerCase())?.uid ?? crypto.randomUUID();
            app.tap('addGroup', { project, name: text }).then(() => tap('setGroup', { project }));
          } }))),
        group('Colour', null, task.projectID
          ? el('div', { class: 'line plain' }, el('i', { class: 'spot large', color: task.color }), el('small', {}, 'Derived from the project\'s colour'))
          : el('div', { class: 'colours' }, ...s.palette.map(hex => el('button', { type: 'button', color: hex, 'aria-label': hex,
            'aria-pressed': String(hex.toLowerCase() === task.own.toLowerCase()), onclick: () => tap('setColor', { value: hex }) })))),
        group('Today', null, line('Tracked today', el('span', { class: 'value' }, compact(task.today))),
          line('All time', el('span', { class: 'value' }, compact(task.total)))),
        group(null, 'Finished tasks still count in Today and All Time, struck through. Archiving removes them from both.',
          act(task.finished ? 'Mark unfinished' : 'Mark finished', () => { tap(task.finished ? 'unfinish' : 'finish'); shut(); }),
          act('Archive', () => { tap('archive'); shut(); }),
          act('Delete task', () => ask({ title: `Delete “${task.name}”?`, action: 'Delete', danger: true,
            message: 'This removes the task and all its recorded intervals. It cannot be undone.',
            run: () => { shut(); tap('delete'); } }), { danger: true })),
      ],
    };
  });
}

// ---- Settings

const LADDER = [0, 5, 10, 15, 30, 60, 120, 180, 300];      // AppSettings.microPauseLadder

export function settingsSections(app) {
  const s = app.view();
  if (!s) return [el('p', { class: 'empty' }, 'Loading…')];
  const now = s.settings;
  const set = (key, value) => app.tap('setting', { key, value: String(value) });
  const steps = (title, caption, key, by, low, high, label, disabled) => stepper(title, caption, label(now[key]),
    () => set(key, Math.max(low, now[key] - by)), () => set(key, Math.min(high, now[key] + by)), disabled);
  const minutes = n => `${n}m`, orOff = unit => n => n ? `${n}${unit}` : 'Off';
  const rung = Math.max(0, LADDER.findIndex(n => n >= now.microPauseSeconds));
  const quiet = !now.promptsEnabled;
  return [
    group('Metrics', null,
      steps('Awake hours', 'what “used” is measured against — the rest is unaccounted', 'wakingHours', 1, 4, 24, n => `${n}h`),
      steps('Deep block ≥', 'sessions this long count toward Focus %', 'deepBlockMinutes', 5, 5, 120, minutes),
      stepper('Ignore pauses ≤', 'a pause this short doesn\'t break a block — or your break counter',
        now.microPauseSeconds === 0 ? 'Off' : now.microPauseSeconds < 60 ? `${now.microPauseSeconds}s` : `${Math.floor(now.microPauseSeconds / 60)}m`,
        () => set('microPauseSeconds', LADDER[Math.max(0, rung - 1)]), () => set('microPauseSeconds', LADDER[Math.min(LADDER.length - 1, rung + 1)])),
      steps('Quiet after', 'tasks untouched this long are marked quiet, not done', 'dormantAfterDays', 5, 0, 365, orOff('d'))),
    group('Nudges', 'Delivered as notifications. Unlike the Mac, the screen turning off does not pause the timer — a phone screen goes dark while you\'re still working.',
      el('label', { class: 'line' }, titled('Nudges', 'both prompts below'), el('span', { class: 'gap' }),
        el('input', { type: 'checkbox', class: 'switch', role: 'switch', checked: !quiet, onchange: e => { e.target.blur(); set('promptsEnabled', e.target.checked ? 1 : 0); } })),
      steps('Still working?', 'ask after a session runs this long', 'autoPauseMinutes', 15, 0, 240, orOff('m'), quiet),
      steps('Still paused?', 'ask after a task sits paused this long', 'idleNudgeMinutes', 5, 0, 120, orOff('m'), quiet),
      steps('Break after', 'suggest a break after this much work, counted across all tasks', 'breakEveryMinutes', 15, 0, 240, orOff('m'), quiet),
      steps('A break is', 'time away this long resets the counter; shorter doesn\'t', 'breakRestMinutes', 5, 1, 60, minutes, quiet || !now.breakEveryMinutes),
      ...app.nudgeRows()),
    group('Tags & budgets', 'Budgets show as a section on the Metrics tab, as on the Mac.',
      act('Budgets…', () => budgetSheet(app), { icon: 'target' }), act('Tags…', () => tagSheet(app), { icon: 'tag' })),
    group('Devices', 'Naming this device is how it appears on other devices\' timelines. Leave it blank to use the automatic name. Time recorded elsewhere shows on the day timeline, and the session list names which device each block came from.',
      el('form', { class: 'line', onsubmit: e => { e.preventDefault(); e.target.querySelector('input').blur(); } }, el('span', {}, 'This device'),
        el('input', { class: 'trailing', 'aria-label': 'Name of this device', placeholder: 'iphone-cloud', value: s.device === 'iphone-cloud' ? '' : s.device,
          maxlength: 60, autocorrect: 'off', autocapitalize: 'words',
          onblur: e => { const next = e.target.value.trim(); if ((next || 'iphone-cloud') !== s.device) app.tap('deviceLabel', { name: next }); } })),
      ...s.devices.map(d => line(el('span', { class: 'device' }, el('span', { class: 'glyph', icon: d.id === 'iphone-cloud' ? 'phone' : 'desktop' }), d.label),
        el('small', {}, d.id === 'iphone-cloud' ? 'this device' : 'synced')))),
    ...app.syncSections(s),
  ];
}

// ---- Budgets

const PERIODS = ['day', 'week', 'month'];
function budgetSheet(app) {
  const s = app.view(), lists = {
    task: s.tasks.filter(t => !t.archived && !t.past), project: s.groups, tag: s.tags,
  };
  let kind = 'project', subject = lists.project[0]?.uid ?? '', direction = 'atLeast', period = 'week', hours = 10;
  const entry = sheet(shut => {
    const redraw = change => { change(); entry.draw(); };
    const who = lists[kind].find(x => x.uid === subject)?.name ?? '…';
    return {
      title: 'New budget', left: navButton('Cancel', shut),
      right: navButton('Save', () => {
        app.tap('setTarget', { [kind]: subject, seconds: hours * 3600, key: direction, value: period });
        shut();
      }, true, !subject),
      body: [
        group('Applies to', null,
          segments([['task', 'Task'], ['project', 'Project'], ['tag', 'Tag']], kind, v => redraw(() => { kind = v; subject = lists[v][0]?.uid ?? ''; })),
          choose('Subject', [['', 'Choose…'], ...lists[kind].map(x => [x.uid, x.name])], subject, v => redraw(() => { subject = v; }))),
        group('Budget', null,
          choose('Direction', [['atLeast', '≥  at least'], ['atMost', '≤  at most']], direction, v => redraw(() => { direction = v; })),
          choose('Per', PERIODS.map(p => [p, p]), period, v => redraw(() => { period = v; })),
          stepper('Hours', null, budgeted(hours * 3600), () => redraw(() => { hours = Math.max(.5, hours - .5); }), () => redraw(() => { hours = Math.min(200, hours + .5); }))),
        group(null, null, el('p', { class: 'line summary' }, `Spend ${direction === 'atLeast' ? 'at least' : 'at most'} ${budgeted(hours * 3600)} on ${who} per ${period}.`)),
      ],
    };
  });
}

// ---- Tags

function tagSheet(app) {
  sheet(shut => {
    const s = app.view();
    const count = tag => s.groups.filter(g => g.tags.includes(tag.uid)).length;
    return {
      title: 'Tags', left: navButton('Done', shut),
      right: navButton('+', () => ask({ title: 'New tag', field: 'Name', action: 'Add', run: name => app.tap('addTag', { tag: crypto.randomUUID(), name }) })),
      body: [
        group('Tags', 'Deleting a tag detaches it from every project and removes any budget pointing at it.',
          ...(s.tags.length ? s.tags.map(tag => swipeable(line(el('span', { class: 'device' }, spot(tag.color), tag.name),
            el('small', {}, `${count(tag)} project${count(tag) === 1 ? '' : 's'}`)), [
            { kind: 'delete', label: 'Delete', run: () => app.tap('deleteTag', { tag: tag.uid }) },
            { kind: 'plain', label: 'Rename', run: () => ask({ title: 'Rename tag', field: 'Name', value: tag.name, action: 'Rename', run: name => app.tap('renameTag', { tag: tag.uid, name }) }) },
          ], { full: true })) : [line(el('small', {}, 'No tags yet'))])),
        ...(s.tags.length ? s.groups : []).map(g => group(el('span', { class: 'device' }, spot(g.color), g.name), null,
          ...s.tags.map(tag => {
            const on = g.tags.includes(tag.uid);
            return el('button', { type: 'button', class: 'line', 'aria-pressed': String(on), onclick: () => app.tap('tagProject', { tag: tag.uid, project: g.uid, on: !on }) },
              el('span', { class: 'device' }, spot(tag.color), tag.name), el('span', { class: 'gap' }), on ? el('span', { class: 'glyph blue', icon: 'check' }) : null);
          }))),
      ],
    };
  });
}
