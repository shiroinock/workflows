# 自分の GitHub リポジトリに共通の設定(ベースライン)を入れる。何度実行してもよい。
#   使い方: repo-baseline              # フォークとアーカイブ、トピック no-baseline のものを除く全リポジトリ
#           repo-baseline repo1 repo2  # 指定したリポジトリだけ(トピックは見ない)
#   新しく作るときは repo-new(gh repo create のあとにこれを流す)を使う。
#
# 入れるもの:
#   - 共通のワークフロー:templates/ のうち、まだ無いもの(Renovate の設定もここ)。あるものは書き換えない。
#     ただし、テンプレートの行に付けた zizmor の ignore のコメントは、すでにある写しの同じ行にも足す
#     (scripts/zizmor-ignores.awk。テンプレートと同じ共通のジョブを呼ぶ写しだけで、書き換えた行には触らない)。足すものがあれば同じ PR に入れる。
#     dept.yml は、ルートに dept が読めるロックファイル(pnpm-lock.yaml か package-lock.json)がある
#     リポジトリにだけ入れる(無いと毎回失敗するため)。
#     空のリポジトリには最初のコミットとして入れ、中身のあるリポジトリには PR を出す。
#     その PR が開いたままなら、今の既定ブランチの上に作り直し、今のテンプレートに合わせる(中身が
#     同じなら触らない)。PR がテンプレートの置き場所のほかのファイル(.github/baseline-skip など)を
#     変えていれば、人の手が入ったものとして触らない。
#     リポジトリの .github/baseline-skip に書いたテンプレート(1行に1つ、templates/ のファイル名)と、
#     閉じた(マージしなかった)PR に入っていたファイルは、もう入れない。
#   - 退役したテンプレート(claude-code-review.yml・merge-reservation.yml)の呼び出しの写し:.github/workflows に
#     あり、中身が、退役した共通のジョブ(claude-review.yml・merge-reservation.yml)を呼ぶだけのものは、
#     消す PR にする(同じ PR に入れる。ファイルを足すのと同じ手順で、開いたままなら作り直す)。
#     ほかのジョブや steps を持つファイル、.github/baseline-skip に書いたもの、消す PR を閉じたあとのものは消さない。
#   - シークレット CLAUDE_CODE_OAUTH_TOKEN:無ければ 1Password から入れる(op が使えるときだけ)。
#   - マージ方法はマージコミットのみ(スカッシュとリベースは無効)
#   - 自動マージを許可、マージ後にブランチを自動削除、「Update branch」ボタンを出す
#   - シークレットスキャンと push protection(使えないプランでは飛ばす)
#   - Dependabot の脆弱性アラートをオン。自動の修正 PR はオフ(修正の PR は Renovate が出す)
#   - ルールセット「main を守る」: デフォルトブランチの削除と force push を禁止し、PR を必須にする
#     (承認は 0 人、マージコミットのみ)。同名のルールセットが既にあれば触らない。
#     空のリポジトリに最初のコミットを入れたあとで作る。
#
# 環境変数:
#   OWNER                 対象のアカウント(既定 shiroinock)
#   TEMPLATES_DIR         テンプレートの場所(nix のパッケージが、同じ版の templates/ を渡す)
#   ZIZMOR_IGNORES_AWK    scripts/zizmor-ignores.awk の場所(これも nix のパッケージが渡す)
#   CLAUDE_TOKEN_OP_REF   CLAUDE_CODE_OAUTH_TOKEN の 1Password の参照
#   BASELINE_HIDE_PRIVATE 1 なら、非公開のリポジトリの名前とエラーの中身を出さない(公開のログ向け)
#   GH_TOKEN              gh のトークン(手元では gh auth のものが使われる)。ワークフローを書くので
#                         workflow のスコープ(fine-grained なら Workflows の書き込み、シークレットを
#                         確かめるのに Secrets の読み取り)が要る
#
# API のエラーは「無い」「空」とはみなさない。404(と空のリポジトリの 409)だけを「無い」「空」とし、
# ほかのエラーではその手順を飛ばす。失敗が1つでもあれば、最後に 1 で終わる。
set +e  # 失敗は1件ずつ報告して先へ進む
failures=0
fail() { echo "$1"; failures=$((failures + 1)); }

