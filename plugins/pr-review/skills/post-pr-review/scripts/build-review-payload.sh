#!/usr/bin/env bash
# post-pr-review skill / 手順 1 (deterministic) の最終 Payload 組み立て。
#
# 使い方:
#   bash build-review-payload.sh HANDOFF_PATH=<path> [COMMIT_ID=<sha>] [DELEGATION_ID=<uuid>]
#     compose-review の PR モードの完成 JSON をそのまま受け取る。出力は新しい一意の作業ディレクトリに書く。
#   bash build-review-payload.sh --init
#     一意の作業ディレクトリ (mktemp -d、ランダムサフィックス付き) を作り、
#     caller が入力 JSON を書き出すべきパス `<dir>/input.json` を stdout に 1 行出す。
#     ファイル自体は作らない (Write ツールで新規作成でき、事前 Read が要らない)。
#   bash build-review-payload.sh <dir>/input.json
#     入力 JSON から最終 Payload を組み立てて `<dir>/payload.json` に書き、
#     報告 JSON を `<dir>/report.json` に書いたうえで stdout にも 1 行で出す。
#
# 入力 JSON (`input.json`) — caller から受け取った Payload をそのまま詰める:
#   {
#     "body": string,                 必須。caller の総括本文 (マーカー / 機械可読行は付けない)
#     "event": "COMMENT",             任意。何が来ても最終 Payload は "COMMENT" 固定
#     "comments": [ ... ],            必須。空配列可。要素はそのまま最終 Payload に渡す
#     "commit_id": string,            任意。空 / null なら最終 Payload に含めない (渡されなかった扱い)。
#                                     string 以外なら含めず warnings に commit_id_dropped を積む
#     "label_counts": object|string,  任意。LABEL_COUNTS。受け取った 1 行 JSON をそのまま文字列で入れてもよい
#     "external_review": object|string, 任意。EXTERNAL_REVIEW。同上
#     "escalation": object|string     任意。ESCALATION。同上
#   }
#   上記以外のキー (`mode` 等) は読まずに捨てる。
#
# HANDOFF_PATH で受け取ったときだけ加わる規則 (compose-review は `commit_id` / `label_counts` / `external_review` /
# `escalation` を必ず返す契約なので、欠落を「渡されなかった」と区別する):
#   - `error` が null 以外 / `mode` が "pr" でない / COMMIT_ID が JSON の `commit_id` と違う → exit 2 (投稿させない)
#   - 上の 4 キーのどれかが無い → warnings に missing を積んで続行する
#     (`commit_id` は COMMIT_ID で補う)
#   - `escalation.escalate` が false → AI-REVIEW-ESCALATE 行を出さない (基準を持たない利用側の出力を増やさないため)
#   - DELEGATION_ID → body と comments[].body の末尾に `<!-- delegate-pr-review:request=<uuid> -->` を付ける
#     (指摘にも付けるのは、GitHub のコメント通知が Review の本文を伴わず、指摘だけで委譲分と見分けられるようにするため)
#
# 規則 (共通):
#   string で渡された `label_counts` / `external_review` / `escalation` はスクリプト側で JSON として parse を試み、失敗すれば異常系として扱う
#   (壊れた値を caller 側で直そうとしない。parse 判定はここで一元的に行う)。
#
# 出力:
#   <dir>/payload.json  GitHub Review API にそのまま渡せる最終 Payload
#                       ({commit_id?, body, event:"COMMENT", comments})。gh 経路は `--input` に渡す。
#                       MCP 経路は `body` / `comments` / `commit_id` を各ツール引数にそのまま使う。
#   <dir>/report.json   {
#                         "payload_path": string,
#                         "counts": {must, should, nit, question, pre_existing, other},
#                         "counts_source": "label_counts" | "comments",
#                         "lines": {"result": "emitted",
#                                   "external": "emitted" | "absent" | "omitted",
#                                   "escalate": "emitted" | "absent" | "omitted"},
#                         "warnings": [{"input": "LABEL_COUNTS" | "EXTERNAL_REVIEW" | "ESCALATION" | "event" | "COMMIT_ID",
#                                       "action": "missing" | "fallback_to_comments" | "line_omitted" | "reasons_zeroed" | "forced_comment" | "commit_id_dropped",
#                                       "reason": string}]
#                       }
#                       `absent` = 出す対象が無い (入力に無い / HANDOFF_PATH で escalate が false) /
#                       `omitted` = 渡されたが異常値で省略した。
# stdout: report.json と同内容 (1 行)
# stderr: エラーメッセージ
# exit  : 0 = 正常 (warnings があっても 0。投稿は継続する) /
#         2 = 入力不正 (引数 / ファイル不在 / JSON 不正 / body が string でない / comments が配列でない /
#             HANDOFF_PATH 固有の不正 (上記))。
#             この場合 payload.json は書かない。
#
# 規則の正典は ../references/machine-readable-lines.md。本スクリプトはその実装で、両者は同期させる。
#
# bash 互換要件: **bash 3.2 (macOS 標準の /bin/bash) で動くこと**
#   (../../distill-pr-reviews/scripts/collect-signals.sh と同じ要件)。
#   代表的な NG: mapfile / readarray, declare -A (連想配列), ${var^^} / ${var,,}, wait -n, coproc。
#   加えて bash 4.4 未満では set -u 下で要素 0 件の配列を `"${arr[@]}"` 展開すると unbound variable
#   になるため、配列展開は `${arr[@]+"${arr[@]}"}` の形で書く。

