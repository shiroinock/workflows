// Collects the minor findings that were set aside ("nits") in the owner's repositories, for
// rule-harvest.yml to sum up. Reads only; writes one JSON file.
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
//
// The output holds text from private repositories too. It stays on the runner: never upload it as
// an artifact or print it to the log, since this repository is public.

import { writeFileSync, appendFileSync } from 'node:fs';
import { pathToFileURL } from 'node:url';

const NIT_LINE = /^- \[( |x|X)\] \[`?([^\]`]+?)`?\]\((https:\/\/github\.com\/[^)\s]+)\)\s*(.*)$/;
const OLD_MARKER = /^<!-- claude-review-nits pr=(\d+) -->/;
const PR_HEADING = /^#(\d+) /m;
const MAX_TEXT = 2000;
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

async function main() {
  const out = process.argv[2];
  const { GH_TOKEN, OWNER, GITHUB_OUTPUT } = process.env;
  if (!out || !GH_TOKEN || !OWNER) {
    console.error('usage: GH_TOKEN=… OWNER=… node scripts/harvest-findings.mjs <out.json>');
    process.exit(2);
  }
  const days = Number(process.env.SINCE_DAYS);
  const sinceDays = days > 0 ? days : 14;
  const since = new Date(Date.now() - sinceDays * 24 * 60 * 60 * 1000).toISOString();
  const authors = new Set([OWNER, 'github-actions[bot]']);

  async function api(path) {
    const res = await fetch(path.startsWith('https://') ? path : `https://api.github.com/${path}`, {
      headers: {
        Authorization: `Bearer ${GH_TOKEN}`,
        Accept: 'application/vnd.github+json',
        'X-GitHub-Api-Version': '2022-11-28',
      },
    });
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
  repos = repos.filter((r) => r.owner.login === OWNER && !r.archived && !r.fork);

  const result = { since, sinceDays, repos: [], items: [], failed: 0 };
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
      if (read) result.repos.push({ repo, private: r.private });
    } catch (e) {
      result.failed += 1;
      console.error(r.private ? '非公開のリポジトリの1つを読めなかった' : `${repo} を読めなかった: ${String(e.message).split('\n')[0].slice(0, 200)}`);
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
