#!/usr/bin/env bash
# delegate-pr-review skill / 依頼マーカーで B の Review を 1 件に特定し、指摘と返信の状況を JSON で返す (deterministic)。
#
# 使い方 (KEY=VALUE の引数。すべて必須):
#   bash find-review.sh OWNER=<owner> REPO=<repo> PR_NUMBER=<n> REQUEST_ID=<uuid>
#   bash find-review.sh OWNER=<owner> REPO=<repo> PR_NUMBER=<n> REVIEW_ID=<n>   # マーカーで決まらず、ユーザーが Review を選んだとき
#
# REVIEW_ID を渡した回は、その Review をそのまま読む (無ければ exit 1。COMMENTED でなければ conflict)。
# REQUEST_ID を渡した回の対象は、本文に `<!-- delegate-pr-review:request=<REQUEST_ID> -->` の独立した 1 行がある submit 済み (COMMENTED) の Review。
#   - 自分のアカウントのものを選ぶ。無ければ、投稿者が 1 アカウントだけのときに、そのアカウントのものを選ぶ
#     (B が GitHub MCP など別の認証で投稿した場合)。
#   - 選んだアカウントのものが複数あれば、最初に投稿された 1 件に決め、残りは duplicates で知らせる (やり直しで 2 件になった場合)。
# 投稿された Review の本文は誰でも読め、自分の古い Review は編集もできるので、マーカーは他人が写せる。
# 投稿者が複数いるときに、時刻や ID の順だけで選ばないのはそのため。
#
# 出力 (stdout, JSON):
#   status : "found"     = 依頼の Review が決まった
#            "not_found" = マーカーを持つ Review が無い
#            "conflict"  = マーカーを持つ Review はあるが決まらない (自分のものが無く、投稿者が複数いる / COMMENTED でない)
#   reason : conflict の内訳 (それ以外は null)
#   以下は found のときだけ付く。
#   review            : {id, url, commit_id, head_moved, body}。head_moved は PR の現 head が commit_id と違うか
#   pr_open           : PR が open か (マージ済み・クローズ済みなら false)
#   duplicates[]      : 選んだ Review と同じ投稿者の、残りの Review の URL
#   escalate          : AI-REVIEW-ESCALATE 行が escalate=1 か
#   external_degraded : AI-REVIEW-EXTERNAL 行から、縮退していないと確かめられなければ true (行が無い / 未知の mode を含む)
#   findings[]        : まだ返信していない指摘 {id, path, line, body, replies: [{login, author_association, body}]}。
#                       id はスレッドの先頭コメントの ID、replies はそのスレッドへの返信 (人の返答など)
#   replied           : 返信済み (`<!-- delegate-pr-review:reply -->` だけの行を持つ自分の返信がある) の指摘の件数
#   missing_inline    : AI-REVIEW-RESULT 行の件数のうち、GitHub 上に無い指摘の件数 (件数の上限で省略された分)
#
# 機械可読行の書式と縮退の条件の正典: post-pr-review の references/machine-readable-lines.md
#
# exit: 0 = 判定できた (status を見る) / 2 = 引数エラー / 1 = GitHub API などの失敗 (stdout には何も出さない)
#
# 一覧は per_page / page で回す。`gh api --paginate` は途中のページで黙って止まる環境があり、
# 欠けた一覧からは「Review が無い」と誤判定するため。
#
# bash 互換要件: bash 3.2 (macOS 標準の /bin/bash) で動くこと。依存: gh (REST のみ) / jq。GitHub には書き込まない。

set -euo pipefail

die() { echo "[find-review] $1" >&2; exit "${2:-1}"; }

OWNER="" REPO="" PR_NUMBER="" REQUEST_ID="" REVIEW_ID=""
for arg in "$@"; do
  case $arg in
    OWNER=*) OWNER=${arg#*=} ;;
    REPO=*) REPO=${arg#*=} ;;
    PR_NUMBER=*) PR_NUMBER=${arg#*=} ;;
    REQUEST_ID=*) REQUEST_ID=${arg#*=} ;;
    REVIEW_ID=*) REVIEW_ID=${arg#*=} ;;
    *) die "不明な引数: $arg" 2 ;;
  esac
done
[[ $OWNER =~ ^[A-Za-z0-9_.-]+$ ]] || die "OWNER が不正: $OWNER" 2
[[ $REPO =~ ^[A-Za-z0-9_.-]+$ ]] || die "REPO が不正: $REPO" 2
[[ $PR_NUMBER =~ ^[1-9][0-9]*$ ]] || die "PR_NUMBER が正の整数でない: $PR_NUMBER" 2
if [ -n "$REVIEW_ID" ]; then
  [ -z "$REQUEST_ID" ] || die "REQUEST_ID と REVIEW_ID は同時に指定できない" 2
  [[ $REVIEW_ID =~ ^[1-9][0-9]*$ ]] || die "REVIEW_ID が正の整数でない: $REVIEW_ID" 2
