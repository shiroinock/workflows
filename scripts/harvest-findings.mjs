// Collects the minor findings that were set aside ("nits") in the owner's repositories, for
// rule-harvest.yml to sum up and to sort. Reads only; writes one JSON file.
//
//   node scripts/harvest-findings.mjs <out.json>
//
// A nit is a checkbox line in a comment on the open-or-closed issue labelled あとで直す, one comment
// per PR. Two shapes of comment are read:
//   - the old one, written by github-actions: first line `<!-- claude-review-nits pr=N -->`
//   - the new one, written by the owner: first line `#N <PR title>(<7-digit SHA> のレビュー)`
// Both carry lines like
//   - [ ] [`path:line`](https://github.com/<owner>/<repo>/blob/<SHA>/path#L<line>) what and why
// `- [x]` (already fixed) is dropped. Only comments by the owner or github-actions are read, since
// other people may comment on a public repository's issue.
//
// Environment:
//   GH_TOKEN   token that can read the repositories (a fine-grained token with read access to
//              issues and contents reaches the private ones; GITHUB_TOKEN only the public ones)
//   OWNER      the account whose repositories are read
//   SINCE_DAYS how far back to read, by when the comment was written (default 14)
//   GH_REPO    this repository, where the open candidates (label ルール候補) live
//
// For the sorting, each item also gets a `group` (the same words share a number) and, on the first
// item of a group, `context`: the lines around the place it points at, as of the commit it names.
// The repositories read get their language, root files, workflow names and lint, Renovate and pnpm
// settings, so the sorting can tell which built-in rules and settings are already on; the open
// candidates are listed so that the same pattern lands on the same issue.
//
// The output holds text from private repositories too. It stays on the runner: never upload it as
// an artifact or print it to the log, since this repository is public.

