#!/usr/bin/env bash
# find-review.sh のテスト。GitHub の代わりに fixture を返す偽の gh を PATH の先頭に置いて実行する。
#
# 使い方: bash plugins/pr-review/skills/delegate-pr-review/scripts/test-find-review.sh
# 依存: bash (3.2 以上) / jq。ネットワークには出ない。

set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
FIND="$HERE/find-review.sh"
T=$(mktemp -d "${TMPDIR:-/tmp}/find-review-test-XXXXXX")
trap 'rm -rf "$T"' EXIT
export TMPDIR="$T/tmp" FIXTURE="$T/fixture"
mkdir -p "$TMPDIR" "$FIXTURE" "$T/bin"

cat > "$T/bin/gh" <<'GH'
#!/usr/bin/env bash
# `gh api <path>`: reviews / comments は fixture の配列を per_page (GitHub と同じく既定 30) で切り出す。それ以外は 1 ファイルを返す。
[ "$1" = api ] && [ $# -eq 2 ] || { echo "unexpected gh args: $*" >&2; exit 64; }
path=${2%%\?*} page=${2##*&page=} per=30
case $2 in *\?per_page=*) per=${2#*per_page=} per=${per%%&*} ;; esac
name=${path#repos/acme/widget/pulls/7/}
[ "$name" = repos/acme/widget/pulls/7 ] && name=pr
if [ -f "$FIXTURE/fail" ] && [ "$(cat "$FIXTURE/fail")" = "$name:$page" ]; then
  echo '{"message":"Server Error"}'; echo 'gh: Server Error (HTTP 502)' >&2; exit 1
fi
case $name in
  reviews | comments) jq --argjson p "$page" --argjson per "$per" '.[(($p - 1) * $per):($p * $per)]' "$FIXTURE/$name" ;;
  user | pr) cat "$FIXTURE/$name" ;;
  reviews/*) jq -e --argjson id "${name#*/}" '.[] | select(.id == $id)' "$FIXTURE/reviews" || { echo 'gh: Not Found (HTTP 404)' >&2; exit 1; } ;;
  *) echo "unexpected path: $2" >&2; exit 64 ;;
