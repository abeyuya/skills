#!/usr/bin/env bash
# compose-review skill / 変更ファイル一覧と祖先 REVIEW.md の列挙 (deterministic)。
#
# SKILL.md「共通規約: 決定的な処理はスクリプトで行う」の `changed-files.sh` の処理をまとめて行い、結果を JSON 1 つに書き出す。
# モデルが NUL 区切り・quote・改行の扱いを文章で再現しなくて済むようにするためのスクリプト。
#
# 入力 (環境変数、または同名の KEY=VALUE 引数。引数が優先):
#   MODE          : pr | local (必須)
#   HEAD_SHA / BASE_SHA : PR モードで必須。Step 1 で確定した 40 桁の commit SHA (object はローカルにあること)
#   DIFF_MODE     : ローカルモードで必須。commit | staged | worktree
#   BASE_BRANCH   : DIFF_MODE=commit のとき必須 (Step 1 で解決したベースブランチ名)
#   OUTPUT_PATH   : 結果 JSON の書き出し先。省略時は一意の temp ディレクトリ配下の result.json
#
# 出力: OUTPUT_PATH に JSON を書き、stdout にそのパスを 1 行出す。キー:
#   mode / range
#   fatal            : null または理由の文字列。null 以外なら他のキーを使わない (空リストと読まない)
#   shallow          : fatal のときだけ付く。リポジトリが shallow clone か (真偽値)。履歴を取り直せば解消しうるかの判断用
#   changed_files    : `--no-renames` 相当の一覧 (rename は移動元と移動先の両方)。祖先探索に使った一覧
#   range_files      : rename を既定のまま数えた一覧 (移動先のみ)。5-3 の範囲外除外用
#   changed_count / range_count : 上記の件数 (JSON に載せられないパスも含めた実件数)
#   lossy_paths      : changed_files のうち不正な UTF-8 を含み JSON で正確に表せなかったパスの件数 (配列中は U+FFFD に化ける)
#   ancestor_review_md  : 変更ファイルの祖先にある REVIEW.md (node_modules/ vendor/ は除外)。root → 親 → 子 (`/` の少ない順) で
#                         [{path, depth, changed_files_under}]。changed_files_under は Step 3 の間引きの優先度用。
#                         PR モードは BASE_SHA の tree、ローカルモードは作業ツリーにあるもの
#   excluded_review_md  : 改行を含む / JSON で正確に表せないため読まずに除外した REVIEW.md の件数 (body で開示)
#
# exit: 0 = 正常 / 3 = fatal (JSON は書き出し済み。.fatal に理由) / 2 = 引数エラー (JSON なし) / 1 = 内部エラー (JSON なし)
#
# bash 互換要件: **bash 3.2 (macOS 標準の /bin/bash) で動くこと** (distill-pr-reviews/scripts/collect-signals.sh と同じ)。
#   NG: mapfile / readarray, declare -A, ${var^^} / ${var,,}, wait -n, coproc。
# 依存: git / jq。
# read-only: 作業ツリー・ローカル ref・index を一切変えない (git diff / git ls-tree のみ)。PR モードは cwd の作業ツリーを読まない。

set -euo pipefail

# 想定外の失敗 (jq / git の異常終了など) は exit 1 に揃え、書きかけの JSON を残さない。
# jq 自身の終了コード (2 / 3 / 5) が、このスクリプトの「引数エラー」「fatal」と取り違えられないようにするため。
EXIT_KIND=""
on_exit() {
  local rc=$?
  if [ "$rc" -ne 0 ] && [ -z "$EXIT_KIND" ]; then
    [ -n "${OUTPUT_PATH:-}" ] && rm -f "$OUTPUT_PATH"
    echo "[changed-files] internal error (exit $rc)" >&2
    exit 1
  fi
}
trap on_exit EXIT

log() { echo "[changed-files] $*" >&2; }
die_usage() { EXIT_KIND=usage; echo "[changed-files] usage error: $*" >&2; exit 2; }

