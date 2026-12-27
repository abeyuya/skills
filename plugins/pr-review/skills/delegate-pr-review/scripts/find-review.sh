#!/usr/bin/env bash
# delegate-pr-review skill / 依頼マーカーで B の Review を 1 件に特定し、指摘と返信の状況を JSON で返す (deterministic)。
#
# 使い方 (KEY=VALUE の引数。すべて必須):
#   bash find-review.sh OWNER=<owner> REPO=<repo> PR_NUMBER=<n> REQUEST_ID=<uuid>
#
# 対象は、本文に `<!-- delegate-pr-review:request=<REQUEST_ID> -->` の独立した 1 行があり、自分と同じアカウントが
# 投稿した (state=COMMENTED) Review。時刻・ID の大小・投稿者だけからは推測しない。
#
# 出力 (stdout, JSON):
#   status    : "found" | "not_found" | "ambiguous" (当てはまる Review が 2 件以上)
#   reason    : found 以外の理由 (found なら null)
#   review    : {id, url, commit_id, head_sha, head_moved, body}。head_moved は PR の現 head が commit_id と違うか
#   counts    : AI-REVIEW-RESULT 行のラベル別件数 (行が無ければ null)
#   escalate  : AI-REVIEW-ESCALATE 行が escalate=1 か
#   external  : AI-REVIEW-EXTERNAL 行の {skill, mode, verify_degraded, degraded} (行が無ければ null)
#   findings[]: その Review の指摘 {id, url, path, line, outdated, body, replied}。id はスレッドの先頭コメントの ID、
#               replied は自分の返信 (`<!-- delegate-pr-review:reply -->` を含む) が既にあるか
#   missing_inline : counts の合計のうち findings に無い件数 (件数の上限で省略された指摘)
#   review 以下は found のときだけ付く。
#
# exit: 0 = 判定できた (status を見る) / 2 = 引数エラー / 1 = GitHub API などの失敗 (stdout には何も出さない)
#
# 一覧は per_page / page で回す。`gh api --paginate` は途中のページで黙って止まる環境があり、
# 欠けた一覧からは「Review が無い」と誤判定するため。
#
# bash 互換要件: bash 3.2 (macOS 標準の /bin/bash) で動くこと。依存: gh (REST のみ) / jq。GitHub には書き込まない。

set -euo pipefail

die() { echo "[find-review] $1" >&2; exit "${2:-1}"; }

OWNER="" REPO="" PR_NUMBER="" REQUEST_ID=""
for arg in "$@"; do
  case $arg in
    OWNER=*) OWNER=${arg#*=} ;;
    REPO=*) REPO=${arg#*=} ;;
    PR_NUMBER=*) PR_NUMBER=${arg#*=} ;;
    REQUEST_ID=*) REQUEST_ID=${arg#*=} ;;
    *) die "不明な引数: $arg" 2 ;;
  esac
