# pr-review plugin

PR レビューを **1 つの Review として投稿** し、修正済みの過去スレッドを **resolve** する Claude Code / Codex 向けの skill 群。PR を作る前のローカルレビュー、レビューの別コンテキストへの委譲、過去のレビューからの方針の蒸留も含む。

何をレビューするか (技術観点) は、利用側のリポジトリに置く `REVIEW.md` 等で決める。plugin が持つのは手順と、書き方の既定 (重要度ラベル / ノイズ抑制 / 粒度) だけ。

## 提供 skill / command

直接呼ぶもの:

| 名前 | 用途 |
|---|---|
| [`run-pr-review`](skills/run-pr-review/SKILL.md) | PR のレビューを作成・投稿し、修正済みの過去スレッドを resolve する |
| [`run-local-review`](skills/run-local-review/SKILL.md) | PR を作る前のローカルブランチをレビューし、チャットと markdown ファイルに出す。GitHub には投稿しない |
| [`delegate-pr-review`](skills/delegate-pr-review/SKILL.md) | 作成済み PR のレビューを、実装履歴を渡さないサブエージェントか別セッションに任せ、指摘には元の会話で対応する |
| [`distill-pr-reviews`](skills/distill-pr-reviews/SKILL.md) | 期間内の merged PR のレビューとバグ修正から、`REVIEW.md` に足す候補を `proposals.md` に出す。`REVIEW.md` は編集しない |

上の skill から呼ばれるもの:

| 名前 | 用途 |
|---|---|
| [`compose-review`](skills/compose-review/SKILL.md) | レビュー方針を読み、差分からレビュー本文と指摘を作る |
| [`scan-diff-findings`](skills/scan-diff-findings/SKILL.md) | 観点別のサブエージェントで差分を調べ、別のサブエージェントで検証した指摘を返す |
| [`post-pr-review`](skills/post-pr-review/SKILL.md) | レビューを 1 つの Review として投稿する。ほかの skill や CI から直接呼んでもよい (入力: [`payload-schema.md`](skills/post-pr-review/references/payload-schema.md)) |
| [`resolve-pr-threads`](skills/resolve-pr-threads/SKILL.md) | 修正済みと確かめられた過去スレッドだけを resolve する |
| [`/pr-review-style-reference`](commands/pr-review-style-reference.md) | 重要度ラベルと書き方のガイド。利用側の指示で上書きできる |

## 導入

### ローカル Claude Code

```bash
/plugin marketplace add abeyuya/skills
/plugin install pr-review@abeyuya-skills
```

