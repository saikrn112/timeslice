// `TaskSearch` from Core, line for line, because search has to work with no connection. Change them together.

/** "profiling /tensor" → a name and the project after the last slash that starts a word. */
export function parse(query) {
  let slash = -1;
  for (let i = 0; i < query.length; i++) if (query[i] === '/' && (i === 0 || /\s/.test(query[i - 1]))) slash = i;
  return slash < 0 ? { name: query.trim(), token: null }
    : { name: query.slice(0, slash).trim(), token: query.slice(slash + 1).trim() };
}

/** A substring beats word initials, which beat scattered letters. 0 is no match. */
export function score(query, candidate) {
  if (!query) return 0;
  const length = [...candidate].length, at = candidate.indexOf(query);
  if (at >= 0) return 4000 + (at === 0 ? 2000 : ' -_/'.includes(candidate[at - 1]) ? 1000 : 0) + Math.max(0, 400 - length * 4);
  const initials = candidate.split(/[ \-_/]+/).filter(Boolean).map(w => [...w][0]).join('');
  if (initials.startsWith(query)) return 3000 + Math.max(0, 400 - length * 4);
  const wanted = [...query];
  let found = 0;
  for (const letter of candidate) if (letter === wanted[found]) found++;
  return found === wanted.length ? 100 + Math.max(0, 100 - length) : 0;
}

const tier = t => t.archived ? 2 : t.finished ? 1 : 0;
export function rank(query, tasks) {
  const q = query.trim().toLowerCase();
  const points = new Map(tasks.map(t => [t, Math.max(score(q, t.name.toLowerCase()),
    t.project ? Math.floor(score(q, t.project.toLowerCase()) / 2) : 0)]));
  return tasks.filter(t => !q || points.get(t) > 0).sort((a, b) =>
    (q ? points.get(b) - points.get(a) : 0) || tier(a) - tier(b) || (b.last ?? -1e12) - (a.last ?? -1e12)
    || a.name.localeCompare(b.name, undefined, { sensitivity: 'base' })).slice(0, 50);
}

/** `TimerModel.searchResults`: a `/token` narrows to the projects it matches, the best eight. */
export function search(query, tasks, groups) {
  const { name, token } = parse(query);
  if (token) {
    const matched = new Set(groups.map(g => [g, score(token.toLowerCase(), g.name.toLowerCase())]).filter(([, s]) => s > 0)
      .sort((a, b) => b[1] - a[1] || (a[0].name < b[0].name ? -1 : 1)).slice(0, 8).map(([g]) => g.uid));
    tasks = tasks.filter(t => matched.has(t.projectID));
  }
  return rank(name, tasks);
}