OWNER="${OWNER:-shiroinock}"
TEMPLATES_DIR="${TEMPLATES_DIR:?TEMPLATES_DIR が無い(nix run github:shiroinock/workflows#repo-baseline で動かす)}"
ZIZMOR_IGNORES_AWK="${ZIZMOR_IGNORES_AWK:?ZIZMOR_IGNORES_AWK が無い(nix run github:shiroinock/workflows#repo-baseline で動かす)}"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
CLAUDE_TOKEN_OP_REF="${CLAUDE_TOKEN_OP_REF:-op://AI-Shared/6kqqyn7mxdgvbx64e5gqisp74a/credential}"
RULESET_NAME="main を守る"
BRANCH="chore/common-workflows"
SKIP_TOPIC="no-baseline"
# Templates that were retired (the Claude review and the label マージ予約). They are no longer put
# into a repository; the names tell an old baseline PR's files from a person's, and a copy of one in
# a repository is deleted by a PR (retired_deletions) once nothing but the retired shared job is in it.
RETIRED_TEMPLATES=(claude-code-review.yml merge-reservation.yml)
# The comment this script leaves when it closes its own deletion PR (nothing left to delete): such a
# PR is not the repository declining, so declined() does not count its files.
CLOSED_BY_BASELINE="消す退役した呼び出しがもう無い"
# Titles of the PRs that delete retired callers: a PR with one of these is this script's own.
TITLE_DELETE="退役した共通のワークフローの呼び出しを消す"
TITLE_BOTH="共通のワークフローを入れる・退役した呼び出しを消す"
# The retired shared job (in shiroinock/workflows/.github/workflows) that a retired template called.
retired_callee() {
  case "$1" in
    claude-code-review.yml) echo claude-review.yml ;;
    merge-reservation.yml) echo merge-reservation.yml ;;
  esac
}

if [ "$#" -gt 0 ]; then
  repos=("$@")
else
  if ! list=$(gh repo list "$OWNER" --limit 1000 --json name,isFork,isArchived,repositoryTopics \
    --jq ".[] | select(.isFork|not) | select(.isArchived|not)
      | select([.repositoryTopics[]?.name] | index(\"$SKIP_TOPIC\") | not) | .name"); then
    echo "リポジトリの一覧を読めなかった(トークンを確かめる)"
    exit 1
  fi
  mapfile -t repos <<<"$list"
fi

ruleset_body=$(cat <<JSON
{
  "name": "$RULESET_NAME",
  "target": "branch",
  "enforcement": "active",
  "bypass_actors": [],
  "conditions": { "ref_name": { "include": ["~DEFAULT_BRANCH"], "exclude": [] } },
  "rules": [
    { "type": "deletion" },
    { "type": "non_fast_forward" },
    { "type": "pull_request", "parameters": {
        "required_approving_review_count": 0,
        "dismiss_stale_reviews_on_push": false,
        "require_code_owner_review": false,
        "require_last_push_approval": false,
        "required_review_thread_resolution": false,
        "allowed_merge_methods": ["merge"]
    } }
  ]
}
JSON
)

# Where each template goes in a repository.
dest_of() {
  case "$1" in
    renovate.json) echo renovate.json ;;
    *.yml) echo ".github/workflows/$1" ;;
  esac
}

# The template as it goes into this repository.
render() { # <template file> <private>
  cat "$1"
}

# 0: the API answered; 1: it answered with the given status (the "not there" case); 2: any other
# error (rate limit, 5xx, no permission), which must not be read as "not there".
probe() { # <api path> <status that means not there>
  local err
  err=$(gh api "$1" --silent 2>&1) && return 0
  case "$err" in *"HTTP $2"*) return 1 ;; esac
  return 2
}

exists() { # <repo> <path> <ref>: 0 there, 1 not there, 2 could not tell
  probe "repos/$1/contents/$2?ref=$3" 404
}

# Renovate reads any of these; one is enough.
has_renovate() { # <repo> <ref>: 0 there, 1 not there, 2 could not tell
  local f r unknown=0
  for f in renovate.json renovate.json5 .github/renovate.json .github/renovate.json5 .renovaterc .renovaterc.json; do
    exists "$1" "$f" "$2"
    r=$?
    [ "$r" = 0 ] && return 0
    [ "$r" = 2 ] && unknown=1
  done
  [ "$unknown" = 1 ] && return 2
  return 1
}

# dept reads these lockfiles at the root; without one its job fails every time.
has_dept_lockfile() { # <repo> <ref>: 0 there, 1 not there, 2 could not tell
  local f r unknown=0
  for f in pnpm-lock.yaml package-lock.json; do
    exists "$1" "$f" "$2"
    r=$?
    [ "$r" = 0 ] && return 0
    [ "$r" = 2 ] && unknown=1
  done
  [ "$unknown" = 1 ] && return 2
  return 1
}

