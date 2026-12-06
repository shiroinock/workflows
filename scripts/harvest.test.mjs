// node --test scripts/
import assert from 'node:assert/strict';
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
  assert.deepEqual(parsePermalink('https://github.com/o/r/blob/9e6e34a/a%20b/c.ts#L17'), { sha: '9e6e34a', path: 'a b/c.ts', line: 17 });
  assert.deepEqual(parsePermalink('https://github.com/o/r/blob/9e6e34a/README.md'), { sha: '9e6e34a', path: 'README.md', line: null });
  assert.equal(parsePermalink('https://github.com/o/r/issues/3'), null);
});

test('around numbers the lines near the one named, and gives null outside the file', () => {
  const text = Array.from({ length: 30 }, (_, i) => `l${i + 1}`).join('\n');
  const out = around(text, 10, 2);
  assert.equal(out, '8: l8\n9: l9\n10: l10\n11: l11\n12: l12');
  assert.equal(around(text, 99), null);
  assert.equal(around(text, null), null);
});