MODE="${MODE:-}"
HEAD_SHA="${HEAD_SHA:-}"
BASE_SHA="${BASE_SHA:-}"
DIFF_MODE="${DIFF_MODE:-}"
BASE_BRANCH="${BASE_BRANCH:-}"
OUTPUT_PATH="${OUTPUT_PATH:-}"

# 同じ値は KEY=VALUE の引数でも渡せる (引数が環境変数より優先)。SKILL.md は引数で渡す:
# コマンドが `bash <script>` で始まるので、許可設定 (--allowedTools) の前方一致にかかる
while [ $# -gt 0 ]; do
  case $1 in
    MODE=*) MODE=${1#*=} ;;
    HEAD_SHA=*) HEAD_SHA=${1#*=} ;;
    BASE_SHA=*) BASE_SHA=${1#*=} ;;
    DIFF_MODE=*) DIFF_MODE=${1#*=} ;;
    BASE_BRANCH=*) BASE_BRANCH=${1#*=} ;;
    OUTPUT_PATH=*) OUTPUT_PATH=${1#*=} ;;
    *) die_usage "不明な引数: $1" ;;
  esac
  shift
done

command -v jq >/dev/null 2>&1 || die_usage "jq が見つからない"

is_sha() { printf '%s' "$1" | grep -Eq '^[0-9a-f]{40}$'; }

case $MODE in
  pr)
    is_sha "$HEAD_SHA" || die_usage "HEAD_SHA が 40 桁の SHA ではない: '$HEAD_SHA'"
    is_sha "$BASE_SHA" || die_usage "BASE_SHA が 40 桁の SHA ではない: '$BASE_SHA'"
    ;;
  local)
    case $DIFF_MODE in
      commit) [ -n "$BASE_BRANCH" ] || die_usage "DIFF_MODE=commit には BASE_BRANCH が必要" ;;
      staged|worktree) ;;
      *) die_usage "DIFF_MODE は commit / staged / worktree: '$DIFF_MODE'" ;;
    esac
    ;;
  *) die_usage "MODE は pr / local: '$MODE'" ;;
esac

WORK_DIR=$(mktemp -d "${TMPDIR:-/tmp}/compose-review-files-XXXXXX")
if [ -z "$OUTPUT_PATH" ]; then
  OUTPUT_PATH="$WORK_DIR/result.json"