# Templates this repository declined: listed in .github/baseline-skip on the default branch, or in
# a PR from $BRANCH that was closed without merging. One path per line. Status 2: could not tell.
declined() { # <repo> <ref>
  local text r prs
  text=$(gh api "repos/$1/contents/.github/baseline-skip?ref=$2" -H "Accept: application/vnd.github.raw" 2>&1)
  r=$?
  if [ "$r" = 0 ]; then
    sed 's/#.*//; s/[[:space:]]//g' <<<"$text" | grep . | while IFS= read -r name; do dest_of "$name"; done
  elif [[ "$text" != *"HTTP 404"* ]]; then
    return 2
  fi
  # A retired caller counts only when that PR deleted it: a PR that put it in (opened before it was
  # retired) is no reason to keep it now.
  local retired_paths t
  retired_paths=$(for t in "${RETIRED_TEMPLATES[@]}"; do printf '"%s",' "$(dest_of "$t")"; done)
  prs=$(gh pr list -R "$1" --head "$BRANCH" --state closed --limit 100 --json mergedAt,files,comments \
    --jq ".[] | select(.mergedAt == null) | select(([.comments[].body] | any(contains(\"$CLOSED_BY_BASELINE\"))) | not) | .files[] | select(.changeType == \"DELETED\" or (.path | IN(${retired_paths%,}) | not)) | .path" 2>/dev/null) || return 2
  printf '%s\n' "$prs" | grep .
  return 0
}

# Paths of the retired templates' callers to delete: the file is on the default branch, is not in
# $3 (the declined paths), and is nothing but a call of the retired shared job (every "uses:" is that
# job, at any ref, and there is no steps, run or runs-on). Anything else is a person's file and stays.
# Status 2: could not tell.
retired_deletions() { # <repo> <ref> <declined paths>
  local t dest callee r text uses
  for t in "${RETIRED_TEMPLATES[@]}"; do
    dest=$(dest_of "$t")
    callee=$(retired_callee "$t")
    grep -qxF "$dest" <<<"$3" && continue
    exists "$1" "$dest" "$2"
    r=$?
    [ "$r" = 1 ] && continue
    [ "$r" = 2 ] && return 2
    text=$(gh api "repos/$1/contents/$dest?ref=$2" -H "Accept: application/vnd.github.raw" 2>/dev/null) || return 2
    uses=$(grep -E '^[[:space:]]*uses:' <<<"$text")
    [ -n "$uses" ] || continue
    grep -qvE "^[[:space:]]*uses:[[:space:]]*shiroinock/workflows/\\.github/workflows/${callee//./\\.}@" <<<"$uses" && continue
    grep -qE '^[[:space:]]*(steps|run|runs-on):' <<<"$text" && continue
    echo "$dest"
  done
}

