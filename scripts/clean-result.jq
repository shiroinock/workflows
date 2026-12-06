# Makes what Claude returned safe for a public issue. Run by rule-harvest.yml (the sort job) as
#   jq -c --slurpfile f harvest/findings.json -f scripts/clean-result.jq <Claude's structured output>
# and tested by harvest.test.mjs. Output: {candidates, heldBack}.
#
#  - Only the candidates are kept (nothing else Claude wrote leaves the job).
#  - Every string has the names of the owner's private repositories blanked (the full name, case
#    does not matter, and the short name when it has 4 letters or more), including the ones from
#    findings that were read before a repository failed, and the ones a setting file may name.
#  - An evidence entry that is not a finding of a public repository loses its url and its text.
#  - Repositories that are not known public ones are only counted (`privateRepos`).
#  - A candidate whose evidence is all private is held back (counted in `heldBack`, not written):
#    its title and rule may come from private code.

($f[0].items | map(select(.private | not) | .url)) as $public_urls
| ($f[0].publicNames // []) as $public_repos
| ([($f[0].privateNames // [])[], ($f[0].items[] | select(.private) | .repo)] | unique) as $private_full
| ([$private_full[] | ., (split("/")[1] | select(length >= 4))] | unique | sort_by(-length)) as $secret
| def esc: gsub("(?<c>[^A-Za-z0-9_])"; "\\\(.c)");
  def blank: reduce $secret[] as $n (.; gsub($n | esc; "＊"; "i"));
  (.candidates // []) as $all
| ($all
   | map(
       .evidence |= map(
         if (.url as $u | $public_urls | index($u)) != null then . + {private: false}
         else {url: "", private: true, summary: ""} end)
       | ((.repos // []) as $r
          | .repos = ($r | map(select(. as $x | $public_repos | index($x) != null)))
          | .privateRepos = ($r | map(select(. as $x | $public_repos | index($x) == null)) | length))
       | walk(if type == "string" then blank else . end))
   | map(select(any(.evidence[]; .private | not)))) as $kept
| {candidates: $kept, heldBack: (($all | length) - ($kept | length))}