fi
# 後で repo root に cd するので、相対パスは呼び出し時の cwd 基準の絶対パスにしておく
case $OUTPUT_PATH in /*) ;; *) OUTPUT_PATH="$PWD/$OUTPUT_PATH" ;; esac
mkdir -p "$(dirname "$OUTPUT_PATH")"

write_fatal() {
  local shallow=false
  EXIT_KIND=fatal
  [ "$(git rev-parse --is-shallow-repository 2>/dev/null)" = true ] && shallow=true
  jq -n --arg mode "$MODE" --arg fatal "$1" --argjson shallow "$shallow" \
    '{mode: $mode, fatal: $fatal, shallow: $shallow}' > "$OUTPUT_PATH"
  log "FATAL: $1"
  echo "$OUTPUT_PATH"
  exit 3
}

# ---------- 一覧の取得 ----------

NAMES="$WORK_DIR/names.z"   # --no-renames の一覧 (NUL 区切り)
RANGE="$WORK_DIR/range.z"   # rename 既定の一覧 (NUL 区切り)

# git_lists <git diff に渡す範囲引数>...
git_lists() {
  local err
  err=$(git diff --name-only -z --no-renames "$@" 2>&1 >"$NAMES") || write_fatal "git diff --no-renames が失敗: $err"
  err=$(git diff --name-only -z "$@" 2>&1 >"$RANGE") || write_fatal "git diff が失敗: $err"
}

if [ "$MODE" = pr ]; then
  # object 不在と共通祖先の不在を、どちらも git diff の失敗として拾う (空の一覧にはならない)
  RANGE_DESC="$BASE_SHA...$HEAD_SHA"
  git_lists "$RANGE_DESC"
else
  top=$(git rev-parse --show-toplevel 2>/dev/null) || write_fatal "git リポジトリの中で実行されていない"
  cd "$top"
  case $DIFF_MODE in
    commit)   RANGE_DESC="$BASE_BRANCH...HEAD"; git_lists "$RANGE_DESC" ;;
    staged)   RANGE_DESC="--cached";            git_lists --cached ;;
    worktree) RANGE_DESC="worktree";            git_lists ;;
  esac
fi

# ---------- 祖先 REVIEW.md ----------
# 親ディレクトリは ${d%/*} で求める ($(dirname) は末尾の改行を削るので、改行で終わるディレクトリ名が化ける)。

CAND="$WORK_DIR/candidates.z"
while IFS= read -r -d '' p; do
  d=$p
  while :; do
    case $d in */*) d=${d%/*} ;; *) d=. ;; esac
    if [ "$d" = . ]; then c=REVIEW.md; else c=$d/REVIEW.md; fi
    case /$c in */node_modules/*|*/vendor/*) ;; *) printf '%s\0' "$c" ;; esac
    [ "$d" = . ] && break
  done
done <"$NAMES" | LC_ALL=C sort -zu >"$CAND"

EXIST="$WORK_DIR/existing.z"
: >"$EXIST"
if [ "$MODE" = local ]; then
  while IFS= read -r -d '' c; do
    if [ -f "$c" ]; then printf '%s\0' "$c" >>"$EXIST"; fi
  done <"$CAND"
elif [ -s "$CAND" ]; then   # GNU xargs は入力が空でも 1 回実行し、root の一覧を返してしまう
  # --full-tree: cwd がサブディレクトリでも root 相対で引く / --literal-pathspecs: パス中の * ? [ を glob にしない
  xargs -0 git --literal-pathspecs ls-tree -z --full-tree "$BASE_SHA" -- <"$CAND" >"$WORK_DIR/tree.z" \
    || write_fatal "git ls-tree $BASE_SHA が失敗"
  while IFS= read -r -d '' e; do
    c=${e#*$'\t'}
    # REVIEW.md という名前のディレクトリ (tree) と、候補がその配下を指したときに並ぶ別名のファイルを除く。
    # シンボリックリンクも blob で、リンク先は read-instruction-files.sh が辿る
    case ${e%%$'\t'*} in *' blob '*) ;; *) continue ;; esac
    case $c in REVIEW.md|*/REVIEW.md) printf '%s\0' "$c" ;; esac
  done <"$WORK_DIR/tree.z" | LC_ALL=C sort -zu >"$EXIST"
fi

# ---------- JSON 組み立て ----------
# NUL 区切りのファイルを jq -Rs で読み、NUL で split する (不正な UTF-8 は U+FFFD に置き換わる)。

zlist='split("\u0000") | map(select(length > 0))'
# プロセス置換の中の失敗は検知できないので、先に一時ファイルへ変換して終了コードを確かめる
for zf in "$NAMES" "$RANGE" "$EXIST"; do
  jq -Rs "$zlist" <"$zf" >"$zf.json" || write_fatal "一覧の JSON 化 (jq) が失敗: ${zf##*/}"
done

jq -n \
  --arg mode "$MODE" \
  --arg range "$RANGE_DESC" \
  --slurpfile names "$NAMES.json" \
  --slurpfile rng "$RANGE.json" \
  --slurpfile exist "$EXIST.json" \
  '
  def lossy: test("\ufffd");
  def depth: [scan("/")] | length;
  ($names[0]) as $n
  | ($exist[0]) as $e
  | ($e | map(select((test("\n") or lossy) | not))) as $ok
  | {
      mode: $mode,
      range: $range,
      fatal: null,
      changed_count: ($n | length),
      range_count: ($rng[0] | length),
      lossy_paths: ($n | map(select(lossy)) | length),
      changed_files: $n,
      range_files: $rng[0],
      ancestor_review_md: (
        $ok
        | map(. as $c
              | ($c | sub("REVIEW\\.md$"; "")) as $dir
              | {path: $c, depth: ($c | depth),
                 changed_files_under: ([$n[] | select(startswith($dir))] | length)})
        | sort_by(.depth)
      ),
      excluded_review_md: (($e | length) - ($ok | length))
    }
  ' >"$OUTPUT_PATH"

echo "$OUTPUT_PATH"