else
  [[ $REQUEST_ID =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]] || die "REQUEST_ID が小文字の UUID でない: $REQUEST_ID" 2
fi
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
# 本文を行に分ける。GitHub の画面で編集された本文は CRLF になる。
JQ_LINES='def lines: (. // "") | split("\n") | map(rtrimstr("\r"));'

if [ -n "$REVIEW_ID" ]; then
  get "$PR_API/reviews/$REVIEW_ID" "$WORK_DIR/review"
  jq 'if .state == "COMMENTED" then {status: "found", reason: null, review: ., duplicates: []}
      else {status: "conflict", reason: "\(.id) (\(.user.login) / \(.state))"} end' "$WORK_DIR/review" >"$WORK_DIR/match" || die "Review の読み取りに失敗"
else
  get_all "$PR_API/reviews" "$WORK_DIR/reviews"
  jq -n \
    --arg marker "<!-- delegate-pr-review:request=$REQUEST_ID -->" \
    --slurpfile user "$WORK_DIR/user" \
    --slurpfile reviews "$WORK_DIR/reviews" "$JQ_LINES"'
    ($user[0].login) as $me
    | [$reviews[0][] | select(.body | lines | index($marker) != null)] as $marked
    | [$marked[] | select(.state == "COMMENTED")] as $submitted
    | [$submitted[] | select(.user.login == $me)] as $mine
    | (if ($mine | length) > 0 then $mine
       elif ($submitted | map(.user.login) | unique | length) == 1 then $submitted
       else [] end | sort_by(.id)) as $matched
    | if ($marked | length) == 0 then {status: "not_found", reason: null}
      elif ($matched | length) > 0 then {status: "found", reason: null, review: $matched[0], duplicates: [$matched[1:][].html_url]}
      else {status: "conflict", reason: ([$marked[] | "\(.id) (\(.user.login) / \(.state))"] | join(", "))}
      end' >"$WORK_DIR/match" || die "Review の特定に失敗"
fi

if [ "$(jq -r .status "$WORK_DIR/match")" != found ]; then
  cat "$WORK_DIR/match"
  exit 0
fi

get "$PR_API" "$WORK_DIR/pr"
get_all "$PR_API/comments" "$WORK_DIR/comments"

jq -n \
  --arg reply_marker '<!-- delegate-pr-review:reply -->' \
  --slurpfile user "$WORK_DIR/user" \
  --slurpfile match "$WORK_DIR/match" \
  --slurpfile pr "$WORK_DIR/pr" \
  --slurpfile comments "$WORK_DIR/comments" "$JQ_LINES"'
  # 機械可読行は本文冒頭から最初の `---` までだけで探す。総括に引用されたフォーマット例を拾わないため。
  def values($key): lines | .[:(index("---") // length)]
    | [.[] | select(startswith("<!-- \($key): "))][0] // ""
    | [scan("([a-z_]+)=([^ ]+)") | {key: .[0], value: .[1]}] | from_entries;

  ($user[0].login) as $me
  | $match[0].review as $r
  | ($r.body | values("AI-REVIEW-RESULT") | map(tonumber) | add // 0) as $total
  | ($r.body | values("AI-REVIEW-EXTERNAL")) as $external
  | [$comments[0][] | select(.in_reply_to_id != null)] as $replies
  | [$replies[] | select(.user.login == $me and (.body | lines | index($reply_marker) != null)) | .in_reply_to_id] as $replied
  | [$comments[0][] | select(.pull_request_review_id == $r.id and .in_reply_to_id == null)] as $findings
  | [$findings[] | select(.id as $id | $replied | index($id) == null)] as $open
  | {status: "found", reason: null,
     review: {id: $r.id, url: $r.html_url, commit_id: $r.commit_id, head_moved: ($r.commit_id != $pr[0].head.sha), body: $r.body},
     duplicates: $match[0].duplicates,
     escalate: (($r.body | values("AI-REVIEW-ESCALATE") | .escalate) == "1"),
     external_degraded: ((($external.mode == "agent" or $external.mode == "external") and $external.verify_degraded != "true") | not),
     pr_open: ($pr[0].state == "open"),
     findings: [$open[] | .id as $id | {id, path, line: (.line // .original_line), body,
                  replies: [$replies[] | select(.in_reply_to_id == $id) | {login: .user.login, author_association, body}]}],
     replied: (($findings | length) - ($open | length)),
     missing_inline: ([$total - ($findings | length), 0] | max)}
  ' >"$WORK_DIR/out" || die "Review の解析に失敗"
cat "$WORK_DIR/out"