done
[[ $OWNER =~ ^[A-Za-z0-9_.-]+$ ]] || die "OWNER が不正: $OWNER" 2
[[ $REPO =~ ^[A-Za-z0-9_.-]+$ ]] || die "REPO が不正: $REPO" 2
[[ $PR_NUMBER =~ ^[1-9][0-9]*$ ]] || die "PR_NUMBER が正の整数でない: $PR_NUMBER" 2
[[ $REQUEST_ID =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || die "REQUEST_ID が小文字の UUID でない: $REQUEST_ID" 2
command -v jq >/dev/null 2>&1 || die "jq が見つからない" 2
command -v gh >/dev/null 2>&1 || die "gh が見つからない" 2

WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/find-review-XXXXXX")
trap 'rm -rf "$WORK_DIR"' EXIT

PR_API="repos/$OWNER/$REPO/pulls/$PR_NUMBER"

get() {
  # gh は HTTP エラーの本文を stdout に出すので、成否は終了コードだけで決める
  gh api "$1" >"$2" || die "gh api が失敗: $1"
}

get_all() {
  local page=1 count
  : >"$2.pages"
  while :; do
    get "$1?per_page=100&page=$page" "$2.page"
    count=$(jq 'if type == "array" then length else error("配列でない") end' "$2.page") || die "一覧が配列でない: $1 (page=$page)"
    cat "$2.page" >>"$2.pages"
    [ "$count" -eq 100 ] || break
    page=$((page + 1))
  done
  jq -s 'add' "$2.pages" >"$2"
}

get user "$WORK_DIR/user"
get "$PR_API" "$WORK_DIR/pr"
get_all "$PR_API/reviews" "$WORK_DIR/reviews"
get_all "$PR_API/comments" "$WORK_DIR/comments"

jq -n \
  --arg marker "<!-- delegate-pr-review:request=$REQUEST_ID -->" \
  --arg reply_marker '<!-- delegate-pr-review:reply -->' \
  --slurpfile user "$WORK_DIR/user" \
  --slurpfile pr "$WORK_DIR/pr" \
  --slurpfile reviews "$WORK_DIR/reviews" \
  --slurpfile comments "$WORK_DIR/comments" '
  def lines: (. // "") | split("\n") | map(rtrimstr("\r"));
  # 機械可読行は本文冒頭から最初の `---` までだけで探す。総括に引用されたフォーマット例を拾わないため。
  def header: lines | (index("---") // length) as $end | .[:$end];
  def machine_line($key): [header[] | select(startswith("<!-- \($key): "))][0];
  def pairs: [scan("([a-z_]+)=([^ ]+)") | {key: .[0], value: .[1]}] | from_entries;

  ($user[0].login) as $me
  | [$reviews[0][] | select(.body | lines | index($marker) != null)] as $marked
  | [$marked[] | select(.user.login == $me and .state == "COMMENTED")] as $matched
  | if ($matched | length) == 0 then
      {status: "not_found",
       reason: (if ($marked | length) == 0 then "依頼マーカーを持つ Review が無い"
                else "依頼マーカーを持つ Review はあるが、投稿者か state が違う: "
                     + ([$marked[] | "\(.id) (\(.user.login) / \(.state))"] | join(", ")) end)}
    elif ($matched | length) > 1 then
      {status: "ambiguous", reason: ("依頼マーカーを持つ Review が複数ある: " + ([$matched[].id | tostring] | join(", ")))}
    else
      $matched[0] as $r
      | ($r.body | machine_line("AI-REVIEW-RESULT")) as $result
      | ($r.body | machine_line("AI-REVIEW-EXTERNAL")) as $external
      | ($r.body | machine_line("AI-REVIEW-ESCALATE")) as $escalate
      | (if $result == null then null else $result | pairs | map_values(tonumber) end) as $counts
      | [$comments[0][] | select(.in_reply_to_id != null and .user.login == $me and ((.body // "") | contains($reply_marker))) | .in_reply_to_id] as $replied
      | [$comments[0][] | select(.pull_request_review_id == $r.id and .in_reply_to_id == null)
         | {id, url: .html_url, path, line: (.line // .original_line), outdated: (.line == null and .original_line != null), body,
            replied: (.id as $id | $replied | index($id) != null)}] as $findings
      | {status: "found", reason: null,
         review: {id: $r.id, url: $r.html_url, commit_id: $r.commit_id, head_sha: $pr[0].head.sha,
                  head_moved: ($r.commit_id != $pr[0].head.sha), body: $r.body},
         counts: $counts,
         escalate: ($escalate != null and ($escalate | pairs | .escalate == "1")),
         external: (if $external == null then null else
           ($external | pairs | {skill, mode, verify_degraded}
            | . + {degraded: (.skill == "none" or .verify_degraded == "true" or (.mode | IN("inline", "partial", "empty")))}) end),
         findings: $findings,
         missing_inline: ([(($counts // {}) | add // 0) - ($findings | length), 0] | max)}
    end' >"$WORK_DIR/out" || die "Review の解析に失敗"
cat "$WORK_DIR/out"