# Nothing is missing, but an open baseline PR may still carry only the retired templates (opened
# before they were retired): merging it would bring the retired callers in, so close it. A PR that
# holds anything else is left alone.
retired_pr_close() { # <full>
  local full=$1 pr pr_files f r keep title
  if ! pr=$(gh pr list -R "$full" --head "$BRANCH" --state open --json number,isCrossRepository \
    --jq '[.[] | select(.isCrossRepository | not)][0].number // empty' 2>/dev/null); then
    fail "   共通のワークフロー: 開いた PR を確かめられなかった(退役したテンプレートだけの PR を閉じる手順)"
    return
  fi
  [ -n "$pr" ] || return
  # A PR that deletes a file is a person's cleanup and is left alone, whatever else it holds; except
  # this script's own PR that deletes only retired callers (below), which is closed when nothing is
  # left to delete (the callers were changed, declined or already removed since).
  if ! pr_files=$(gh api --paginate "repos/$full/pulls/$pr/files" --jq '.[] | "\(.status) \(.filename)"' 2>/dev/null); then
    fail "   共通のワークフロー: PR #$pr のファイルを読めなかった(退役したテンプレートだけの PR を閉じる手順)"
    return
  fi
  [ -n "$pr_files" ] || return
  if grep -q '^removed ' <<<"$pr_files"; then
    if ! title=$(gh pr view "$pr" -R "$full" --json title --jq .title 2>/dev/null); then
      fail "   共通のワークフロー: PR #$pr のタイトルを読めなかった(消すものが無くなった PR を閉じる手順)"
      return
    fi
    [ "$title" = "$TITLE_DELETE" ] || [ "$title" = "$TITLE_BOTH" ] || return
    # Its files must be retired callers it deletes, or templates it puts in (already there now, so
    # nothing is missing); anything else in it is a person's, and the PR stays.
    local tdest
    while read -r keep f; do
      if [ "$keep" = removed ]; then
        for r in "${RETIRED_TEMPLATES[@]}"; do
          [ "$f" = "$(dest_of "$r")" ] && continue 2
        done
        return
      fi
      for tdest in "$TEMPLATES_DIR"/*; do
        [ "$f" = "$(dest_of "$(basename "$tdest")")" ] && continue 2
      done
      return
    done <<<"$pr_files"
    if gh pr close "$pr" -R "$full" --delete-branch \
      --comment "${CLOSED_BY_BASELINE}(変えた・消さないと決めた・すでに消えた)ので閉じます(repo-baseline)。" > /dev/null 2>&1; then
      echo "   共通のワークフロー: 消すものが無くなった退役した呼び出しの PR #$pr を閉じた"
    else
      fail "   共通のワークフロー: 消すものが無くなった退役した呼び出しの PR #$pr を閉じられなかった"
    fi
    return
  fi
  while read -r _ f; do
    keep=1
    for r in "${RETIRED_TEMPLATES[@]}"; do
      [ "$f" = "$(dest_of "$r")" ] && keep=0
    done
    [ "$keep" = 1 ] && return
  done <<<"$pr_files"
  if gh pr close "$pr" -R "$full" --delete-branch \
    --comment "退役した共通のワークフロー(Claude のレビューとマージ予約)だけを入れる PR なので閉じます(repo-baseline)。" > /dev/null 2>&1; then
    echo "   共通のワークフロー: 退役したテンプレートだけの PR #$pr を閉じた"
  else
    fail "   共通のワークフロー: 退役したテンプレートだけの PR #$pr を閉じられなかった"
  fi
}

workflows_step() { # <full> <private> <default branch> <empty>
  local full=$1 private=$2 default=$3 empty=$4 t dest r skip=""
  local files=() updated=() deleted=() deletions_unknown=false skipped_unknown=false
  rm -rf "$work/updated"
  if [ "$empty" = false ]; then
    if ! skip=$(declined "$full" "$default"); then
      fail "   共通のワークフロー: 断ったものを読めなかったので飛ばす"
      return
    fi
  fi
  for t in "$TEMPLATES_DIR"/*; do
    dest=$(dest_of "$(basename "$t")")
    [ -n "$dest" ] || continue
    if [ "$empty" = false ]; then
      grep -qxF "$dest" <<<"$skip" && continue
      if [ "$dest" = renovate.json ]; then
        has_renovate "$full" "$default"
      else
        exists "$full" "$dest" "$default"
      fi
      r=$?
      if [ "$r" = 0 ]; then
        # Already there: only the template's zizmor ignore comments go into it, line by line.
        [ "$dest" = renovate.json ] && continue
        if ! gh api "repos/$full/contents/$dest?ref=$default" -H "Accept: application/vnd.github.raw" > "$work/current" 2>/dev/null; then
          fail "   共通のワークフロー: $dest を読めなかったので飛ばす"
          return
        fi
        mkdir -p "$work/updated/$(dirname "$dest")"
        # Exits 0 only when it added a comment; a copy of another origin is left alone.
        awk -f "$ZIZMOR_IGNORES_AWK" "$t" "$work/current" > "$work/updated/$dest" && updated+=("$dest")
        continue
      fi
      if [ "$r" = 2 ]; then
        fail "   共通のワークフロー: $dest があるか確かめられなかったので飛ばす"
        return
      fi
    fi
    # dept.yml only where dept has a lockfile to read. Checked last, when it would go in; an empty
    # repository has none yet, and a later run puts it in once there is one. If this cannot be told,
    # leave dept.yml out this time rather than hold back the other templates.
    if [ "$(basename "$t")" = dept.yml ]; then
      [ "$empty" = true ] && continue
      has_dept_lockfile "$full" "$default"
      r=$?
      [ "$r" = 1 ] && continue
      if [ "$r" = 2 ]; then
        skipped_unknown=true
        fail "   共通のワークフロー: dept が読めるロックファイルがあるか確かめられなかったので、dept.yml は飛ばす"
        continue
      fi
    fi
    files+=("$t")
  done
  # Callers of the retired shared jobs go out by the same PR (not in an empty repository). If this
  # cannot be told, leave the deletions out this time rather than hold back the rest.
  if [ "$empty" = false ]; then
    local del
    if del=$(retired_deletions "$full" "$default" "$skip"); then
      mapfile -t deleted < <(grep . <<<"$del")
    else
      deletions_unknown=true
      skipped_unknown=true
      fail "   共通のワークフロー: 退役した呼び出しの写しがあるか確かめられなかったので、削除は飛ばす"
    fi
  fi
  if [ "${#files[@]}" -eq 0 ] && [ "${#updated[@]}" -eq 0 ] && [ "${#deleted[@]}" -eq 0 ]; then
    if [ "$empty" = false ]; then
      # Not when something was skipped for want of an answer: the PR may still carry what was skipped.
      [ "$skipped_unknown" = true ] || retired_pr_close "$full"
    fi
    [ "$skipped_unknown" = true ] || echo "   共通のワークフロー: そろっている"
    return
  fi
  local names
  names=$({
    for t in "${files[@]}"; do basename "$t"; done
    for dest in "${updated[@]}"; do echo "$(basename "$dest") の zizmor のコメント"; done
    for dest in "${deleted[@]}"; do echo "$(basename "$dest") の削除"; done
  } | paste -sd, -)

  if [ "$empty" = true ]; then
    # An empty repository has no branch to open a PR against, and the Git data API refuses it;
    # the contents API makes the first commit on the default branch.
    local ok=0
    for t in "${files[@]}"; do
      dest=$(dest_of "$(basename "$t")")
      render "$t" "$private" | base64 -w0 | jq -Rs --arg m "共通の設定を入れる: $dest" '{message: $m, content: .}' |
        gh api -X PUT "repos/$full/contents/$dest" --input - --silent 2>/dev/null || ok=1
    done
    if [ "$ok" = 0 ]; then
      echo "   共通のワークフロー: 空のリポジトリに最初のコミットとして入れた($names)"
    else
      fail "   共通のワークフロー: 一部を入れられなかった($names)"
    fi
    return
  fi

  local pr
  # An error here must not read as "no PR": the branch is deleted below, which would close an
  # open PR, and declined() would then take its files as declined for good.
  if ! pr=$(gh pr list -R "$full" --head "$BRANCH" --state open --json number --jq '.[0].number // empty' 2>/dev/null); then
    fail "   共通のワークフロー: 開いた PR を確かめられなかったので飛ばす"
    return
  fi
  # What the branch should hold: every missing template and every copy with comments to add.
  rm -rf "$work/want"
  for t in "${files[@]}"; do
    dest=$(dest_of "$(basename "$t")")
    mkdir -p "$work/want/$(dirname "$dest")"
    render "$t" "$private" > "$work/want/$dest"
  done
  for dest in "${updated[@]}"; do
    mkdir -p "$work/want/$(dirname "$dest")"
    cp "$work/updated/$dest" "$work/want/$dest"
  done
  local wanted
  wanted=$({
    for t in "${files[@]}"; do dest_of "$(basename "$t")"; done
    printf '%s\n' "${updated[@]}"
  } | grep . | sort -u)
  # Everything the branch changes: what it puts in, and what it deletes.
  local wanted_all
  wanted_all=$({ printf '%s\n' "$wanted"; printf '%s\n' "${deleted[@]}"; } | grep . | sort -u)

  if [ -n "$pr" ]; then
    # The open PR is made again on the current default branch, so it carries what the templates are
    # now (the zizmor comments, say) and runs the checks the branch asks for now. Not when it
    # changes a file outside the templates' places (a .github/baseline-skip a person wrote), and not
    # when it already holds the same.
    local pr_files all_dests removed
    if ! pr_files=$(gh api --paginate "repos/$full/pulls/$pr/files" --jq '.[].filename' 2>/dev/null); then
      fail "   共通のワークフロー: PR #$pr のファイルを読めなかったので飛ばす"
      return
    fi
    # A PR that deletes a file other than a retired caller (a person's cleanup) is left as it is. One
    # that deletes only retired callers is this script's own, and is made again below.
    if ! removed=$(gh api --paginate "repos/$full/pulls/$pr/files" --jq '.[] | select(.status == "removed") | .filename' 2>/dev/null); then
      fail "   共通のワークフロー: PR #$pr のファイルを読めなかったので飛ばす"
      return
    fi
    # What it deletes must be what this run would delete, or (when it is this script's own PR by its
    # title) any retired caller: one that no longer qualifies is dropped when the PR is made again.
    local own_set
    own_set=$(printf '%s\n' "${deleted[@]}")
    if [ -n "$removed" ]; then
      local pr_title
      if ! pr_title=$(gh pr view "$pr" -R "$full" --json title --jq .title 2>/dev/null); then
        fail "   共通のワークフロー: PR #$pr のタイトルを読めなかったので飛ばす"
        return
      fi
      if [ "$pr_title" = "$TITLE_DELETE" ] || [ "$pr_title" = "$TITLE_BOTH" ]; then
        own_set=$(for t in "${RETIRED_TEMPLATES[@]}"; do dest_of "$t"; done)
      fi
    fi
    if [ -n "$removed" ] && [ -n "$(comm -23 <(sort <<<"$removed") <(grep . <<<"$own_set" | sort))" ]; then
      echo "   共通のワークフロー: 足りない($names)。PR #$pr はファイルを消しているので、触らない"
      return
    fi
    # Its own deletions cannot be told from a person's while the callers could not be listed.
    if [ -n "$removed" ] && [ "$deletions_unknown" = true ]; then
      echo "   共通のワークフロー: 足りない($names)。PR #$pr はファイルを消していて、退役した呼び出しを確かめられなかったので、触らない"
      return
    fi
    pr_files=$(sort <<<"$pr_files")
    # The retired templates count as the templates' places too, so that a PR opened before they were
    # retired is made again without them instead of being left as "a person's work".
    all_dests=$({
      for t in "$TEMPLATES_DIR"/*; do dest_of "$(basename "$t")"; done
      for t in "${RETIRED_TEMPLATES[@]}"; do dest_of "$t"; done
    } | sort)
    if [ -n "$(comm -23 <(grep . <<<"$pr_files") <(grep . <<<"$all_dests"))" ]; then
      echo "   共通のワークフロー: 足りない($names)。PR #$pr はテンプレートのほかのファイルも変えているので、触らない"
      return
    fi
    if [ "$pr_files" = "$wanted_all" ]; then
      local same=true
      while IFS= read -r dest; do
        [ -n "$dest" ] || continue
        if ! gh api "repos/$full/contents/$dest?ref=$BRANCH" -H "Accept: application/vnd.github.raw" > "$work/branch" 2>/dev/null ||
          ! cmp -s "$work/branch" "$work/want/$dest"; then
          same=false
          break
        fi
      done <<<"$wanted"
      # A deletion is the same when the file is gone from the branch (404; any other error is "differs").
      for dest in "${deleted[@]}"; do
        exists "$full" "$dest" "$BRANCH"
        [ "$?" = 1 ] || same=false
      done
      if [ "$same" = true ]; then
        echo "   共通のワークフロー: 足りない($names)。PR #$pr がもうある"
        return
      fi
    fi
  fi

  # One commit with every file, on the current default branch.
  local base base_tree tree commit entries
  if ! base=$(gh api "repos/$full/git/ref/heads/$default" --jq .object.sha 2>/dev/null) ||
    ! base_tree=$(gh api "repos/$full/git/commits/$base" --jq .tree.sha 2>/dev/null); then
    fail "   共通のワークフロー: 既定ブランチを読めなかった"
    return
  fi
  entries=$({
    while IFS= read -r dest; do
      [ -n "$dest" ] || continue
      jq -Rs --arg p "$dest" '{path: $p, mode: "100644", type: "blob", content: .}' < "$work/want/$dest"
    done <<<"$wanted"
    # A null sha deletes the path from base_tree.
    for dest in "${deleted[@]}"; do
      jq -n --arg p "$dest" '{path: $p, mode: "100644", type: "blob", sha: null}'
    done
  } | jq -s .)
  if ! tree=$(jq -n --arg b "$base_tree" --argjson e "$entries" '{base_tree: $b, tree: $e}' |
      gh api "repos/$full/git/trees" --input - --jq .sha 2>/dev/null) ||
    ! commit=$(jq -n --arg t "$tree" --arg p "$base" --arg m "共通のワークフローを合わせる" '{message: $m, tree: $t, parents: [$p]}' |
      gh api "repos/$full/git/commits" --input - --jq .sha 2>/dev/null); then
    fail "   共通のワークフロー: コミットを作れなかった(トークンに Workflows の書き込みがあるか)"
    return
  fi
  if [ -n "$pr" ]; then
    # Moving the branch keeps the PR open; deleting it would close the PR.
    if ! gh api -X PATCH "repos/$full/git/refs/heads/$BRANCH" -f sha="$commit" -F force=true --silent 2>/dev/null; then
      fail "   共通のワークフロー: PR #$pr のブランチを動かせなかった"
      return
    fi
  else
    gh api -X DELETE "repos/$full/git/refs/heads/$BRANCH" --silent 2>/dev/null
    if ! gh api "repos/$full/git/refs" -f ref="refs/heads/$BRANCH" -f sha="$commit" --silent 2>/dev/null; then
      fail "   共通のワークフロー: ブランチを作れなかった"
      return
    fi
  fi
  local title="共通のワークフローを入れる"
  if [ "${#deleted[@]}" -gt 0 ]; then
    if [ "${#files[@]}" -eq 0 ] && [ "${#updated[@]}" -eq 0 ]; then
      title=$TITLE_DELETE
    else
      title=$TITLE_BOTH
    fi
  fi
  local body dept_note=""
  for t in "${files[@]}"; do
    [ "$(basename "$t")" = dept.yml ] || continue
    dept_note="
- \`dept.yml\` は、依存の遅れのバッジとレポートを \`dept-badge\` ブランチに置きます。README には次の行を足します(非公開のリポジトリでも、読める人には表示されます)。

  \`\`\`markdown
  [![dept](https://github.com/$full/raw/dept-badge/dept.svg)](https://github.com/$full/blob/dept-badge/dept.md)
  \`\`\`"
  done
  local added_list="" updated_list="" deleted_list=""
  [ "${#files[@]}" -gt 0 ] && added_list="
入れるもの:

$(for t in "${files[@]}"; do echo "- \`$(dest_of "$(basename "$t")")\`"; done)
"
  [ "${#updated[@]}" -gt 0 ] && updated_list="
すでにあるもののうち、テンプレートで zizmor の指摘を理由付きで抑えた行と同じ行に、そのコメントを足すもの(ほかの行は変えていません):

$(for dest in "${updated[@]}"; do echo "- \`$dest\`"; done)
"
  [ "${#deleted[@]}" -gt 0 ] && deleted_list="
消すもの(退役した共通のジョブ ― Claude のレビューとラベル「マージ予約」 ― を呼ぶだけの写しで、いまは何もしません):

$(for dest in "${deleted[@]}"; do echo "- \`$dest\`"; done)

マージする前に、ルールセットの必須の検査に \`review / verdict\` が残っていないことを確かめてください(残っていると、この PR 自体がその検査を待ち続けます)。\`gh workflow disable\` で止めてあるものも、ファイルは消してかまいません。
"
  body="shiroinock/workflows の \`templates/\` に合わせます(\`repo-baseline\` が出した PR です)。
$added_list$updated_list$deleted_list
- すでにあるファイルは、上の zizmor のコメントと、消すもののほかは書き換えていません。
- \`.github/workflows\` を変える PR なので、手で見てマージします。
- 開いている間は、見回りがこの PR を今の既定ブランチと今のテンプレートに合わせて作り直します(中身が同じなら触りません)。このブランチでテンプレートの写しを書き換えても、作り直すと戻ります。
- 入れたくないものは、このブランチで消し、そのファイル名(\`templates/\` での名前、例 \`claude-fix-ci.yml\`)を \`.github/baseline-skip\` に1行ずつ書いてからマージします。書かないと、次の見回りでまた入れる PR が出ます。
- 消すだけの PR で、消さずに残したいファイルは、そのファイル名(\`claude-code-review.yml\`・\`merge-reservation.yml\`)を \`.github/baseline-skip\` に書くか、この PR を閉じます(閉じると、消された退役した呼び出しはもう消す PR に入りません)。
- この PR を閉じる(マージしない)と、ここにあるファイルはもう入れません。あとから共通に足されたテンプレートは、また PR で出ます。
- このリポジトリに共通の設定を一切入れたくないときは、トピック \`$SKIP_TOPIC\` を付けます。$dept_note"
  if [ -n "$pr" ]; then
    if gh pr edit "$pr" -R "$full" --title "$title" --body "$body" > /dev/null 2>&1; then
      echo "   共通のワークフロー: PR #$pr を今のテンプレートに合わせて作り直した($names)"
    else
      fail "   共通のワークフロー: PR #$pr のブランチは作り直したが、本文を直せなかった"
    fi
  elif pr=$(gh pr create -R "$full" --head "$BRANCH" --base "$default" \
      --title "$title" --body "$body" 2>/dev/null); then
    echo "   共通のワークフロー: PR を出した($names): $(show_url "$pr")"
  else
    fail "   共通のワークフロー: PR を出せなかった"
  fi
}

secret_step() { # <full>
  local full=$1 value names
  if ! names=$(gh secret list -R "$full" --json name --jq '.[].name' 2>/dev/null); then
    fail "   シークレット: あるか確かめられなかった(トークンに Secrets の読み取りがあるか)"
    return
  fi
  if grep -qx CLAUDE_CODE_OAUTH_TOKEN <<<"$names"; then
    echo "   シークレット: CLAUDE_CODE_OAUTH_TOKEN はある"
    return
  fi
  if ! command -v op > /dev/null; then
    echo "   シークレット: CLAUDE_CODE_OAUTH_TOKEN が無い(op が無いので入れていない)"
    return
  fi
  if ! value=$(op read "$CLAUDE_TOKEN_OP_REF" 2>/dev/null) || [ -z "$value" ]; then
    echo "   シークレット: CLAUDE_CODE_OAUTH_TOKEN が無い(1Password から読めなかった: CLAUDE_TOKEN_OP_REF を確かめる)"
    return
  fi
  if printf '%s' "$value" | gh secret set CLAUDE_CODE_OAUTH_TOKEN -R "$full" > /dev/null 2>&1; then
    echo "   シークレット: CLAUDE_CODE_OAUTH_TOKEN を入れた"
  else
    fail "   シークレット: CLAUDE_CODE_OAUTH_TOKEN を入れられなかった"
  fi
  value=""
}

hide=false
show_url() { if [ "$hide" = true ]; then echo "(非公開)"; else echo "$1"; fi; }
detail() { if [ "$hide" = true ]; then echo "(非公開)"; else printf '%s' "$1" | tail -1; fi; }

for repo in "${repos[@]}"; do
  full="$OWNER/$repo"
  if ! info=$(gh api "repos/$full" --jq '{private, default_branch, archived, fork}' 2>/dev/null); then
    # Whether it is private is unknown here; in a public log, name nothing.
    if [ "${BASELINE_HIDE_PRIVATE:-}" = 1 ]; then printf '== (読めなかったリポジトリ)\n'; else printf '== %s\n' "$full"; fi
    fail "   読めなかった"
    continue
  fi
  private=$(jq -r .private <<<"$info")
  default=$(jq -r .default_branch <<<"$info")
  hide=false
  [ "${BASELINE_HIDE_PRIVATE:-}" = 1 ] && [ "$private" = true ] && hide=true
  if [ "$hide" = true ]; then printf '== (非公開のリポジトリ)\n'; else printf '== %s\n' "$full"; fi

  # Only 409 (Git Repository is empty) means empty; any other error skips the repository, so a
  # repository with commits never gets templates pushed straight to its default branch.
  probe "repos/$full/commits?per_page=1" 409
  case $? in
    0) empty=false ;;
    1) empty=true ;;
    *)
      fail "   中身があるか確かめられなかったので飛ばす"
      continue
      ;;
  esac

  workflows_step "$full" "$private" "$default" "$empty"
  secret_step "$full"

  if gh api -X PATCH "repos/$full" --silent \
      -F allow_merge_commit=true -F allow_squash_merge=false -F allow_rebase_merge=false \
      -F allow_auto_merge=true -F delete_branch_on_merge=true -F allow_update_branch=true 2>/dev/null; then
    echo "   マージ設定: OK"
  else
    fail "   マージ設定: 失敗"
  fi

  if gh api -X PATCH "repos/$full" --silent --input - 2>/dev/null <<'JSON'
{ "security_and_analysis": {
    "secret_scanning": { "status": "enabled" },
    "secret_scanning_push_protection": { "status": "enabled" } } }
JSON
  then
    ss=$(gh api "repos/$full" --jq '.security_and_analysis.secret_scanning.status // "unavailable"')
    echo "   シークレットスキャン: $ss"
  else
    echo "   シークレットスキャン: このプランでは使えない"
  fi

  if gh api -X PUT "repos/$full/vulnerability-alerts" --silent 2>/dev/null; then
    gh api -X DELETE "repos/$full/automated-security-fixes" --silent 2>/dev/null
    echo "   Dependabot アラート: オン(自動の修正 PR はオフ)"
  else
    fail "   Dependabot アラート: 失敗"
  fi

  # A failed listing is not "none": creating then could make a second ruleset of the same name.
  if ! existing=$(gh api "repos/$full/rulesets" --jq ".[] | select(.name==\"$RULESET_NAME\") | .id" 2>&1); then
    fail "   ルールセット: 一覧を読めなかったので触らない — $(detail "$existing")"
  elif [ -n "$existing" ]; then
    echo "   ルールセット: 既にある(id $existing)ので触らない"
  elif out=$(gh api -X POST "repos/$full/rulesets" --input - <<<"$ruleset_body" 2>&1); then
    echo "   ルールセット: 作成"
  else
    fail "   ルールセット: 失敗 — $(detail "$out")"
  fi
done

if [ "$failures" -gt 0 ]; then
  echo "失敗が $failures 件あった(上を見る)"
  exit 1
fi