更新の受け取り方と、[apm](https://github.com/microsoft/apm) での導入は [リポジトリの README](../../README.md) を参照。

### GitHub Actions

```yaml
permissions:
  contents: read         # 差分とレビュー方針ファイルの取得
  pull-requests: write   # Review の投稿 / 過去スレッドへの返信と resolve
```

```yaml
- uses: actions/checkout@v4
  with:
    fetch-depth: 0        # 必須。compose-review が差分と指示ファイルを git で取る

- uses: anthropics/claude-code-action@v1
  with:
    claude_code_oauth_token: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}
    plugin_marketplaces: |
      https://github.com/abeyuya/skills.git
    plugins: |
      pr-review@abeyuya-skills
    prompt: |
      OWNER: ${{ github.repository_owner }}
      REPO: ${{ github.event.repository.name }}
      PR_NUMBER: ${{ github.event.pull_request.number }}
      THREAD_RESOLVE_SCOPE: all

      run-pr-review skill を呼び、上記の入力で PR レビュー一式 (方針読み込み・レビュー作成・投稿・過去スレッド resolve) を実行してください。
    claude_args: |
      --allowedTools "Read,Write,Glob,Grep,Agent,Task,Skill,Bash(gh api:*),Bash(gh pr view:*),Bash(gh run view:*),Bash(gh repo view:*),Bash(git log:*),Bash(git blame:*),Bash(git diff:*),Bash(git -c core.quotePath=false diff:*),Bash(git fetch origin:*),Bash(git fetch https://github.com/*),Bash(git show:*),Bash(git cat-file:*),Bash(git ls-remote:*),Bash(git rev-list:*),Bash(git rev-parse:*),Bash(git symbolic-ref:*),Bash(git remote:*),Bash(grep:*),Bash(sed -E:*),Bash(date:*),Bash(mkdir:*),Bash(dirname:*),Bash(jq *),Bash(bash '/home/runner/.claude/plugins/*),Bash(bash "/home/runner/.claude/plugins/*)"
```

- **checkout は必須**。無いと差分を取れずエラーで止まる。`fetch-depth: 0` も付ける (浅い clone では共通祖先が無いことがあり、履歴の取り直しに時間がかかる)。
- レビューのたびに `git fetch` するので、private リポジトリでは git の認証情報も要る。`actions/checkout` の `persist-credentials` は既定の `true` のままにする。
- **`Bash(bash '/home/runner/.claude/plugins/*)` と二重引用符の版**は、同梱スクリプトの実行に使う。許可規則は引用符も含めて文字列で照合されるので両方を並べる。パスは GitHub ホストランナーのもので、`HOME` が違う self-hosted ランナーでは書き換える。`Bash(bash:*)` は任意のコマンドを許すことになるので使わない。
- **`Bash(sed -E:*)`** は remote URL と ref 名の抽出に使う。`sed` は書き込みやコマンド実行もでき、前方一致では引数まで制限できない。外したいときは `OWNER` / `REPO` を prompt で明示する (差分は `origin` ではなく `https://github.com/...` から取るようになる)。
- PR 本体へのコメントは投稿しないので `issues: write` は要らない (`claude-code-action` 側の要件で求められることはある)。

### Claude Code のクラウドセッション

plugin を environment のセットアップスクリプトで user scope に入れておくと、どのリポジトリのセッションでも使える。

```bash
claude plugin install pr-review --marketplace abeyuya/skills --scope user -y \
  || echo "[setup] WARN: pr-review plugin install failed" >&2
```

- 0 以外で終わるとセッションが起動しないので、失敗しても 0 で終わるようにしておく。
- 結果は環境ごとにキャッシュされ、再実行されるのはスクリプトを変えたときかキャッシュが切れたときだけ。plugin を更新しても、すぐには反映されない。

### Codex

`skills/` と `commands/` を、まとめて同じ版で配置する (skill どうしが、入力の契約と同梱スクリプトで依存し合うため。`commands/` のスタイルガイドも `compose-review` が読む)。`Skill` ツールが無い環境では、`SKILL.md` を読んで現在のコンテキストで実行する。

## GitHub へのアクセス

`run-pr-review` が使える経路を実行時に選ぶ (手順の正典は [`run-pr-review`](skills/run-pr-review/SKILL.md) Step 1-2)。差分と指示ファイルは、どの経路でも git で取る。

| 経路 (`CHANNEL`) | 主な環境 | 制限 |
|---|---|---|
| `gh` | GitHub Actions、`gh auth login` 済みのローカル | なし |
| `mcp` | GitHub MCP を接続したクラウドセッション | なし |
| `gh-rest` | MCP の無いクラウドセッション (gh の GraphQL が遮断される) | 過去スレッドの resolve を見送り、その旨を報告する |

- クラウドセッションでは、gh も MCP も **セッションに追加したリポジトリにしか届かない**。対象のリポジトリを先に追加する。
- `mcp` で許可設定を書くときは、接頭辞を付けた完全なツール名を並べる (例: `mcp__github__pull_request_read`)。使う操作は、PR の一覧と読み取り・CI ログの取得・Review の投稿 (pending review の作成と submit、コメントの追加)・スレッドへの返信と resolve。名前はサーバーの登録名と版で変わるので、ツール一覧で確かめる。
- `distill-pr-reviews` は `gh` 専用で、クラウドセッションでは動かない。

## 設定

### 入力

すべて省略可。prompt に `KEY: 値` か `KEY=値` で書く。

| 入力 | skill | 既定 | 意味 |
|---|---|---|---|
| `OWNER` / `REPO` / `PR_NUMBER` | `run-pr-review` | origin と現在のブランチから決める | 対象 PR |
| `MAX_INLINE_COMMENTS` | `run-pr-review` / `run-local-review` | `unlimited` | インライン指摘の上限。超えた分は件数だけ総括に載る |
| `THREAD_RESOLVE_SCOPE` | `run-pr-review` | `all` | resolve の範囲。`all` / `own` (自分のスレッドだけ。Bot 以外で投稿するなら `SELF_LOGIN` に自分の login も渡す) / `none` |
| `BASE_BRANCH` | `run-local-review` | default branch | 比較対象。fetch はしないので、最新と比べるなら `origin/main` のように書く |
| `OUTPUT_PATH` | `run-local-review` | `/tmp/run-local-review/` 配下 | markdown の出力先 |

`delegate-pr-review` の入力は「[レビューの委譲](#レビューの委譲)」、`distill-pr-reviews` の入力は [SKILL.md](skills/distill-pr-reviews/SKILL.md) を参照。

### レビュー方針のファイル

リポジトリ root の次のファイルのうち、**最初に見つかった 1 つ** を読む。

1. `REVIEW.md` (レビュー専用。推奨)
2. `AGENTS.md`
3. `.claude/CLAUDE.md`
4. `CLAUDE.md`

`AGENTS.md` / `CLAUDE.md` にある「テストを走らせる」等の作業指示は実行せず、観点に読み替えられる範囲だけを使う。作業指示が多いリポジトリでは、`REVIEW.md` を作って方針だけを書く。

**ディレクトリ別の方針**: 変更ファイルの祖先ディレクトリにある `REVIEW.md` も、root → 親 → 子の順に読む。root に候補が無くても読む。

```text
REVIEW.md                       # 全体
apps/web/REVIEW.md              # apps/web/ 配下だけ
apps/web/src/auth/REVIEW.md     # さらに認証まわりだけ
```

- 方針は、置いたディレクトリの配下にだけ効く。親の方針は引き継がれ、矛盾する点だけ子が優先される。書式や言語は root に従う。
- 配下の `AGENTS.md` / `CLAUDE.md` と、`node_modules/` / `vendor/` 配下は読まない。
- 祖先の `REVIEW.md` は 10 個程度までが目安。読まなかったものは総括の `## レビュー観点` に載る。

**PR のレビューでは base ブランチ側の内容を読む**。PR が方針を変えても、効くのはマージ後の PR から。レビュー対象の作成者が、同じ PR で方針を緩めることを防ぐため。書き換えた方針を試すときは、作業ツリーを読む `run-local-review` を使う。

### エスカレーション

方針のファイルに、タイトルに `エスカレーション基準` を含む見出しを置くと、その下の基準に当てはまる PR を「人の確認が要る」と判定する。理由は総括の `## エスカレーション` に、判定は下の機械可読行に出る。見出しが無ければ判定しない。

- 基準は祖先の `REVIEW.md` にも置ける。root の基準に積み増され、そのディレクトリの配下に照らされる。
- 判定も base 側の基準で行う。基準の変更そのものを人に確認させたいときは、基準に「`REVIEW.md` の変更」のような項目を書いておく。
- マージは止めない。該当者をレビュアーに足す workflow は、利用側で用意する。

### CI からの機械判定

Review の本文には、次の行が HTML コメントで入る。書式・パースの規則・合格条件の例は [`machine-readable-lines.md`](skills/post-pr-review/references/machine-readable-lines.md) (後方互換を守る公開契約)。

```
<!-- AI-REVIEW-RESULT: must=0 should=1 nit=2 question=0 pre_existing=0 other=0 -->
<!-- AI-REVIEW-EXTERNAL: skill=scan-diff-findings mode=agent verify_degraded=false finders=5/5 findings=9 omitted=0 -->
<!-- AI-REVIEW-ESCALATE: escalate=1 reasons=2 -->
```

| 行 | 出る条件 | 用途 |
|---|---|---|
| `AI-REVIEW-RESULT` | 常に | ラベル別の指摘件数。required status check に使える |
| `AI-REVIEW-EXTERNAL` | `run-pr-review` では常に | 外部レビュー (下記) が縮退していないか |
| `AI-REVIEW-ESCALATE` | `run-pr-review` では、エスカレーションが要ると判定した回だけ | レビュアーの追加。行の有無ではなく `escalate=1` で判断する |

件数だけでなく、Review の `commit_id` が PR の現在の head と一致するかも確かめる。

### 外部レビューとサブエージェント

`compose-review` は、自分のレビューに `scan-diff-findings` の指摘を合わせる。`scan-diff-findings` は観点ごとにサブエージェントを起動するので、Agent ツールが要る。使えない環境 (ネスト上限 `CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH` に達している場合を含む) では同じコンテキストでの確認に縮退し、総括と `AI-REVIEW-EXTERNAL` 行で開示する。

組み込みの `code-review` は併用しない (縮退したかを判定できないため)。その視点も欲しいときは、PR を作る前に単独で実行する。

## レビューの委譲

`delegate-pr-review` は、PR を実装した会話 (A) から、実装履歴を渡さないレビュー役 (B) を起動する。B が `run-pr-review` で投稿し、A がその指摘に修正と返信で対応する。スレッドの resolve は A では行わない。

| ホスト | B | A の待ち方 |
|---|---|---|
| Claude Code (ネスト上限が 2 以上) | A のサブエージェント | ターンを終え、完了通知で再開する |
| Claude Code のクラウドセッション (ネスト上限が 1) | 別のクラウドセッション | ターンを終え、B からのメッセージで再開する |
| Codex | 履歴を渡さない subagent | 同じターンで待つ |

| 入力 | 既定 | 意味 |
|---|---|---|
| `MAX_REVIEW_ROUNDS` | `1` | 自動レビューの回数。2 以上なら、修正を push した後に再レビューする |
| `REVIEW_MODEL` | `opus` (Codex は A のモデル) | B のモデル |
| `REVIEW_EFFORT` | `medium` | B の effort |
| `REVIEW_OPTIONS` | なし | B の `run-pr-review` への追加入力 |

必要なもの:

- A がメイン会話で動いていること。
- A で `gh api` が GitHub の REST API を呼べること。
- B が権限確認で止まらないこと。クラウドでは A を auto モードで動かす (B に引き継がれる)。サブエージェントでも auto が確実。
- B で `run-pr-review` が使えること。クラウドでは「[Claude Code のクラウドセッション](#claude-code-のクラウドセッション)」のとおり入れておく。

PR を作るたびに委譲するなら、全プロジェクト共通の指示 (`~/.claude/CLAUDE.md` 等) に書いておく。

```markdown
- PR を作成したら、確認なしで `delegate-pr-review` skill を呼び、レビューを委譲する。
  委譲したレビュー用のサブエージェントの報告や完了通知、レビューセッションからの
  `[delegate-pr-review:done]` / `[delegate-pr-review:failed]`、
  またはレビューセッションについての `<child-session-event>` が届いたら、同じ skill の Phase 2 で対応する。
- 委譲した PR のイベント通知には、委譲を終えた後も、対応する前に同じ skill の
  「PR のイベント通知の扱い」を読んで従う。
```

2 つめは二重対応を防ぐためのもの。B の Review も、A が受け取る PR のイベント通知に含まれる。

## 開発

編集中の内容をそのまま動かすには、`--plugin-dir` でディスクから読ませる。`/plugin install` した版はキャッシュにコピーされたもので、ローカルの変更が反映されない。同名の plugin が入っていても `--plugin-dir` が優先される。

```bash
claude --plugin-dir plugins/pr-review
```

セッション中に編集したら `/reload-plugins` で読み直す。別のブランチで足した skill が `Unknown skill: <name>` になるのも、`--plugin-dir` で起動し直せば直る。

呼び出しの構成は次のとおり。`run-pr-review` と `run-local-review` は `compose-review` を同じコンテキストで呼び、サブエージェントは末端でだけ使う。

```text
run-pr-review / run-local-review
├─ compose-review
│  └─ scan-diff-findings
│     └─ finder / verifier    Agent ツール (+1 階層)
├─ post-pr-review             run-pr-review だけ
└─ resolve-pr-threads         run-pr-review だけ
```

スクリプトのテスト:

```bash
bash plugins/pr-review/skills/compose-review/scripts/test-scripts.sh
bash plugins/pr-review/skills/post-pr-review/scripts/test-build-review-payload.sh
bash plugins/pr-review/skills/delegate-pr-review/scripts/test-find-review.sh
python3 plugins/pr-review/skills/delegate-pr-review/scripts/test-review-lock.py
```