set -euo pipefail

die() { echo "[build-review-payload] ERROR: $*" >&2; exit 2; }

command -v jq >/dev/null 2>&1 || die "jq が見つからない"

USAGE="usage: build-review-payload.sh HANDOFF_PATH=<path> [COMMIT_ID=<sha>] [DELEGATION_ID=<uuid>] | --init | <dir>/input.json"

[ "$#" -ge 1 ] || die "$USAGE"

new_input_path() {
  local d
  d="$(mktemp -d "${TMPDIR:-/tmp}/post-pr-review.XXXXXXXX")" || die "mktemp -d に失敗"
  echo "${d%/}/input.json"
}

require_json_object() {
  [ -f "$1" ] || die "入力ファイルが無い: $1"
  jq -e -s 'length == 1 and (.[0] | type == "object")' "$1" >/dev/null 2>&1 \
    || die "入力が単一の JSON object として parse できない: $1"
}

handoff_warnings='[]'

case $1 in
  --init)
    [ "$#" -eq 1 ] || die "$USAGE"
    new_input_path
    exit 0
    ;;
  HANDOFF_PATH=* | COMMIT_ID=* | DELEGATION_ID=*)
    handoff="" commit_id="" delegation_id=""
    for arg in "$@"; do
      case $arg in
        HANDOFF_PATH=*) handoff="${arg#HANDOFF_PATH=}" ;;
        COMMIT_ID=*) commit_id="${arg#COMMIT_ID=}" ;;
        DELEGATION_ID=*) delegation_id="${arg#DELEGATION_ID=}" ;;
        *) die "未知の引数: $arg ($USAGE)" ;;
      esac
    done
    [ -n "$handoff" ] || die "HANDOFF_PATH が空 ($USAGE)"
    if [ -n "$commit_id" ] && ! [[ $commit_id =~ ^[0-9a-f]{40}$ ]]; then
      die "COMMIT_ID が 40 桁の小文字 hex でない: $commit_id"
    fi
    if [ -n "$delegation_id" ] && ! [[ $delegation_id =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then
      die "DELEGATION_ID が小文字の UUID でない: $delegation_id"
    fi
    require_json_object "$handoff"
    handoff_error="$(jq -r --arg commit_id "$commit_id" '
      if .error != null then "compose-review が error を返した: \(.error)"
      elif .mode != "pr" then "mode が \"pr\" でない: \(.mode | tojson)"
      elif $commit_id != "" and .commit_id != null and .commit_id != "" and .commit_id != $commit_id
        then "レビューした head (\(.commit_id)) が COMMIT_ID (\($commit_id)) と違う"
      # 共通の検査より先に見る (マーカーを連結すると null の body も文字列になり、欠落を検出できない)
      elif (.body | type) != "string" then "body が string でない"
      else "" end' "$handoff")" || die "HANDOFF_PATH の検証に失敗: $handoff"
    [ -z "$handoff_error" ] || die "$handoff_error"
    handoff_warnings="$(jq -c --arg commit_id "$commit_id" '
      def missing($k; $input; $effect):
        if .[$k] == null or .[$k] == "" then [{input: $input, action: "missing", reason: "compose-review の JSON に \($k) が無い (\($effect))"}] else [] end;
      missing("commit_id"; "COMMIT_ID"; if $commit_id == "" then "commit_id を送らない" else "COMMIT_ID で補った" end)
      + missing("label_counts"; "LABEL_COUNTS"; "comments[] から集計した")
      + missing("external_review"; "EXTERNAL_REVIEW"; "AI-REVIEW-EXTERNAL 行を省略した")
      + missing("escalation"; "ESCALATION"; "AI-REVIEW-ESCALATE 行を省略した")' "$handoff")" \
      || die "HANDOFF_PATH の検証に失敗: $handoff"
    input="$(new_input_path)"
    jq --arg commit_id "$commit_id" --arg delegation_id "$delegation_id" '
      (if (.escalation | type) == "object" and .escalation.escalate == false then del(.escalation) else . end)
      | (if (.commit_id == null or .commit_id == "") and $commit_id != "" then .commit_id = $commit_id else . end)
      | "\n\n<!-- delegate-pr-review:request=\($delegation_id) -->" as $marker
      # body が string でない指摘には足さない (足すと string になり、欠落のまま投稿が通ってしまう)
      | if $delegation_id == "" then . else
          .body += $marker
          | (.comments[]? | objects | .body | strings) += $marker
        end
    ' "$handoff" > "$input" || die "HANDOFF_PATH の変換に失敗: $handoff"
    ;;
  *)
    [ "$#" -eq 1 ] || die "$USAGE"
    input="$1"
    ;;
esac

require_json_object "$input"
jq -e '.body | type == "string"' "$input" >/dev/null || die "body が string でない"
jq -e '.comments | type == "array"' "$input" >/dev/null || die "comments が配列でない"

out_dir="$(cd "$(dirname "$input")" && pwd -P)"
payload_path="${out_dir}/payload.json"
report_path="${out_dir}/report.json"

result="$(jq -c --arg payload_path "$payload_path" --argjson handoff_warnings "$handoff_warnings" '
  def labels: ["must", "should", "nit", "question", "pre_existing"];
  def zero: {must: 0, should: 0, nit: 0, question: 0, pre_existing: 0, other: 0};
  def is_nonneg_int: type == "number" and . >= 0 and . == floor;
  # string なら JSON として parse を試みる。失敗は {"__unparseable": true} で表す。
  def parse_opt:
    if type == "string" then (try fromjson catch {"__unparseable": true}) else . end;
  def unparseable: type == "object" and .__unparseable == true;
  # 機械可読行の値: 空白を _ に置換する。
  def render_value:
    if type == "string" then gsub("\\s"; "_")
    elif type == "null" then "null"
    # 整数値は正規化する (jq 1.7 は 9.0 / 5e0 の表記を tojson で保持するため、CI の \d+ に合わなくなる)
    elif type == "number" then (if . == floor then floor else . end | tostring)
    else tojson | gsub("\\s"; "_")
    end;
  def std_key($k): if (labels | any(. == $k)) then $k else "other" end;
  def add_to($k): .[std_key($k)] += 1;

  . as $in
  | ($in.comments) as $comments

  # ---- 集計ルール 2: comments[] の先頭ラベル集計 ----
  | (reduce $comments[] as $c (zero;
      ((if ($c | type) == "object" then $c.body else null end) as $b
       | if ($b | type) == "string" and ($b | test("^\\[[A-Za-z_]+\\]"))
         then add_to($b | capture("^\\[(?<l>[A-Za-z_]+)\\]").l | ascii_downcase)
         else add_to("other")
         end))) as $from_comments

  # ---- 集計ルール 1: LABEL_COUNTS を正典採用 (異常時はフォールバック) ----
  | (if ($in.label_counts == null) then {counts: $from_comments, source: "comments", warn: []}
     else ($in.label_counts | parse_opt) as $lc
     | if ($lc | unparseable) then
         {counts: $from_comments, source: "comments",
          warn: [{input: "LABEL_COUNTS", action: "fallback_to_comments", reason: "JSON として parse できない"}]}
       elif ($lc | type) != "object" then
         {counts: $from_comments, source: "comments",
          warn: [{input: "LABEL_COUNTS", action: "fallback_to_comments", reason: "JSON object でない"}]}
       elif ([$lc[] | is_nonneg_int] | all | not) then
         {counts: $from_comments, source: "comments",
          warn: [{input: "LABEL_COUNTS", action: "fallback_to_comments", reason: "値に非負整数でないものがある"}]}
       else
         (reduce ($lc | to_entries[]) as $e (zero;
            .[std_key($e.key | ascii_downcase)] += $e.value)) as $mapped
         | ([$mapped[]] | add) as $sum
         | if $sum < ($comments | length) then
             {counts: $from_comments, source: "comments",
              warn: [{input: "LABEL_COUNTS", action: "fallback_to_comments",
                      reason: "合計 (\($sum)) が comments[] の件数 (\($comments | length)) を下回る"}]}
           else {counts: $mapped, source: "label_counts", warn: []}
           end
       end
     end) as $lcres

  | ("<!-- AI-REVIEW-RESULT: "
     + ([ "must", "should", "nit", "question", "pre_existing", "other"]
        | map("\(.)=\($lcres.counts[.])") | join(" "))
     + " -->") as $result_line

  # ---- AI-REVIEW-EXTERNAL ----
  | (if ($in.external_review == null) then {line: null, state: "absent", warn: []}
     else ($in.external_review | parse_opt) as $er
     | (if ($er | unparseable) then "JSON として parse できない"
        elif ($er | type) != "object" then "JSON object でない"
        elif ($er | has("skill") | not) then "必須キー skill が無い"
        elif ($er | has("mode") | not) then "必須キー mode が無い"
        elif ($er.skill | type) != "string" or ($er.skill == "") then "skill が空でない string でない"
        elif ([null, "agent", "partial", "inline", "empty", "external"] | any(. == $er.mode) | not)
          then "mode が enum 外 (\($er.mode | tojson))"
        elif ($er.skill | contains("-->")) then "skill に HTML コメント終端 --> を含む"
        elif ($er | has("verify_degraded")) and ([$er.verify_degraded | type] | inside(["boolean", "null"]) | not)
          then "verify_degraded が boolean / null でない"
        elif ([$er.finders, $er.finders_expected] | map(select(. != null) | is_nonneg_int | not) | any)
          then "finders / finders_expected が非負整数 / null でない"
        elif (["findings", "omitted"] | map(. as $k | $er | has($k) and (.[$k] | is_nonneg_int | not)) | any)
          then "findings / omitted が非負整数でない"
        else null
        end) as $err
     | if $err != null then
         {line: null, state: "omitted",
          warn: [{input: "EXTERNAL_REVIEW", action: "line_omitted", reason: $err}]}
       else
         {line: ("<!-- AI-REVIEW-EXTERNAL: "
            + ([ "skill=\($er.skill | render_value)",
                 "mode=\($er.mode | render_value)",
                 (if $er | has("verify_degraded") then "verify_degraded=\($er.verify_degraded | render_value)" else empty end),
                 (if ($er | has("finders")) or ($er | has("finders_expected")) then
                    (if ($er.finders == null) or ($er.finders_expected == null) then "finders=n/a"
                     else "finders=\($er.finders | render_value)/\($er.finders_expected | render_value)"
                     end)
                  else empty end),
                 (if $er | has("findings") then "findings=\($er.findings | render_value)" else empty end),
                 (if $er | has("omitted") then "omitted=\($er.omitted | render_value)" else empty end)
               ] | join(" "))
            + " -->"),
          state: "emitted", warn: []}
       end
     end) as $ext

  # ---- AI-REVIEW-ESCALATE ----
  | (if ($in.escalation == null) then {line: null, state: "absent", warn: []}
     else ($in.escalation | parse_opt) as $es
     | (if ($es | unparseable) then "JSON として parse できない"
        elif ($es | type) != "object" then "JSON object でない"
        elif ($es | has("escalate") | not) then "escalate が無い"
        elif ($es.escalate | type) != "boolean" then "escalate が boolean でない (\($es.escalate | tojson))"
        else null
        end) as $err
     | if $err != null then
         {line: null, state: "omitted",
          warn: [{input: "ESCALATION", action: "line_omitted", reason: $err}]}
       else
         (($es | has("reasons")) and ($es.reasons != null) and (($es.reasons | type) != "array")) as $bad_reasons
         | {line: "<!-- AI-REVIEW-ESCALATE: escalate=\(if $es.escalate then 1 else 0 end) reasons=\(if ($es.reasons | type) == "array" then ($es.reasons | length) else 0 end) -->",
            state: "emitted",
            warn: (if $bad_reasons then
                     [{input: "ESCALATION", action: "reasons_zeroed", reason: "reasons が配列でないため reasons=0 として出力"}]
                   else [] end)}
       end
     end) as $esc

  | (if ($in | has("event")) and ($in.event != "COMMENT") then
       [{input: "event", action: "forced_comment", reason: "event \($in.event | tojson) は使えないため COMMENT に固定"}]
     else [] end) as $event_warn

  | (if ($in.commit_id != null) and (($in.commit_id | type) != "string") then
       [{input: "COMMIT_ID", action: "commit_id_dropped", reason: "commit_id が string でない (\($in.commit_id | tojson)) ため最終 Payload に含めない"}]
     else [] end) as $commit_warn

  # ---- 手順 1: body の組み立て ----
  | ("> **[AI 自動投稿]** このレビューは AI エージェントによって自動生成されました。レビュー内容の判断は AI が行っています。\n\n"
     + ([$result_line, $ext.line, $esc.line] | map(select(. != null)) | join("\n"))
     + "\n\n---\n\n"
     + $in.body) as $body

  | {
      payload: (
        (if ($in.commit_id | type) == "string" and $in.commit_id != "" then {commit_id: $in.commit_id} else {} end)
        + {body: $body, event: "COMMENT", comments: $comments}
      ),
      report: {
        payload_path: $payload_path,
        counts: $lcres.counts,
        counts_source: $lcres.source,
        lines: {result: "emitted", external: $ext.state, escalate: $esc.state},
        warnings: ($handoff_warnings + $lcres.warn + $ext.warn + $esc.warn + $event_warn + $commit_warn)
      }
    }
' "$input")" || die "jq による組み立てに失敗"

printf '%s\n' "$result" | jq '.payload' > "$payload_path"
printf '%s\n' "$result" | jq '.report' > "$report_path"
printf '%s\n' "$result" | jq -c '.report'