esac
GH
chmod +x "$T/bin/gh"
PATH="$T/bin:$PATH"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok   - $1"; }
ng() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; [ $# -ge 2 ] && printf '       %s\n' "$2"; return 0; }

ID=12345678-1234-4234-8234-123456789abc
OTHER=99999999-9999-4999-8999-999999999999
HEAD=$(printf 'a%.0s' $(seq 40))
OLD=$(printf 'b%.0s' $(seq 40))

# review <id> <login> <state> <commit> <body>
review() {
  jq -n --argjson id "$1" --arg login "$2" --arg state "$3" --arg commit "$4" --arg body "$5" \
    '{id: $id, user: {login: $login}, state: $state, commit_id: $commit, html_url: "https://example.invalid/r/\($id)", body: $body}'
}
# comment <id> <review_id> <in_reply_to|null> <login> <body> [<line|null>]
comment() {
  jq -n --argjson id "$1" --argjson review "$2" --argjson reply "$3" --arg login "$4" --arg body "$5" --argjson line "${6:-10}" \
    '{id: $id, pull_request_review_id: $review, user: {login: $login}, author_association: (if $login == "me" then "OWNER" else "NONE" end), path: "src/a.ts", line: $line, original_line: 9, html_url: "https://example.invalid/c/\($id)", body: $body}
     + (if $reply == null then {} else {in_reply_to_id: $reply} end)'
}
body() { # body <request id> [<機械可読行を足す文字列>] [<総括>]
  printf '> **[AI 自動投稿]** 自動生成\n\n<!-- AI-REVIEW-RESULT: must=1 should=2 nit=0 question=0 pre_existing=0 other=0 -->\n%s\n---\n\n%s\n\n<!-- delegate-pr-review:request=%s -->' "${2:-}" "${3:-本文}" "$1"
}
reset() {
  rm -f "$FIXTURE/fail"
  echo '{"login":"me"}' > "$FIXTURE/user"
  echo "{\"state\":\"open\",\"head\":{\"sha\":\"$HEAD\"}}" > "$FIXTURE/pr"
  echo '[]' > "$FIXTURE/reviews"
  echo '[]' > "$FIXTURE/comments"
}
put() { local name=$1; shift; { [ $# -eq 0 ] || printf '%s\n' "$@"; } | jq -s . > "$FIXTURE/$name"; }

# expect <説明> <期待 exit> <jq 式 (真偽値。空なら stdout が空であること)> [<REQUEST_ID=... か REVIEW_ID=...>...]
expect() {
  local out got=0 name=$1 code=$2 filter=$3
  shift 3
  [ $# -gt 0 ] || set -- REQUEST_ID="$ID"
  out=$(bash "$FIND" OWNER=acme REPO=widget PR_NUMBER=7 "$@" 2>"$T/err") || got=$?
  if [ "$got" != "$code" ]; then ng "$name" "exit $got (期待 $code): $(head -c 300 "$T/err")"; return 0; fi
  if [ -z "$filter" ]; then
    [ -z "$out" ] && ok "$name" || ng "$name" "stdout が空でない: $out"
  else
    printf '%s' "$out" | jq -e "$filter" >/dev/null && ok "$name" || ng "$name" "$filter => $(printf '%s' "$out" | jq -c .)"
  fi
}

reset
put reviews "$(review 1 me COMMENTED "$HEAD" "$(body "$OTHER")")" "$(review 2 me COMMENTED "$HEAD" "$(body "$ID")")" "$(review 3 me COMMENTED "$HEAD" '手で書いた Review')"
put comments "$(comment 20 2 null me '[must] a')" "$(comment 21 2 null me '[should] b' null)" "$(comment 30 3 null me '[must] 別の Review')" \
  "$(comment 40 4 20 me $'> [AI 自動投稿]\n直した\n<!-- delegate-pr-review:reply -->')" "$(comment 41 5 21 you '<!-- delegate-pr-review:reply -->')" "$(comment 42 6 21 me '人の返信')"
expect "マーカーが一致する Review だけを選ぶ" 0 '.status == "found" and .review.id == 2 and .review.url == "https://example.invalid/r/2" and .reason == null'
expect "指摘はその Review の先頭コメントのうち、自分の返信マーカーが付いていないものだけ" 0 '[.findings[].id] == [21] and .replied == 1'
expect "missing_inline は返信済みの指摘も GitHub 上にあるものとして数える" 0 '.missing_inline == 1'
expect "line が無い指摘は original_line で返す" 0 '.findings[0].line == 9'
expect "指摘にはスレッドの返信を、投稿者の権限が分かる形で付ける" 0 '[.findings[0].replies[] | [.login, .author_association]] == [["you", "NONE"], ["me", "OWNER"]] and .findings[0].replies[1].body == "人の返信"'
put comments "$(comment 22 2 null me '[must] 内容' 12)"
expect "指摘の場所と本文を返す" 0 '.findings == [{id: 22, path: "src/a.ts", line: 12, body: "[must] 内容", replies: []}]'
expect "総括を返す" 0 '.review.body | contains("本文")'
expect "件数の合計と指摘の件数の差を missing_inline で返す" 0 '.missing_inline == 2'
expect "head が同じなら head_moved は偽" 0 '.review.head_moved | not'
expect "PR が open なら pr_open は真" 0 '.pr_open'
echo "{\"state\":\"closed\",\"head\":{\"sha\":\"$HEAD\"}}" > "$FIXTURE/pr"
expect "PR が閉じていれば pr_open は偽" 0 '.status == "found" and (.pr_open | not)'
expect "行が無ければ escalate は偽、外部レビューは縮退とみなす" 0 '(.escalate | not) and .external_degraded'

reset
put reviews "$(review 2 me COMMENTED "$OLD" "$(body "$ID" $'<!-- AI-REVIEW-EXTERNAL: skill=scan-diff-findings mode=agent verify_degraded=false finders=5/5 findings=9 omitted=0 -->\n<!-- AI-REVIEW-ESCALATE: escalate=1 reasons=2 -->\n')")"
expect "escalate=1 と縮退なしの外部レビュー行を読む" 0 '.escalate and (.external_degraded | not)'
expect "commit_id が現 head と違えば head_moved は真" 0 '.review.head_moved'

put reviews "$(review 2 me COMMENTED "$HEAD" "$(body "$ID" '<!-- AI-REVIEW-EXTERNAL: skill=x mode=external verify_degraded=null finders=n/a -->')")"
expect "内訳を返さない外部レビューは縮退としない" 0 '.external_degraded | not'

for line in 'skill=none mode=null verify_degraded=null' 'skill=x mode=inline verify_degraded=false' 'skill=x mode=partial verify_degraded=false' 'skill=x mode=empty verify_degraded=null' 'skill=x mode=agent verify_degraded=true' 'skill=x mode=unknown_new verify_degraded=false'; do
  put reviews "$(review 2 me COMMENTED "$HEAD" "$(body "$ID" "<!-- AI-REVIEW-EXTERNAL: $line -->")")"
  expect "縮退と判定する: $line" 0 '.external_degraded'
done

put reviews "$(review 2 me COMMENTED "$HEAD" "$(body "$ID" '' $'例:\n<!-- AI-REVIEW-ESCALATE: escalate=1 reasons=2 -->\n<!-- AI-REVIEW-EXTERNAL: skill=x mode=agent verify_degraded=false -->')")"
expect "総括に引用された機械可読行を拾わない" 0 '(.escalate | not) and .external_degraded'

put reviews "$(review 2 me COMMENTED "$HEAD" "$(body "$ID" | awk '{ printf "%s\r\n", $0 }')")"
expect "CRLF の本文でも特定できる" 0 '.status == "found" and .missing_inline == 3'

put reviews "$(review 2 me COMMENTED "$HEAD" "$(body "$ID")")"
put comments "$(comment 20 2 null me '[must] a')" "$(comment 21 2 null me '[should] b')" \
  "$(comment 40 4 20 me $'> 直した\n> <!-- delegate-pr-review:reply -->\n\nこちらも同じ方針で直して')" "$(comment 41 5 21 me $'直した\r\n<!-- delegate-pr-review:reply -->\r')"
expect "返信マーカーの引用だけの返信は、返信済みとしない" 0 '[.findings[].id] == [20] and .replied == 1'

reset
put reviews "$(review 2 you COMMENTED "$HEAD" "$(body "$ID")")" "$(review 3 other COMMENTED "$HEAD" "$(body "$ID")")" "$(review 4 me COMMENTED "$HEAD" 'マーカーの無い Review')" "$(review 5 me PENDING "$HEAD" '')"
put comments "$(comment 20 4 null me '[must] a')" "$(comment 21 3 null other '[must] b')"
expect "REVIEW_ID を渡せば、マーカーの無い Review も選べる" 0 '.status == "found" and .review.id == 4 and [.findings[].id] == [20] and .duplicates == []' REVIEW_ID=4
expect "REVIEW_ID を渡せば、conflict になる Review も選べる" 0 '.status == "found" and .review.id == 3 and [.findings[].id] == [21]' REVIEW_ID=3
expect "REVIEW_ID の Review が無ければ、何も出さずに失敗する" 1 '' REVIEW_ID=9
expect "REVIEW_ID の Review が submit されていなければ conflict" 0 '.status == "conflict"' REVIEW_ID=5

reset
expect "Review が無ければ not_found" 0 '.status == "not_found" and (has("review") | not)'
put reviews "$(review 2 me COMMENTED "$HEAD" "引用: \`<!-- delegate-pr-review:request=$ID -->\`")"
expect "行の途中に引用されたマーカーは一致としない" 0 '.status == "not_found"'
put reviews "$(review 2 mcp-user COMMENTED "$HEAD" "$(body "$ID")")"
put comments "$(comment 20 2 null mcp-user '[must] a')" "$(comment 21 2 null mcp-user '[should] b')" "$(comment 40 4 20 me '<!-- delegate-pr-review:reply -->')"
expect "別の認証で投稿された Review も 1 件だけなら選び、自分の返信を除く" 0 '.status == "found" and .review.id == 2 and [.findings[].id] == [21] and .duplicates == []'
put reviews "$(review 2 you COMMENTED "$HEAD" "$(body "$ID")")" "$(review 3 other COMMENTED "$HEAD" "$(body "$ID")")"
expect "自分のものが無く、投稿者が複数いれば conflict" 0 '.status == "conflict" and (.reason | contains("2 (you / COMMENTED)") and contains("3 (other / COMMENTED)")) and (has("review") | not)'
put reviews "$(review 5 mcp-user COMMENTED "$HEAD" "$(body "$ID")")" "$(review 4 mcp-user COMMENTED "$HEAD" "$(body "$ID")")"
expect "別の認証で 2 件になっても、投稿者が同じなら最初の 1 件を選ぶ" 0 '.status == "found" and .review.id == 4 and .duplicates == ["https://example.invalid/r/5"]'
put reviews "$(review 3 me PENDING "$HEAD" "$(body "$ID")")"
expect "submit されていない Review は conflict" 0 '.status == "conflict" and (.reason | contains("3 (me / PENDING)"))'
put reviews "$(review 5 me COMMENTED "$HEAD" "$(body "$ID")")" "$(review 4 me COMMENTED "$HEAD" "$(body "$ID")")"
expect "やり直しで 2 件になったら最初の 1 件を選ぶ" 0 '.status == "found" and .review.id == 4 and .duplicates == ["https://example.invalid/r/5"]'
put reviews "$(review 1 you COMMENTED "$HEAD" "$(body "$ID")")" "$(review 2 me COMMENTED "$HEAD" "$(body "$ID")")"
expect "他人が写したマーカーは特定を妨げない" 0 '.status == "found" and .review.id == 2'

reset
{ jq -n '[range(100) | {id: (. + 1000), user: {login: "you"}, state: "COMMENTED", commit_id: "x", html_url: "", body: null}]'; put reviews "$(review 2 me COMMENTED "$HEAD" "$(body "$ID")")"; cat "$FIXTURE/reviews"; } | jq -s add > "$T/many" && mv "$T/many" "$FIXTURE/reviews"
expect "2 ページ目の Review も探す (body が null でも落ちない)" 0 '.status == "found" and .review.id == 2'
put comments "$(comment 20 2 null me '[must] a')" "$(comment 21 2 null me '[should] b')" "$(comment 40 4 20 me '<!-- delegate-pr-review:reply -->')"
jq '[range(100) | {id: (. + 1000), user: {login: "you"}, pull_request_review_id: 1, body: null}] + .' "$FIXTURE/comments" > "$T/many" && mv "$T/many" "$FIXTURE/comments"
expect "2 ページ目の指摘と返信も読む" 0 '[.findings[].id] == [21] and .replied == 1'
echo 'reviews:2' > "$FIXTURE/fail"
expect "途中のページの失敗を not_found にしない" 1 ''
echo 'comments:1' > "$FIXTURE/fail"
expect "コメントの取得に失敗したら何も出さない" 1 ''
put reviews
expect "Review が無ければコメントを取りに行かない" 0 '.status == "not_found"'

reset
expect "大文字の UUID は引数エラー" 2 '' REQUEST_ID="$(printf '%s' "$ID" | tr a-f A-F)"
expect "空白だけの REQUEST_ID は引数エラー" 2 '' REQUEST_ID=' '
expect "数値でない REVIEW_ID は引数エラー" 2 '' REVIEW_ID=unknown
expect "REQUEST_ID と REVIEW_ID の両方は引数エラー" 2 '' REQUEST_ID="$ID" REVIEW_ID=2

[ -z "$(ls -A "$TMPDIR")" ] && ok "一時ファイルを残さない" || ng "一時ファイルを残さない" "$(ls -A "$TMPDIR")"

echo "pass=$PASS fail=$FAIL"
[ "$FAIL" -eq 0 ]
