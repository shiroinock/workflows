// node --test scripts/
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { mkdtempSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test } from 'node:test';
import { around, parseNits, parsePermalink } from './harvest-findings.mjs';
import { group, keyOf, summarize } from './harvest-summary.mjs';

const OLD = `<!-- claude-review-nits pr=24 -->
#24 dept で依存の遅れのバッジを作る dept.yml を足す(9e6e34a のレビュー)

- [ ] [\`README.md:17\`](https://github.com/o/r/blob/9e6e34a/README.md#L17) 注記をそろえる。
- [x] [\`a.ts:1\`](https://github.com/o/r/blob/9e6e34a/a.ts#L1) 直した指摘`;

const NEW = `#285 使わなくなった workflow を消す(e6a302b のレビュー)
- [ ] [\`.claude/skills/pr-watch/SKILL.md:115\`](https://github.com/o/nv/blob/e6a302b/.claude/skills/pr-watch/SKILL.md#L115) 記述が古い。範囲外なので見送り`;

test('parseNits reads the old and the new comment, and marks the ticked ones', () => {
  const old = parseNits(OLD);
  assert.deepEqual(
    old.map((n) => [n.pr, n.checked, n.where]),
    [
      [24, false, 'README.md:17'],
      [24, true, 'a.ts:1'],
    ],
  );
  const neu = parseNits(NEW);
  assert.equal(neu.length, 1);
  assert.equal(neu[0].pr, 285);
  assert.equal(neu[0].text, '記述が古い。範囲外なので見送り');
});

test('parseNits skips a comment with no findings and lines that are not links', () => {
  assert.deepEqual(parseNits('#1 x(abc1234 のレビュー)\n最新のレビューでは、小さい指摘はありません。'), []);
  assert.deepEqual(parseNits('- [ ] 普通のチェックボックス'), []);
});

test('keyOf leaves the sentence that only says why it was set aside out', () => {
  assert.equal(keyOf('記述が古い。範囲外なので見送り'), keyOf('記述が古い。コメントだけなので見送り'));
  assert.notEqual(keyOf('記述が古い。'), keyOf('記述が新しい。'));
});

test('group merges the same finding and puts the most seen first', () => {
  const it = (text, repo) => ({ text, repo });
  const g = group([it('A。見送り', 'x'), it('B', 'y'), it('A。別の理由で見送り', 'z')]);
  assert.deepEqual(
    g.map((x) => x.length),
    [2, 1],
  );
});

test('summarize counts a private finding but prints none of it', () => {
  const body = summarize(
    {
      since: '2026-01-01T00:00:00.000Z',
      sinceDays: 14,
      items: [
        { repo: 'o/pub', private: false, pr: 1, where: 'a.ts:1', url: 'https://github.com/o/pub/blob/s/a.ts#L1', commentUrl: 'https://github.com/o/pub/issues/2#c', text: '公開の指摘 @someone <!-- x -->' },
        { repo: 'o/secret', private: true, pr: 2, where: 'b.ts:2', url: 'https://github.com/o/secret/blob/s/b.ts#L2', commentUrl: 'https://github.com/o/secret/issues/3#c', text: '秘密の指摘' },
      ],
    },
    { today: '2026-01-15', runUrl: 'https://github.com/o/w/actions/runs/1' },
  );
  assert.match(body, /2 件/);
  assert.match(body, /非公開のリポジトリの 1 件/);
  assert.doesNotMatch(body, /secret|秘密/);
  assert.doesNotMatch(body, /@someone|<!-- x/);
  assert.match(body, /^<!-- harvest-summary -->/);
});

