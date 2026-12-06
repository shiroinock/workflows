// Sums up what harvest-findings.mjs collected into one Markdown list for an issue.
//
//   node scripts/harvest-summary.mjs <findings.json> <out.md> [<run url>]
//
// The same finding set aside twice (the same words in different PRs or repositories) is one entry
// that lists where it was seen; what is the same is told by the text with the reason for setting it
// aside left out, so only identical findings merge (picking out similar ones is a later step).
//
// This repository is public: a finding from a private repository is not printed, not even its
// repository name or link; it is only counted.

import { readFileSync, writeFileSync } from 'node:fs';

const MAX_BODY = 60000; // an issue body holds 65536 characters

// Text safe to put in a public issue: no mention, no HTML comment, one line.
const clean = (s) => s.replace(/@/g, '＠').replace(/<!--/g, '&lt;!--').replace(/[\r\n]+/g, ' ');

// What identifies a finding: its words, without the sentences that only say why it was set aside.
export function keyOf(text) {
  return text
    .split('。')
    .filter((s) => !s.includes('見送'))
    .join('。')
    .replace(/\s+/g, ' ')
    .trim()
    .toLowerCase();
}

// Groups the items by keyOf, most seen first. An item whose text is only the reason (key '') keeps
// its own group.
export function group(items) {
  const groups = new Map();
  items.forEach((it, i) => {
    const key = keyOf(it.text) || `\u0000${i}`;
    if (!groups.has(key)) groups.set(key, []);
    groups.get(key).push(it);
  });
  return [...groups.values()].sort((a, b) => b.length - a.length);
}

export function summarize({ since, sinceDays, items }, { today, runUrl }) {
  const lines = [
    '<!-- harvest-summary -->',
    `${today} の収集です。\`${since.slice(0, 10)}\` 以降(${sinceDays} 日)に、各リポジトリの issue「あとで直す」のコメントに書かれた、直していない指摘(\`- [ ]\`)を集めました。毎週月曜に、この本文を書き直します。`,
    '',
    '同じ言葉の指摘は1つにまとめています(見送りの理由の文は比べません)。似ているだけのものは、まとめていません。',
    '',
  ];
  if (items.length === 0) {
    lines.push('この期間に、直していない指摘はありませんでした。');
  } else {
    const hidden = items.filter((it) => it.private).length;
    const shown = items.filter((it) => !it.private);
    lines.push(`直していない指摘は ${items.length} 件です(非公開のリポジトリの ${hidden} 件は、中身も場所も書きません)。`, '');
    for (const g of group(shown)) {
      const text = clean(g[0].text);
      lines.push(`- ${g.length > 1 ? `**${g.length} 回** ` : ''}${text}`);
      for (const it of g) {
        const pr = it.pr ? `#${it.pr}` : '?';
        lines.push(`  - [${it.repo}${pr}: \`${clean(it.where)}\`](${it.url})(コメント: ${it.commentUrl})`);
      }
    }
  }
  if (runUrl) lines.push('', `[この集計を作った実行](${runUrl})`);
  let body = lines.join('\n');
  if (body.length > MAX_BODY) body = `${body.slice(0, MAX_BODY)}\n\n(長いので、ここで切りました)`;
  return body;
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const [input, out, runUrl] = process.argv.slice(2);
  if (!input || !out) {
    console.error('usage: node scripts/harvest-summary.mjs <findings.json> <out.md> [<run url>]');
    process.exit(2);
  }
  const data = JSON.parse(readFileSync(input, 'utf8'));
  writeFileSync(out, summarize(data, { today: new Date().toISOString().slice(0, 10), runUrl }));
}
