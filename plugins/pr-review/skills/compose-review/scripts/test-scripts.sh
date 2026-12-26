#!/usr/bin/env bash
# compose-review/scripts/*.sh のテスト。一時 git リポジトリに扱いにくいパスを作って各スクリプトを実行し、JSON を検証する。
#
# 使い方: bash plugins/pr-review/skills/compose-review/scripts/test-scripts.sh
# 依存: bash / git / jq
# 作業ディレクトリは mktemp -d で作り、終了時に消す。リポジトリの作業ツリーには何も書かない。
#
# bash 互換要件: bash 3.2 で動くこと (本体スクリプトと同じ)。

set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
CHANGED="$HERE/changed-files.sh"
READ="$HERE/read-instruction-files.sh"
RENDER="$HERE/render-instruction-links.sh"
FINAL="$HERE/finalize-comments.sh"

T=$(mktemp -d "${TMPDIR:-/tmp}/compose-review-test-XXXXXX")
trap 'rm -rf "$T"' EXIT
export TMPDIR="$T/tmp"
mkdir -p "$TMPDIR"

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); echo "ok   - $1"; }
ng() { FAIL=$((FAIL + 1)); echo "FAIL - $1"; [ $# -ge 2 ] && printf '       %s\n' "$2"; }

# check <説明> <JSON ファイル> <jq 式 (真偽値)>
check() {
  local r
  r=$(jq -e "$3" "$2" 2>&1) && ok "$1" || ng "$1" "jq: $3 => $r"
}

# run <出力を入れる変数名> <期待 exit> <コマンド...>
run() {
  local __var=$1 want=$2 got=0 out
  shift 2
  out=$("$@" 2>"$T/last.err") || got=$?
  if [ "$got" != "$want" ]; then
    ng "exit code $want: $*" "got $got / stderr: $(head -c 400 "$T/last.err")"
  fi
  eval "$__var=\$out"
}

NL=$'\n'

# ---------- fixture ----------
R="$T/repo"
mkdir -p "$R"
cd "$R"
git init -q -b main
git config user.email test@example.com
git config user.name test
git config commit.gpgsign false
git config core.excludesFile /dev/null   # 実行者のグローバル ignore で fixture の git add が失敗しないようにする

mkdir -p 'apps/web/src' 'apps/api' 'old' "日本語 dir" 'a#b?c' '`tick`' "nl${NL}dir" 'node_modules/pkg' 'docs'

# root REVIEW.md: `## エスカレーション基準` はコードフェンスの内側にだけある (見出しではない)
cat > REVIEW.md <<'EOF'
# Review

本文中の言及: エスカレーション基準はまだ定めていない。

```markdown
## エスカレーション基準
- テンプレート例
```

~~~~
## エスカレーション基準
~~~
まだフェンスの中 (閉じは 4 個以上の ~)
~~~~
EOF

# apps/REVIEW.md: 本物の見出しがファイル末尾にあり、末尾改行なし
{
  printf '# apps\n\n'
  i=1; while [ $i -le 70 ]; do printf 'line %d\n' "$i"; i=$((i + 1)); done
  printf '   ## エスカレーション基準 (apps)\n\n- 公開 API の変更\n### 下位\n- 下位の項目\n##\n- 対象外 (空の見出しでもセクションは終わる)'
} > apps/REVIEW.md

printf '# web\n' > apps/web/REVIEW.md
printf '# old\n\n## エスカレーション基準\n- old の基準\n' > old/REVIEW.md
printf '# ja\n' > "日本語 dir/REVIEW.md"
printf '# hash\n' > 'a#b?c/REVIEW.md'
printf '# tick\n' > '`tick`/REVIEW.md'
printf '# nl\n' > "nl${NL}dir/REVIEW.md"
printf '# vendored\n' > node_modules/pkg/REVIEW.md
printf 'x\n' > apps/web/src/a.ts
printf 'x\n' > apps/api/b.ts
printf 'x\n' > "日本語 dir/ファイル 1.txt"
printf 'x\n' > 'a#b?c/x.txt'
printf 'x\n' > '`tick`/y.txt'
printf 'x\n' > "nl${NL}dir/z.txt"
printf 'x\n' > node_modules/pkg/index.js
printf 'x\n' > docs/readme.txt
mkdir -p 'dir/REVIEW.md'
printf 'x\n' > 'dir/REVIEW.md/inner.txt'  # REVIEW.md という名前のディレクトリ (blob ではない)
git add -A
git commit -qm base
BASE=$(git rev-parse HEAD)

git checkout -q -b feature
printf 'y\n' >> apps/web/src/a.ts
printf 'y\n' >> apps/api/b.ts
printf 'y\n' >> "日本語 dir/ファイル 1.txt"
printf 'y\n' >> 'a#b?c/x.txt'
printf 'y\n' >> '`tick`/y.txt'
printf 'y\n' >> "nl${NL}dir/z.txt"
printf 'y\n' >> node_modules/pkg/index.js
printf 'y\n' >> 'dir/REVIEW.md/inner.txt'
mkdir -p new
git mv old/REVIEW.md new/REVIEW.md                 # rename: 移動元と移動先の両方が一覧に出るべき
printf '\n## エスカレーション基準\n- PR が足した基準\n' >> apps/web/REVIEW.md
git add -A
git commit -qm feature
HEAD=$(git rev-parse HEAD)

# ========== changed-files.sh (PR モード) ==========
echo "# changed-files.sh: PR モード"
run OUT 0 bash "$CHANGED" MODE=pr HEAD_SHA="$HEAD" BASE_SHA="$BASE"
check "fatal なし" "$OUT" '.fatal == null'
check "rename の移動元と移動先が changed_files に両方ある" "$OUT" '(.changed_files | index(["old/REVIEW.md"])) and (.changed_files | index(["new/REVIEW.md"]))'
check "range_files は移動先のみ" "$OUT" '(.range_files | index(["new/REVIEW.md"])) and ((.range_files | index(["old/REVIEW.md"])) | not)'
check "changed_files は --no-renames の件数 (11)" "$OUT" '(.changed_files | length) == 11 and (.range_files | length) == 10'
check "非 ASCII + 空白のパスが quote されずに出る" "$OUT" '.changed_files | index(["日本語 dir/ファイル 1.txt"])'
check "改行を含むパスが 1 件のまま出る" "$OUT" '.changed_files | index(["nl\ndir/z.txt"])'
check "祖先 REVIEW.md は base 側にあるものが root → 親 → 子 の順 (PR が消した old/ は出て、足した new/ は出ない)" "$OUT" '[.ancestor_review_md[].path] == ["REVIEW.md", "`tick`/REVIEW.md", "a#b?c/REVIEW.md", "apps/REVIEW.md", "old/REVIEW.md", "日本語 dir/REVIEW.md", "apps/web/REVIEW.md"]'
check "REVIEW.md という名前のディレクトリは存在扱いしない・node_modules/ 配下は除外" "$OUT" '[.ancestor_review_md[].path] | (index(["dir/REVIEW.md"]) or index(["node_modules/pkg/REVIEW.md"])) | not'
check "改行を含むパスの REVIEW.md は除外して件数を返す" "$OUT" '.excluded_review_md == 1'
check "changed_files_under (apps/ は 3 件、root は全件)" "$OUT" '(.ancestor_review_md[] | select(.path == "apps/REVIEW.md") | .changed_files_under) == 3 and (.ancestor_review_md[] | select(.path == "REVIEW.md") | .changed_files_under) == 11'
check "REVIEW.md の変更を指示ファイルの変更として返す" "$OUT" '.instruction_files_touched == true'
cd apps
run OUT2 0 bash "$CHANGED" MODE=pr HEAD_SHA="$HEAD" BASE_SHA="$BASE"
cd "$R"
[ "$(jq -S . "$OUT")" = "$(jq -S . "$OUT2")" ] && ok "cwd がサブディレクトリでも同じ結果" || ng "cwd がサブディレクトリでも同じ結果"

run OUT 0 bash "$CHANGED" MODE=pr HEAD_SHA="$HEAD" BASE_SHA="$HEAD"
check "空差分: 0 件で fatal なし・祖先なし (tree の一覧を拾わない)" "$OUT" '.changed_files == [] and .fatal == null and .ancestor_review_md == []'

# 差分を取れない回は fatal (空リストと読まない)
MISSING=0123456789abcdef0123456789abcdef01234567
run OUT 3 bash "$CHANGED" MODE=pr HEAD_SHA="$MISSING" BASE_SHA="$BASE"
check "head object が無いと fatal" "$OUT" '.fatal != null and (has("changed_files") | not)'
run OUT 3 bash "$CHANGED" MODE=pr HEAD_SHA="$HEAD" BASE_SHA="$MISSING"
check "base object が無いと fatal" "$OUT" '.fatal != null and (has("changed_files") | not)'
run OUT 2 bash "$CHANGED" MODE=pr HEAD_SHA=FETCH_HEAD BASE_SHA="$BASE"
[ -z "$OUT" ] && ok "SHA でない HEAD_SHA は引数エラー" || ng "SHA でない HEAD_SHA は引数エラー"

# shallow clone で共通祖先が無い回は fatal。SKILL.md Step 1 の手順で履歴を取り直すと成功し、ref は変わらない
git update-ref refs/pull/7/head "$HEAD"
git checkout -q main; git commit -q --allow-empty -m "main 1"; git commit -q --allow-empty -m "main 2"
SH_BASE=$(git rev-parse HEAD)
git clone -q --depth 1 --branch main "file://$R" "$T/shallow"
cd "$T/shallow"
git fetch -q --depth 1 origin refs/pull/7/head
REFS=$(git for-each-ref)
run OUT 3 bash "$CHANGED" MODE=pr HEAD_SHA="$HEAD" BASE_SHA="$SH_BASE"
check "shallow clone で共通祖先が無ければ fatal" "$OUT" '.fatal | test("no merge base")'
git diff --shortstat "$SH_BASE...$HEAD" >/dev/null 2>&1 && ng "Step 1 の確認コマンドも失敗する" || ok "Step 1 の確認コマンドも失敗する"
[ "$(git rev-parse --is-shallow-repository)" = true ] && ok "shallow clone と判定できる" || ng "shallow clone と判定できる"
git fetch -q origin --unshallow refs/pull/7/head main
run OUT 0 bash "$CHANGED" MODE=pr HEAD_SHA="$HEAD" BASE_SHA="$SH_BASE"
check "履歴を取り直せば一覧を取れる" "$OUT" '(.changed_files | length) == 11'
[ "$REFS" = "$(git for-each-ref)" ] && ok "履歴の取り直しで ref は変わらない" || ng "履歴の取り直しで ref は変わらない"
cd "$R"
git reset -q --hard "$BASE"; git checkout -q feature; git update-ref -d refs/pull/7/head

# ========== changed-files.sh (ローカルモード) ==========
echo "# changed-files.sh: ローカルモード"
run OUT 0 bash "$CHANGED" MODE=local DIFF_MODE=commit BASE_BRANCH=main
check "commit モードは PR モードと同じ一覧" "$OUT" '(.changed_files | length) == 11 and .excluded_review_md == 1'
check "commit モードの祖先は作業ツリーで確認 (new/ は出て old/ は出ない)" "$OUT" '[.ancestor_review_md[].path] | index(["new/REVIEW.md"]) and (index(["old/REVIEW.md"]) | not)'

printf 'z\n' >> docs/readme.txt
git add docs/readme.txt
run OUT 0 bash "$CHANGED" MODE=local DIFF_MODE=staged
check "staged モード" "$OUT" '.changed_files == ["docs/readme.txt"] and [.ancestor_review_md[].path] == ["REVIEW.md"]'
check "指示ファイル以外の変更だけなら instruction_files_touched は false" "$OUT" '.instruction_files_touched == false'
run OUT 0 bash "$CHANGED" MODE=local DIFF_MODE=worktree
check "worktree モード (staged 済みは出ない)" "$OUT" '.changed_files == []'
printf 'z\n' >> apps/api/b.ts
run OUT 0 bash "$CHANGED" MODE=local DIFF_MODE=worktree
check "worktree モードは未 staged の変更だけを出す" "$OUT" '.changed_files == ["apps/api/b.ts"]'
git checkout -q -- apps/api/b.ts
git reset -q docs/readme.txt; git checkout -q -- docs/readme.txt
mkdir -p .claude
for f in AGENTS.md CLAUDE.md .claude/CLAUDE.md apps/AGENTS.md node_modules/pkg/REVIEW.md; do
  # root の候補でない AGENTS.md と、読まないディレクトリの REVIEW.md は方針に影響しない
  case $f in apps/*|node_modules/*) want=false ;; *) want=true ;; esac
  printf 'x\n' >> "$f"; git add -- "$f"
  run OUT 0 bash "$CHANGED" MODE=local DIFF_MODE=staged
  check "$f だけの変更で instruction_files_touched は $want" "$OUT" ".changed_files == [\"$f\"] and .instruction_files_touched == $want"
  git reset -q --hard
done

# 一覧を取れないとき (存在しないベース) は fatal
run OUT 3 bash "$CHANGED" MODE=local DIFF_MODE=commit BASE_BRANCH=no-such-branch
check "ベースが無ければ fatal" "$OUT" '.fatal | test("git diff")'

# ========== read-instruction-files.sh (git / local) ==========
echo "# read-instruction-files.sh"
run CF 0 bash "$CHANGED" MODE=pr HEAD_SHA="$HEAD" BASE_SHA="$BASE"
run OUT 2 bash "$CHANGED" MODE=pr HEAD_SHA="$HEAD" BASE_SHA="$BASE" BOGUS=1
[ -z "$OUT" ] && ok "不明な引数は引数エラー" || ng "不明な引数は引数エラー"
run OUT 0 bash "$READ" SOURCE=git REF="$BASE" --root --ancestors "$CF"
check "root_selected=REVIEW.md で、祖先にも列挙された root は 1 回だけ取得する" "$OUT" '.root_selected == "REVIEW.md" and ([.files[] | select(.path == "REVIEW.md")] | length) == 1'
check "コードフェンス内の見出しは拾わない" "$OUT" '(.files[] | select(.path == "REVIEW.md") | .escalation_sections) == []'
check "末尾の本物の見出しを拾う (インデント 3 スペース)" "$OUT" '(.files[] | select(.path == "apps/REVIEW.md") | .escalation_sections | map(.line)) == [73]'
check "セクションは同じか浅い見出しの手前まで (下位見出しは含む)" "$OUT" '(.files[] | select(.path == "apps/REVIEW.md") | .escalation_sections[0] | (.end_line == 77 and (.text | test("下位の項目")) and (.text | test("対象外") | not)))'
check "末尾改行なしでも行数は grep -c と同じ (79)" "$OUT" '(.files[] | select(.path == "apps/REVIEW.md") | .line_count) == 79'
AP=$(jq -r '.files[] | select(.path == "apps/REVIEW.md") | .content_path' "$OUT")
cmp -s "$AP" <(git cat-file blob "$BASE:apps/REVIEW.md") && ok "content_path は全文 (打ち切りなし)" || ng "content_path は全文 (打ち切りなし)"
check "has_escalation_heading" "$OUT" '.has_escalation_heading == true'
check "非 ASCII / バッククォートのパスも取得" "$OUT" '[.files[] | select(.path == "日本語 dir/REVIEW.md" or .path == "`tick`/REVIEW.md") | .status] == ["present", "present"]'

# PR が指示ファイルを書き換えても、その PR のレビューには効かない
check "PR が足した基準は読まない" "$OUT" '(.files[] | select(.path == "apps/web/REVIEW.md") | .escalation_sections) == []'
check "PR が消した (移動した) 基準は残る" "$OUT" '(.files[] | select(.path == "old/REVIEW.md") | .escalation_sections | length) == 1'

# cwd の作業ツリーを読まない: 作業ツリーだけにある変更は git 経路の結果に出ない
printf '## エスカレーション基準\n- 作業ツリーだけ\n' >> REVIEW.md
run OUT 0 bash "$READ" SOURCE=git REF="$HEAD" --root
check "git 経路は作業ツリーの変更を読まない" "$OUT" '(.files[0].escalation_sections) == []'
cp "$CF" "$T/cf.json"
cd apps
run OUT 0 bash "$READ" SOURCE=local --ancestors ../../cf.json
run OUT2 0 bash "$READ" SOURCE=git REF="$BASE" --ancestors ../../cf.json
cd "$R"
check "git: サブディレクトリからでも root 相対で読む" "$OUT2" '[.files[] | select(.status == "present") | .path] | index(["apps/web/REVIEW.md"])'
check "local: サブディレクトリから相対パスの JSON を渡しても読める" "$OUT" '[.files[] | select(.status == "present") | .path] | index(["apps/web/REVIEW.md"])'
run OUT 0 bash "$READ" SOURCE=local --root
check "local 経路は作業ツリーを読む" "$OUT" '(.files[0].escalation_sections | length) == 1'
git checkout -q -- REVIEW.md

run OUT 0 bash "$READ" SOURCE=git REF="$BASE" --root
check "基準の見出しが無ければ has_escalation_heading は false" "$OUT" '.has_escalation_heading == false'
run OUT 2 bash "$READ" SOURCE=git REF=main --root
[ -z "$OUT" ] && ok "SHA でない REF は引数エラー" || ng "SHA でない REF は引数エラー"
run OUT 2 bash "$READ" SOURCE=gh REF="$BASE" --root
[ -z "$OUT" ] && ok "git / local 以外の SOURCE は引数エラー" || ng "git / local 以外の SOURCE は引数エラー"
run OUT 3 bash "$READ" SOURCE=git REF="$MISSING" --root
check "read git: commit object が無ければ fatal (候補不在と読まない)" "$OUT" '.fatal | test("ローカルに無い")'

# root の優先順: REVIEW.md が無ければ AGENTS.md
cd "$T"; mkdir r2; cd r2; git init -q; printf '# agents\n' > AGENTS.md; printf '# claude\n' > CLAUDE.md
run OUT 0 bash "$READ" SOURCE=local --root
check "root は最初に見つかった 1 つだけ (AGENTS.md)" "$OUT" '.root_selected == "AGENTS.md" and ([.files[] | select(.status == "present") | .path] == ["AGENTS.md"])'
cd "$R"

# シンボリックリンクの指示ファイルは、git 経路でもリンク先の中身を読む (作業ツリー / contents API と揃える)
cd "$T"; mkdir r3; cd r3; git init -q
git config user.email test@example.com; git config user.name test; git config commit.gpgsign false; git config core.excludesFile /dev/null
printf '# claude\n\n## エスカレーション基準\n- 共有の基準\n' > CLAUDE.md
ln -s CLAUDE.md AGENTS.md
mkdir -p shared sub esc loop dir/REVIEW.md
printf 'x\n' > dir/REVIEW.md/inner.txt; printf 'x\n' > dir/a.txt   # REVIEW.md という名前のディレクトリの隣だけを変える
printf '# shared\n\n## エスカレーション基準\n- sub の基準\n' > shared/REVIEW-body.md
ln -s ../shared/REVIEW-body.md sub/REVIEW.md
ln -s ../../CLAUDE.md esc/REVIEW.md   # root より上を指す。同名の CLAUDE.md が root にあっても読まない
ln -s REVIEW.md loop/REVIEW.md
printf 'x\n' > sub/a.txt; printf 'x\n' > esc/a.txt; printf 'x\n' > loop/a.txt
git add -A; git commit -qm s
S3=$(git rev-parse HEAD)
jq -n '{ancestor_review_md: [{path: "sub/REVIEW.md"}, {path: "esc/REVIEW.md"}, {path: "loop/REVIEW.md"}]}' > "$T/links.json"
jq -n '{ancestor_review_md: [{path: "sub/REVIEW.md"}]}' > "$T/link.json"
run OUT 0 bash "$READ" SOURCE=git REF="$S3" --root --ancestors "$T/links.json"
check "git 経路: シンボリックリンクの AGENTS.md はリンク先 (CLAUDE.md) の基準を読む" "$OUT" '.root_selected == "AGENTS.md" and ((.files[] | select(.path == "AGENTS.md") | .escalation_sections | length) == 1)'
check "git 経路: 相対リンク (../) を解決する" "$OUT" '(.files[] | select(.path == "sub/REVIEW.md") | .escalation_sections[0].text) | test("sub の基準")'
check "git 経路: リポジトリ外を指すリンク・循環リンクは absent" "$OUT" '[.files[] | select(.path == "esc/REVIEW.md" or .path == "loop/REVIEW.md") | .status] == ["absent", "absent"]'
run OUT 0 bash "$READ" SOURCE=local --root --ancestors "$T/link.json"
check "local 経路と git 経路で結果が揃う" "$OUT" '.root_selected == "AGENTS.md" and ([.files[] | select(.status == "present") | .escalation_sections | length] == [1, 1])'
printf 'y\n' >> sub/a.txt; printf 'y\n' >> esc/a.txt; printf 'y\n' >> dir/a.txt
git add -A; git commit -qm s2
run CF3 0 bash "$CHANGED" MODE=pr HEAD_SHA="$(git rev-parse HEAD)" BASE_SHA="$S3"
run OUT 0 bash "$READ" SOURCE=git REF="$S3" --ancestors "$CF3"
check "祖先の REVIEW.md がシンボリックリンクでもリンク先を読む (リポジトリ外を指すものは absent)" "$OUT" '[.files[] | {path, status}] == [{path: "esc/REVIEW.md", status: "absent"}, {path: "sub/REVIEW.md", status: "present"}]'
cd "$R"

# ========== jq の途中失敗を「見出しなし」「0 件」と取り違えない ==========
echo "# 内部の失敗"
FJ="$T/fakejq"
mkdir -p "$FJ"
REAL_JQ=$(command -v jq)
cat > "$FJ/jq" <<FAKEJQ
#!/usr/bin/env bash
# 引数に JQ_FAIL_ON の文字列を含む呼び出しだけ jq のコンパイルエラー相当 (exit 3) で落とす
for a in "\$@"; do case \$a in *"\$JQ_FAIL_ON"*) echo "fake jq: fail" >&2; exit 3 ;; esac; done
exec "$REAL_JQ" "\$@"
FAKEJQ
chmod +x "$FJ/jq"
run OUT 3 env PATH="$FJ:$PATH" JQ_FAIL_ON='end_line: $end_line' bash "$READ" SOURCE=git REF="$BASE" --ancestors "$CF"
check "セクションの JSON 化が落ちたら fatal (見出しなしにしない)" "$OUT" '.fatal | test("JSON 化")'
run OUT 1 env PATH="$FJ:$PATH" JQ_FAIL_ON='excluded_review_md:' bash "$CHANGED" MODE=pr HEAD_SHA="$HEAD" BASE_SHA="$BASE"
[ -z "$OUT" ] && ok "最後の JSON 化が落ちたら exit 1 で JSON を返さない (fatal の 3 と区別)" || ng "内部エラーは exit 1" "$OUT"
run OUT 3 env PATH="$FJ:$PATH" JQ_FAIL_ON='split("\u0000")' bash "$CHANGED" MODE=pr HEAD_SHA="$HEAD" BASE_SHA="$BASE"
check "一覧の JSON 化が落ちたら fatal (0 件にしない)" "$OUT" '.fatal | test("JSON 化")'

# ========== render-instruction-links.sh ==========
echo "# render-instruction-links.sh"
SHA=0123456789abcdef0123456789abcdef01234567
LONG=$(printf 'd%.0s' $(seq 1 195))/REVIEW.md
jq -n --arg sha "$SHA" --arg long "$LONG" '{
  mode: "pr", owner: "octo", repo: "hello", ref_sha: $sha,
  adopted: ["apps/web/REVIEW.md", "REVIEW.md", "a#b?c/REVIEW.md", "日本語 dir/REVIEW.md", "`tick`/REVIEW.md",
            "x`y``z/REVIEW.md", "bidi\u202e/REVIEW.md", "zw\u200b/REVIEW.md", "ctl\u0007/REVIEW.md", $long,
            "REVIEW.md", "p(1)!/REVIEW.md"],
  rejected: ["r1/REVIEW.md", "REVIEW.md"],
  scopes: ["packages/@acme/ui/", "`x/", " sp "]
}' > "$T/in.json"
run OUT 0 bash "$RENDER" "$T/in.json"
check "root → 子の順・重複は 1 行" "$OUT" '.lines[0] == "[`REVIEW.md`](https://github.com/octo/hello/blob/'"$SHA"'/REVIEW.md)" and ([.lines[] | select(test("\\(https://github.com/octo/hello/blob/[0-9a-f]+/REVIEW.md\\)$"))] | length) == 1'
check "# ? はパーセントエンコード" "$OUT" '.lines | index(["[`a#b?c/REVIEW.md`](https://github.com/octo/hello/blob/'"$SHA"'/a%23b%3Fc/REVIEW.md)"])'
check "非 ASCII と空白は UTF-8 でエンコード" "$OUT" '.lines | index(["[`日本語 dir/REVIEW.md`](https://github.com/octo/hello/blob/'"$SHA"'/%E6%97%A5%E6%9C%AC%E8%AA%9E%20dir/REVIEW.md)"])'
check "先頭バッククォートはスペースで離す" "$OUT" '.lines | index(["[`` `tick`/REVIEW.md ``](https://github.com/octo/hello/blob/'"$SHA"'/%60tick%60/REVIEW.md)"])'
check "最長のバッククォート列より長い列で囲む" "$OUT" '.lines | map(select(startswith("[```x`y``z/REVIEW.md```]"))) | length == 1'
check "!()' もエンコード" "$OUT" '.lines | map(select(endswith("/p%281%29%21/REVIEW.md)"))) | length == 1'
check "双方向制御・ゼロ幅・制御文字は (表示できないパス)" "$OUT" '[.lines[] | select(. == "(表示できないパス)")] | length == 3'
check "200 文字超は (長すぎるパス)" "$OUT" '[.lines[] | select(. == "(長すぎるパス)")] | length == 1'
check "不採用は採用と重複しないものだけ・注記付き" "$OUT" '[.lines[] | select(endswith("(件数上限で方針として不採用)"))] == ["[`r1/REVIEW.md`](https://github.com/octo/hello/blob/'"$SHA"'/r1/REVIEW.md) (件数上限で方針として不採用)"]'
check "markdown は 2 スペース + - の箇条書き" "$OUT" '.markdown | startswith("  - [`REVIEW.md`]")'
check "scopes もコードスパン (リンクなし。先頭と末尾が両方スペースなら 1 つずつ足す)" "$OUT" '.scopes == [{path: "packages/@acme/ui/", rendered: "`packages/@acme/ui/`"}, {path: "`x/", rendered: "`` `x/ ``"}, {path: " sp ", rendered: "`  sp  `"}]'

jq -n '{mode: "local", adopted: [range(0; 25) | "d\(.)/REVIEW.md"], rejected: [range(0; 7) | "r\(.)/REVIEW.md"]}' > "$T/in2.json"
run OUT 0 bash "$RENDER" "$T/in2.json"
check "local はリンクなし・採用 20 件 + ほか 5 件" "$OUT" '.lines[0] == "`d0/REVIEW.md`" and (.lines | index(["ほか 5 件"])) == 20'
check "不採用 5 件 + ほか 2 件も件数上限で不採用" "$OUT" '([.lines[] | select(endswith("(件数上限で方針として不採用)"))] | length) == 5 and .lines[-1] == "ほか 2 件も件数上限で不採用"'
run OUT 0 bash "$RENDER" <(echo '{"mode":"local","adopted":[]}')
check "1 つも無ければ なし" "$OUT" '.lines == ["なし"]'
run OUT 2 bash "$RENDER" <(echo '{"mode":"pr","owner":"o","repo":"r","ref_sha":"main","adopted":[]}')
[ -z "$OUT" ] && ok "ref_sha が SHA でなければ入力エラー" || ng "ref_sha が SHA でなければ入力エラー"

# ========== finalize-comments.sh ==========
cat > "$T/fc.json" <<'EOF'
{"comments": [
  {"path": "a", "line": 1, "body": "[nit] a"},
  {"path": "b", "line": 2, "body": "[MUST] b"},
  {"path": "c", "line": 3, "body": "[blocker] c"},
  {"path": "d", "line": 4, "body": "[should] d"},
  {"path": "e", "line": 5, "body": "ラベルなし"},
  {"path": "f", "line": 6, "body": "[weird] f"},
  {"path": "g", "line": 7, "body": "[pre_existing] g"}],
 "label_map": {"[Blocker]": "MUST"}}
EOF
run OUT 0 bash "$FINAL" MAX_INLINE_COMMENTS=3 "$T/fc.json"
check "label_counts は上限適用前の全件 (label_map は大文字小文字と [] を無視・未知ラベルは other)" "$OUT" '.label_counts == {must: 2, should: 1, nit: 1, question: 0, pre_existing: 1, other: 2}'
check "上限は優先度順に残し、入力順で返す" "$OUT" '.kept_indices == [1, 2, 3] and ([.comments[].path] == ["b", "c", "d"])'
check "breakdown は残した指摘の内訳" "$OUT" '.breakdown == "[must] 2 件 / [should] 1 件"'
check "omitted_note に省略件数と内訳 (other も数える)" "$OUT" '.omitted_count == 4 and .omitted_note == "上限 3 件を超えたため 4 件を省略 ([nit] 1 件 / [pre_existing] 1 件 / その他 2 件)。"'
run OUT 0 bash "$FINAL" MAX_INLINE_COMMENTS='"3"' "$T/fc.json"
check "数値でない上限は上限なし + warnings" "$OUT" '.max_inline_comments == "unlimited" and (.comments | length) == 7 and (.warnings | length) == 1'
run OUT 0 bash "$FINAL" "$T/fc.json"
check "MAX_INLINE_COMMENTS 省略は上限なし" "$OUT" '.max_inline_comments == "unlimited" and .omitted_note == null and .warnings == []'
run OUT 0 bash "$FINAL" MAX_INLINE_COMMENTS=unlimited - < <(echo '{"comments": []}')
check "指摘なしは全キー 0 と 指摘なし" "$OUT" '.label_counts == {must: 0, should: 0, nit: 0, question: 0, pre_existing: 0, other: 0} and .breakdown == "指摘なし"'
run OUT 2 bash "$FINAL" - < <(echo '{"comments": ["x"]}')
[ -z "$OUT" ] && ok "comments の要素が object でなければ入力エラー" || ng "comments の要素が object でなければ入力エラー"
run OUT 2 bash "$FINAL" - < <(echo '{"comments": [], "label_map": {"blocker": "critical"}}')
[ -z "$OUT" ] && ok "label_map の値が標準ラベルでなければ入力エラー" || ng "label_map の値が標準ラベルでなければ入力エラー"

cat > "$T/fc2.json" <<'EOF'
{"comments": [
  {"path": "a", "line": 1, "body": "[要修正] a"},
  {"path": "b", "line": 2, "body": "[must-fix] b"},
  {"path": "c", "line": 3, "body": "ラベルなし"}],
 "label_map": {"要修正": "must", "[Must-Fix]": "should"}}
EOF
run OUT 0 env MAX_INLINE_COMMENTS=1 bash "$FINAL" "$T/fc2.json"
check "非 ASCII・ハイフン入りの独自ラベルも label_map で寄せる / 環境変数の MAX_INLINE_COMMENTS は読まない" "$OUT" '.label_counts == {must: 1, should: 1, nit: 0, question: 0, pre_existing: 0, other: 1} and .max_inline_comments == "unlimited"'
run OUT 2 bash "$FINAL" - < <(echo '{"comments": [], "label_map": {"blocker": "must", "[BLOCKER]": "nit"}}')
[ -z "$OUT" ] && ok "label_map のキーが正規化後に重複すれば入力エラー" || ng "label_map のキーが正規化後に重複すれば入力エラー"
run OUT 2 bash "$FINAL" - < <(echo '{"comments": [], "label_map": {"[]": "must"}}')
[ -z "$OUT" ] && ok "label_map の空キーは入力エラー" || ng "label_map の空キーは入力エラー"
for lm in '{"MUST": "nit"}' '{" must": "nit"}' '{"[should]": "pre_existing"}' '{"mu\u200bst": "question"}' '{"ＭＵＳＴ": "nit"}' '{"nit": "must"}' '{"nit": "question"}'; do
  run OUT 2 bash "$FINAL" - < <(echo '{"comments": [{"path": "a", "line": 1, "body": "[must] a"}], "label_map": '"$lm"'}')
  [ -z "$OUT" ] && grep -q '付け替える' "$T/last.err" \
    && ok "標準ラベルの付け替えは入力エラー: $lm" || ng "標準ラベルの付け替えは入力エラー: $lm" "$(cat "$T/last.err")"
done
cat > "$T/fc3.json" <<'EOF'
{"comments": [
  {"path": "a", "line": 1, "body": "[ must] a"},
  {"path": "b", "line": 2, "body": "[[MUST]] b"},
  {"path": "c", "line": 3, "body": "[mu\u200bst] c"},
  {"path": "d", "line": 4, "body": "[ＭＵＳＴ] d"},
  {"path": "e", "line": 5, "body": " \u200b[should] e"},
  {"path": "h", "line": 8, "body": "\u3000［must］ h"},
  {"path": "f", "line": 6, "body": "[nit] f"},
  {"path": "g", "line": 7, "body": "[blocker] g"}],
 "label_map": {"must": "must", "blocker": "must"}}
EOF
run OUT 0 bash "$FINAL" "$T/fc3.json"
check "空白・二重括弧・書式文字・全角 (括弧を含む)・前置きの空白があっても標準ラベルとして数え、恒等の対応は受け付ける" "$OUT" '.label_counts == {must: 6, should: 1, nit: 1, question: 0, pre_existing: 0, other: 0}'
mkdir -p "$T/fcdir"
run OUT 2 bash "$FINAL" "$T/fcdir"
[ -z "$OUT" ] && ok "入力がディレクトリなら入力エラー" || ng "入力がディレクトリなら入力エラー"
cp "$T/fc2.json" "$T/a=b.json"
run OUT 0 bash "$FINAL" -- "$T/a=b.json"
check "= を含むパスは -- の後に置ける" "$OUT" '.label_counts.must == 1'
before=$(ls "$TMPDIR" | grep -c '^compose-review-finalize-' || true)
run OUT 0 bash -c 'cd "$1" && bash "$2" OUTPUT_PATH=out/rel.json "$3"' _ "$T" "$FINAL" "$T/fc2.json"
[ "$OUT" = "$T/out/rel.json" ] && [ -f "$T/out/rel.json" ] && ok "相対の OUTPUT_PATH は絶対パスにして出す" || ng "相対の OUTPUT_PATH は絶対パスにして出す" "$OUT"
cp "$T/fc2.json" "$T/same.json"
run OUT 2 bash "$FINAL" OUTPUT_PATH="$T/same.json" "$T/same.json"
[ -z "$OUT" ] && cmp -s "$T/fc2.json" "$T/same.json" \
  && ok "OUTPUT_PATH が入力と同じファイルなら入力エラーにし、入力を壊さない" || ng "OUTPUT_PATH が入力と同じファイルなら入力エラーにし、入力を壊さない"
after=$(ls "$TMPDIR" | grep -c '^compose-review-finalize-' || true)
[ "$before" = "$after" ] && ok "OUTPUT_PATH を指定した回は作業ディレクトリを残さない" || ng "OUTPUT_PATH を指定した回は作業ディレクトリを残さない" "$before -> $after"

# ========== read-only ==========
[ "$(git -C "$R" rev-parse HEAD)" = "$HEAD" ] && [ -z "$(git -C "$R" status --porcelain)" ] \
  && ok "テスト後もリポジトリの HEAD と作業ツリーは変わっていない" || ng "read-only"

echo
echo "passed: $PASS / failed: $FAIL"
[ "$FAIL" -eq 0 ]