test('summarize writes a number as a full-width ＃ (no link to an issue here) and says how many repositories were unreadable', () => {
  const body = summarize(
    {
      since: '2026-01-01T00:00:00.000Z',
      sinceDays: 14,
      failed: 2,
      items: [{ repo: 'o/pub', private: false, pr: 1, where: 'a.ts:1', url: 'https://github.com/o/pub/blob/s/a.ts#L1', commentUrl: 'https://github.com/o/pub/issues/2#c', text: '#12 を直す' }],
    },
    { today: '2026-01-15' },
  );
  assert.match(body, /＃12 を直す/);
  assert.doesNotMatch(body, /- #12/);
  assert.match(body, /2 個のリポジトリは読めなかった/);
});

test('parsePermalink reads the commit, path and line a link names', () => {
  assert.deepEqual(parsePermalink('https://github.com/o/r/blob/9e6e34a/a%20b/c.ts#L17'), { repo: 'o/r', sha: '9e6e34a', path: 'a b/c.ts', line: 17 });
  assert.deepEqual(parsePermalink('https://github.com/o/r/blob/9e6e34a/README.md'), { repo: 'o/r', sha: '9e6e34a', path: 'README.md', line: null });
  assert.equal(parsePermalink('https://github.com/o/r/issues/3'), null);
});

test('around numbers the lines near the one named, and gives null outside the file', () => {
  const text = Array.from({ length: 30 }, (_, i) => `l${i + 1}`).join('\n');
  const out = around(text, 10, 2);
  assert.equal(out, '8: l8\n9: l9\n10: l10\n11: l11\n12: l12');
  assert.equal(around(text, 99), null);
  assert.equal(around(text, null), null);
});

// scripts/clean-result.jq: what leaves the sort job may hold nothing of a private repository.
function clean(findings, result) {
  const dir = mkdtempSync(join(tmpdir(), 'clean-'));
  writeFileSync(join(dir, 'f.json'), JSON.stringify(findings));
  const r = spawnSync('jq', ['-c', '--slurpfile', 'f', join(dir, 'f.json'), '-f', new URL('./clean-result.jq', import.meta.url).pathname], {
    input: JSON.stringify(result),
    encoding: 'utf8',
  });
  assert.equal(r.status, 0, r.stderr);
  return JSON.parse(r.stdout);
}

const FINDINGS = {
  publicNames: ['o/pub', 'o/other-public'],
  privateNames: ['o/Secret', 'o/quiet-one'],
  items: [
    { repo: 'o/pub', private: false, url: 'https://github.com/o/pub/blob/abc1234/a.ts#L1' },
    { repo: 'o/hidden2', private: true, url: 'https://github.com/o/hidden2/blob/abc1234/b.ts#L2' },
  ],
};
const cand = (over) => ({
  key: 'k', title: 't', reason: 'r', rule: 'x', tool: 'biome', repos: ['o/pub'],
  evidence: [{ url: 'https://github.com/o/pub/blob/abc1234/a.ts#L1', summary: 's1' }],
  ...over,
});

test('clean-result blanks private names (any case, found or not read), and keeps only the candidates', () => {
  const out = clean(FINDINGS, {
    summary: 'o/Secret is noisy',
    candidates: [cand({ title: 'fix in o/secret, Quiet-One and o/hidden2 and hidden2', reason: 'seen in secret' })],
  });
  const text = JSON.stringify(out);
  for (const n of ['secret', 'quiet-one', 'hidden2']) assert.ok(!text.toLowerCase().includes(n), n);
  assert.ok(!('summary' in out));
  assert.equal(out.candidates[0].title, 'fix in ＊, ＊ and ＊ and ＊');
});

test('clean-result drops private evidence, counts private and unknown repos, keeps a public one without findings', () => {
  const out = clean(FINDINGS, {
    candidates: [
      cand({
        repos: ['o/pub', 'o/other-public', 'o/Secret', 'o/unknown'],
        evidence: [
          { url: 'https://github.com/o/pub/blob/abc1234/a.ts#L1', summary: 's1' },
          { url: 'https://github.com/o/hidden2/blob/abc1234/b.ts#L2', summary: 'private text' },
        ],
      }),
    ],
  });
  const c = out.candidates[0];
  assert.deepEqual(c.repos, ['o/pub', 'o/other-public']);
  assert.equal(c.privateRepos, 2);
  assert.deepEqual(c.evidence[1], { url: '', private: true, summary: '' });
  assert.equal(c.evidence[0].private, false);
});

test('clean-result holds back a candidate whose evidence is all private', () => {
  const out = clean(FINDINGS, {
    candidates: [
      cand({ evidence: [{ url: 'https://github.com/o/hidden2/blob/abc1234/b.ts#L2', summary: 'p' }] }),
      cand({ key: 'k2' }),
    ],
  });
  assert.deepEqual(out.candidates.map((c) => c.key), ['k2']);
  assert.equal(out.heldBack, 1);
});