import { writeFileSync, appendFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';
import { group } from './harvest-summary.mjs';

const NIT_LINE = /^- \[( |x|X)\] \[`?([^\]`]+?)`?\]\((https:\/\/github\.com\/[^)\s]+)\)\s*(.*)$/;
const OLD_MARKER = /^<!-- claude-review-nits pr=(\d+) -->/;
const PR_HEADING = /^#(\d+) /m;
const MAX_TEXT = 2000;
const MAX_CONFIG = 4000;
const MAX_CONTEXT = 1200;
const CONTEXT_LINES = 8;
const CANDIDATE_MARKER = /<!-- rule-candidate key=([a-z0-9-]+) -->/;
// Lint, Renovate and pnpm settings worth showing, so the sorting can tell which built-in rules and
// settings are already on.
const CONFIG_FILES = [
  'biome.json',
  'biome.jsonc',
  '.oxlintrc.json',
  'ruff.toml',
  '.ruff.toml',
  'pyproject.toml',
  'Cargo.toml',
  'clippy.toml',
  '.shellcheckrc',
  '.swiftlint.yml',
  'package.json',
  'pnpm-workspace.yaml',
  'renovate.json',
  'renovate.json5',
  '.github/renovate.json',
  '.github/renovate.json5',
  '.renovaterc',
  '.renovaterc.json',
  '.github/static-rules-off',
];
const clip = (s, n) => (s.length > n ? `${s.slice(0, n)}…` : s);

// The nits in one comment: [{ pr, checked, where, url, text }]. Pure; used by the tests below.
export function parseNits(body) {
  const pr = Number((body.match(OLD_MARKER) ?? body.match(PR_HEADING))?.[1] ?? NaN);
  const nits = [];
  for (const line of body.split(/\r?\n/)) {
    const m = line.match(NIT_LINE);
    if (!m) continue;
    nits.push({
      pr: Number.isNaN(pr) ? null : pr,
      checked: m[1] !== ' ',
      where: m[2],
      url: m[3],
      text: clip(m[4].trim(), MAX_TEXT),
    });
  }
  return nits;
}

// The commit, path and line a permalink names: https://github.com/o/r/blob/<sha>/<path>#L<n>.
export function parsePermalink(url) {
  const m = url.match(/^https:\/\/github\.com\/([^/]+\/[^/]+)\/blob\/([0-9a-f]{7,40})\/([^#?]+)(?:#L(\d+))?/);
  return m ? { repo: m[1], sha: m[2], path: decodeURIComponent(m[3]), line: m[4] ? Number(m[4]) : null } : null;
}

// The lines around `line` (1-based) of `text`, numbered; null when there is no such line.
export function around(text, line, n = CONTEXT_LINES) {
  const lines = text.split('\n');
  if (!line || line < 1 || line > lines.length) return null;
  const from = Math.max(1, line - n);
  const to = Math.min(lines.length, line + n);
  const out = [];
  for (let i = from; i <= to; i += 1) out.push(`${i}: ${lines[i - 1]}`);
  return clip(out.join('\n'), MAX_CONTEXT);
}

async function main() {
  const out = process.argv[2];
  const { GH_TOKEN, OWNER, GH_REPO, GITHUB_OUTPUT } = process.env;
  if (!out || !GH_TOKEN || !OWNER) {
    console.error('usage: GH_TOKEN=… OWNER=… node scripts/harvest-findings.mjs <out.json>');
    process.exit(2);
  }
  const days = Number(process.env.SINCE_DAYS);
  const sinceDays = days > 0 ? days : 14;
  const since = new Date(Date.now() - sinceDays * 24 * 60 * 60 * 1000).toISOString();
  const authors = new Set([OWNER, 'github-actions[bot]']);

  async function api(path, { allow404 = false } = {}) {
    const res = await fetch(path.startsWith('https://') ? path : `https://api.github.com/${path}`, {
      headers: {
        Authorization: `Bearer ${GH_TOKEN}`,
        Accept: 'application/vnd.github+json',
        'X-GitHub-Api-Version': '2022-11-28',
      },
    });
    if (allow404 && res.status === 404) return { data: null, next: null };
    if (!res.ok) throw new Error(`${res.status} ${path}: ${await res.text()}`);
    const next = res.headers.get('link')?.match(/<([^>]+)>;\s*rel="next"/)?.[1] ?? null;
    return { data: await res.json(), next };
  }

  async function all(path) {
    const items = [];
    for (let url = path; url; ) {
      const { data, next } = await api(url);
      items.push(...data);
      url = next;
    }
    return items;
  }

  // A token of the owner lists the private repositories too; GITHUB_TOKEN cannot call /user.
  let repos;
  try {
    repos = await all('user/repos?affiliation=owner&per_page=100');
  } catch {
    repos = await all(`users/${OWNER}/repos?type=owner&per_page=100`);
  }
  repos = repos.filter((r) => r.owner.login === OWNER);
  // Every private repository of the owner, read or not: the sort job blanks these names wherever
  // Claude (or a setting file it read) wrote one. And the public ones, so that a public repository
  // without findings is not counted as a private one.
  const privateNames = repos.filter((r) => r.private).map((r) => r.full_name);
  repos = repos.filter((r) => !r.archived && !r.fork);
  const publicNames = repos.filter((r) => !r.private).map((r) => r.full_name);

  async function fileText(repo, path, ref) {
    const { data } = await api(`repos/${repo}/contents/${path.split('/').map(encodeURIComponent).join('/')}${ref ? `?ref=${ref}` : ''}`, { allow404: true });
    if (!data || Array.isArray(data) || data.encoding !== 'base64') return null;
    return Buffer.from(data.content, 'base64').toString('utf8');
  }

  const info = new Map();
  const result = { since, sinceDays, repos: [], items: [], failed: 0, privateNames, publicNames, openCandidates: [], declinedCandidates: [] };
  for (const r of repos) {
    if (!r.has_issues) continue;
    const repo = r.full_name;
    // One repository failing (a 5xx, say) must not stop the rest, and its error carries its path:
    // a private repository is only counted, since the log is public.
    try {
      // A repository without the label has no such issue: the API answers with an empty list.
      const issues = await all(`repos/${repo}/issues?labels=あとで直す&state=all&since=${since}&per_page=100`);
      let read = false;
      for (const issue of issues) {
        if (issue.pull_request) continue;
        const comments = await all(`repos/${repo}/issues/${issue.number}/comments?since=${since}&per_page=100`);
        for (const c of comments) {
          // `since` is by update time (ticking a box edits a comment); the window is by writing time.
          if (!authors.has(c.user?.login) || c.created_at < since) continue;
          read = true;
          for (const n of parseNits(c.body ?? '')) {
            if (n.checked) continue;
            result.items.push({ repo, private: r.private, commentUrl: c.html_url, ...n });
          }
        }
      }
      if (read) {
        info.set(repo, r);
        result.repos.push({ repo, private: r.private, language: r.language });
      }
    } catch (e) {
      result.failed += 1;
      console.error(r.private ? '非公開のリポジトリの1つを読めなかった' : `${repo} を読めなかった: ${String(e.message).split('\n')[0].slice(0, 200)}`);
    }
  }

  // The same words share a group; the first item of each group shows the code it points at.
  group(result.items).forEach((g, i) => {
    for (const it of g) it.group = i;
  });
  const seen = new Set();
  for (const it of result.items) {
    if (seen.has(it.group)) continue;
    seen.add(it.group);
    const at = parsePermalink(it.url);
    if (!at) continue;
    try {
      // The link's own repository; one that is not the item's is not read.
      if (at.repo.toLowerCase() !== it.repo.toLowerCase()) continue;
      const text = await fileText(it.repo, at.path, at.sha);
      const ctx = text === null ? null : around(text, at.line);
      if (ctx) it.context = ctx;
    } catch {
      // No context for this one; the sorting still has its text.
    }
  }

  // What each repository runs, as far as it can be read; a failure leaves the entry as it is.
  for (const entry of result.repos) {
    const r = info.get(entry.repo);
    try {
      const { data: tree } = await api(`repos/${entry.repo}/git/trees/${r.default_branch}`, { allow404: true });
      entry.rootFiles = tree ? tree.tree.map((t) => (t.type === 'tree' ? `${t.path}/` : t.path)) : [];
      // Names only: enough to tell whether a CI step is already there without the workflows' text.
      const { data: wf } = await api(`repos/${entry.repo}/contents/.github/workflows`, { allow404: true });
      entry.workflows = Array.isArray(wf) ? wf.filter((f) => f.type === 'file').map((f) => f.name) : [];
      entry.configs = {};
      for (const f of CONFIG_FILES) {
        const text = await fileText(entry.repo, f);
        if (text !== null) entry.configs[f] = clip(text, MAX_CONFIG);
      }
    } catch {
      // Left without the context.
    }
  }

  // The candidates already open here, so the same pattern lands on the same issue, and the ones
  // closed as not planned, which must not come back. A failure leaves the lists empty: the list of
  // findings does not depend on them.
  if (GH_REPO) {
    try {
      const open = await all(`repos/${GH_REPO}/issues?labels=ルール候補&state=open&per_page=100`);
      const closed = await all(`repos/${GH_REPO}/issues?labels=ルール候補&state=closed&per_page=100`);
      for (const issue of [...open, ...closed]) {
        if (issue.pull_request) continue;
        const key = issue.body?.match(CANDIDATE_MARKER)?.[1];
        if (!key) continue;
        const entry = { key, number: issue.number, title: issue.title };
        if (issue.state === 'open') result.openCandidates.push(entry);
        else if (issue.state_reason === 'not_planned') result.declinedCandidates.push(entry);
      }
    } catch {
      console.error('issue「ルール候補」を読めなかった(候補の重なりは見ずに続ける)');
    }
  }

  writeFileSync(out, JSON.stringify(result, null, 2));
  // Counts only: the items themselves may come from private repositories.
  console.log(
    `${repos.length} 個のリポジトリのうち ${result.repos.length} 個から、${since} 以降の指摘を ${result.items.length} 件集めた(読めなかったもの ${result.failed} 個)`,
  );
  if (GITHUB_OUTPUT) appendFileSync(GITHUB_OUTPUT, `count=${result.items.length}\n`);
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) await main();
