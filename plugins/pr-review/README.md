# pr-review plugin

PR レビューを **1 つの Review として投稿** し、過去スレッドを安全に **resolve** するための skill 群、PR 作成前のローカルブランチを対象に AI レビューを行いチャット + markdown ファイルへ出力する skill、PR のレビューをサブエージェントか別のセッションに委譲して結果に対応する skill、およびレビューコメントの **スタイル参考ガイド** をスラッシュコマンドとしてまとめて提供する。

## 提供 skill / command

- `skills/run-pr-review`: PR レビュー一式 (PR 取得 → `compose-review` でレビュー本文生成 → 投稿 → 過去スレッド resolve) を 1 コマンドで実行する thin orchestrator skill。caller はこれを呼ぶだけで済む。
- `skills/compose-review`: PR 差分 or ローカルブランチ差分に対してレビュー本文 (`body` / `event` / `comments[]`) を生成する skill。`/pr-review-style-reference` とプロジェクト指示ファイルを読み込んでレビュー方針を決め、`post-pr-review` のスキーマに揃った JSON を **`HANDOFF_PATH` (caller が渡す書き出し先パス。省略時は `/tmp/compose-review-<UTCタイムスタンプ>-<ランダム英数字 4〜6 文字>.json`。ランダムサフィックスは同一秒の再呼び出しでの衝突回避用) にファイル書き出し**し、最終メッセージでは **「そのファイルを `Read` して続行せよ」という継続指示** を返す (caller はそのファイルを `Read` して JSON を使う)。自己完結 JSON を最終メッセージに出さないのは、それが「タスク完了」シグナルに見え、caller (orchestrator) が投稿 step を実行する前にターンを終了する停止バグを誘発するため。書き出す JSON には `body` / `event` / `comments[]` に加え、機械可読サマリ行の正典値になる `label_counts` (ラベル別件数。`MAX_INLINE_COMMENTS` で省略した指摘も含む) を含める。指摘は自前レビューを必ず行い、加えて外部レビュースキル (優先順: `code-review` (Claude Code 組み込み) → `scan-diff-findings` (本 plugin 同梱) → ホスト標準レビュースキル例 Codex `/review` → 無し) を 1 つ併用して指摘をマージする (通常は常に併用。1 つも使えなかったときだけ自前単独で、その場合は理由を総括 `body` に 1 文開示する)。`run-pr-review` / `run-local-review` のいずれからも現在コンテキストで直接 (Skill ツール経由) 呼ばれる。
- `skills/scan-diff-findings`: 差分 (ref range / ブランチ / staged / worktree) を対象に **観点別 finder の fan-out → 各 finding の adversarial verify → マージ** を行い、`path` / `line` / 要約 / 重大度 (`high` / `medium` / `low`) に正規化した findings JSON を `FINDINGS_PATH` にファイル書き出しする read-only レビュースキル。`compose-review` Step 5-2 が併用する外部レビュースキルの 1 つで、Claude Code 組み込みの `code-review` が `disable-model-invocation` によりモデルから呼べない環境でも外部レビュー併用を成立させるために用意している (後述「外部レビュースキルの併用」)。Agent ツールが使えない環境では観点リストを現在コンテキストで逐次自己適用するフォールバックを持つ。ファイル編集 / GitHub 投稿 / working tree を変える git 操作は行わない。
- `skills/post-pr-review`: レビュー本文 + インラインコメント群を 1 つの GitHub Review として投稿する。投稿経路は 3 チャネル対応 (`CHANNEL=gh` / `gh-rest`: `gh api .../reviews` の 1 コール / `CHANNEL=mcp`: GitHub MCP ツールで pending review を組み立てて submit。詳細は後述「GitHub アクセスチャネル」)。Review body には AI 自動投稿マーカーと **機械可読サマリ行** (`<!-- AI-REVIEW-RESULT: must=0 should=1 ... -->`) を自動で付与する (後述「機械可読サマリ行 (CI からの機械判定)」)。マーカー / 機械可読行の付与と件数集計は `scripts/build-review-payload.sh` (bash + jq) が機械的に行い、モデルは手で数えない (回帰テスト: `bash plugins/pr-review/skills/post-pr-review/scripts/test-build-review-payload.sh`)。
- `skills/resolve-pr-threads`: 過去のレビュースレッドのうち修正済みのものだけを `resolveReviewThread` で resolve する。`THREAD_RESOLVE_SCOPE` (`all` / `own` / `none`) で範囲を制御。gh の REST だけが使える環境 (`CHANNEL=gh-rest`) では resolve を見送り、見送ったことを報告する。
- `skills/run-local-review`: 現在のローカルブランチを対象に PR 作成前の AI レビューを行い、結果を **チャット + markdown ファイル** に出力する thin orchestrator skill (GitHub 投稿は行わない)。レビュー本文生成は `compose-review` に委譲する点で `run-pr-review` と対称で、両者とも sub-agent を立てず現在コンテキストで `compose-review` を直接呼ぶ。
- `skills/distill-pr-reviews`: 期間内 merged PR のレビューコメント (AI 自動投稿 + 人間レビュー両方) を集約し、REVIEW.md に追記する価値のある指摘候補を `proposals.md` として出力する skill。一般的なレビュー観点 (レビュアーが REVIEW.md なしでも指摘するもの) は重要度を下げ (出典から固有の文脈を読み取れなければ採用候補にせず、`[汎用観点]` 付きの保留 / 棄却に降格する)、プロジェクト固有の観点 (ドメインの不変条件 / モジュール境界 / 社内 API の落とし穴 / 命名・用語の規約等) を重点的に抽出する。バグ修正PR (fix型title / bugラベル / revert 等で検知) の修正diffも抽出源にし、コメントの付かない hotfix からも再発防止のレビュー観点を抽出する (`MAX_BUGFIX_DIFFS` で diff 取得上限を制御)。信号収集はスクリプト、最終的な採否分類 (`accept` / `hold` / `reject`) とクラスタリングと配置先決定は AI が行う。各候補には **配置先 REVIEW.md** (root / `apps/web/REVIEW.md` 等のディレクトリ別) を付けて振り分け、配置先ごとにそのまま追記できる断片 (`review-md/<dir>/REVIEW.md`) も出力する (既存 REVIEW.md の配置に寄せるため default branch の tree を 1 コール取得する。**中身は読まない**)。read-only で REVIEW.md 編集 / PR 作成は行わない。**収集スクリプトが `gh` CLI に依存するため gh チャネル専用** (gh が使えない環境では動かない。後述「GitHub アクセスチャネル」参照)。
- `skills/delegate-pr-review`: 作成済み PR を **実装履歴を渡さないレビュー役に委譲** し、元の会話で指摘の検討・修正・push・返信まで行う skill。Codex は新規コンテキストの subagent の結果を待ち、Claude はネスト起動が使える環境ではサブエージェント、クラウドでは別セッションから完了通知を受ける (後述「レビューの委譲」)。
- `commands/pr-review-style-reference`: `/pr-review-style-reference` で呼び出す **スタイル参考ガイド** (重要度ラベル / ノイズ抑制 / 粒度ガイド / 重複回避 / CI 扱い)。レビューコメントの書き方・体裁が対象で、技術観点 (何を見るか) は対象外。`compose-review` から内部的に呼ばれる。

レビュー方針は caller (ユーザー) に委ねる前提。本スタイル参考ガイドは「そのまま採用 / 上に caller のカスタム指示を重ねる / 採用せず無視する」のいずれの使い方も可能。技術観点 (何をレビューするか) は caller 側で別途指定する想定。

## 外部レビュースキルの併用 (自前レビュー + 外部スキル → マージ)

`compose-review` は **自前レビューを必ず行った上で**、ホストの外部レビュースキルを **優先順で 1 つ** 併用し、両者の指摘をマージする (重複は同一 `path:line` + 同主旨で 1 件に集約、重要度競合は高い方を採用)。両 orchestrator が `compose-review` を現在コンテキストで直接呼ぶ前提に統一されているため、**外部スキル併用は通常常に実施**され、外部スキルが 1 つも使えないときだけ自前単独になる。

優先順位:

1. `code-review` (Claude Code 組み込み) — 選ぶ条件と、使えないときの扱い (手動併用を含む) は [`skills/compose-review/SKILL.md`](skills/compose-review/SKILL.md) Step 5-2「`code-review` の呼び出し可能性判定」を参照。
2. `scan-diff-findings` (本 plugin 同梱) — **リポジトリ / ユーザー管理下の、モデル呼び出し可能なレビュースキル**の枠。1 が使えない環境での正規経路で、「観点別 finder の fan-out → adversarial verify → マージ」構成を持つ。Agent ツールが無い環境でも現在コンテキストでの逐次自己適用にフォールバックするため、1 の失敗モード (Agent 依存 / `disable-model-invocation`) を引き継がない。caller 側リポジトリに同等の read-only レビュースキルがあればそれを使ってもよい (その場合も `disable-model-invocation` は付けない。付けるとモデルから呼べず、解決順 2 が黙って不成立になる)。
3. ホスト coding agent の標準レビュースキル (例: Codex の `/review`) — 環境依存で存在しないことが多く、当てにはしない。
4. いずれも無ければ自前レビュー単独。**この場合 `compose-review` は「外部レビュー未併用」の事実と理由を総括 `body` (`## 総合判断` 末尾) に 1 文記載する** (黙って自前単独へ退化しない)。

`compose-review` は 5-2 の結末を **機械可読フィールド `external_review`** (8 キー固定: `{"skill": "scan-diff-findings"|"code-review"|…|"none", "mode": "agent"|"partial"|"inline"|"empty"|"external"|null, "verify_degraded": true|false|null, "finders": N|null, "finders_expected": N|null, "findings": N, "omitted": N, "reason": "…"|null}`。正典は [`skills/compose-review/SKILL.md`](skills/compose-review/SKILL.md) Step 6) としてハンドオフ JSON に必ず含める。人間向けの開示文 (総括 `body`) と機械向けの `external_review` の両方を必須にしているのは、開示が prose だけだと 1 文の書き漏らしで「黙って退化していた」状態に戻るため。`run-pr-review` は Step 6 の報告に、`run-local-review` は markdown ヘッダと報告にこの値を必ず載せる。

- `skill == "none"` → 外部レビュー未併用。
- `mode == "inline"` → 外部レビューが、同じモデルが同じ会話を引き継いで行う自己レビューになった (`scan-diff-findings` が Agent ツール不可で逐次自己適用にフォールバックした、または `code-review` が fan-out せずに実行された。自前レビューとの独立性が限定的)。
- `mode == "partial"` (`scan-diff-findings` は `finders < finders_expected`、`code-review` は起動した finder の一部の結果が戻らなかった回) → fan-out したが一部の観点の結果しか得られなかった (網羅性が限定的)。
- `mode == "empty"` → 外部スキルは応答したが「対象差分なし」を返した (scope 不一致で実質未併用)。
- `verify_degraded == true` → 外部スキルの verify が全件成立しなかった、または走らなかった (指摘は未検証)。
- 上記の縮退は総括 `body` の開示対象。**`mode == "agent"` (かつ verify 正常) と `mode == "external"` (かつ `verify_degraded != true`) は開示不要** — `"external"` は `code-review` / Codex `/review` 等が `fanout` 相当の内訳を返さないだけで縮退ではないため。`code-review` (手動併用を含む) の `mode` / `verify_degraded` は、呼ぶ前の条件ではなく、実際に fan-out / verify したかで決まる (規則は [`skills/compose-review/SKILL.md`](skills/compose-review/SKILL.md) Step 5-2「`code-review` の結果の分類」)。

PR 経路では `run-pr-review` が `external_review` を `post-pr-review` に転送し、Review body に `<!-- AI-REVIEW-EXTERNAL: skill=… mode=… verify_degraded=… finders=n/m findings=n omitted=n -->` の 1 行として埋め込まれる。これにより GitHub 上にも機械可読な痕跡が残り、CI は総括本文の prose を読まずに「外部レビューが併用されたか / 縮退したか」を判定できる (詳細は `post-pr-review` の [`references/machine-readable-lines.md`](skills/post-pr-review/references/machine-readable-lines.md) の「外部レビュー行 (`AI-REVIEW-EXTERNAL`)」節)。

外部レビュースキルは **read-only** で呼ぶ (投稿 / 自動修正フラグは付けない。`code-review` なら `--comment` / `--fix` を付けない)。`REVIEW.md` 等のプロジェクト方針は `code-review` / ホスト標準スキルには渡さない (scope 引数専用で free-text 非対応) が、`scan-diff-findings` は `EXTRA_FOCUS` で観点を free text で受け取れる。いずれの経路でも最終的なラベル付け・正規化は `compose-review` 側の責務。

### 呼び出し構成とネスト深さ

sub-agent はネスト起動できる (既定でメイン会話から 3 階層まで。`CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH` で変更可)。本 plugin の呼び出し構成と、各段が消費する深さは次のとおり:

```text
run-pr-review / run-local-review    (caller のコンテキスト)
└─ compose-review                   Skill ツール。同一コンテキスト (深さを消費しない)
   └─ scan-diff-findings            Skill ツール。同一コンテキスト (深さを消費しない)
      └─ finder / verifier          Agent ツール。+1 階層。末端 (さらに sub-agent を起動しない)
```

- メイン会話から呼べば 1 階層しか使わない。caller 自身が sub-agent の中から呼んでもよい。
- ネスト上限に達した階層で呼ばれた場合、Agent が使えないため `scan-diff-findings` は現在コンテキストでの逐次自己適用に縮退し、`external_review.mode=inline` として開示される。
- orchestrator が `compose-review` を sub-agent ではなく直接呼ぶのは fan-out のためではない。理由は次の 3 つ:
  1. background 化されると結果を同期的に受け取れず、投稿前 / 出力前に停止しうる。
  2. 手動 `/code-review` の findings を同じコンテキストで採用する運用 (後述「`code-review` を自動で併用できない場合」) が成立しなくなる。
  3. Agent を持たない caller / ホストでも同じ手順で動く。

### `code-review` を自動で併用できない場合

`code-review` を呼べるかどうかの判定 (`disable-model-invocation` を持つ版・環境の扱いを含む)、選ぶ条件、使えないときに `/code-review` を先に手で実行してその findings を併用する手順は、[`skills/compose-review/SKILL.md`](skills/compose-review/SKILL.md) Step 5-2「`code-review` の呼び出し可能性判定」を正典とする。

## caller プロジェクトのレビュー方針の置き方

`compose-review` (`run-pr-review` / `run-local-review` のいずれからも現在コンテキストで直接呼ばれる) は **リポジトリ root の以下のファイルを自動で読み込む** (この順で最初に見つかった 1 つだけ):

1. `REVIEW.md` — レビュー専用の最上位指示 (推奨)
2. `AGENTS.md` — agent 全般向けの fallback
3. `.claude/CLAUDE.md` — Claude Code 全般向けの fallback (`.claude/` 配下に置く流儀)
4. `CLAUDE.md` — Claude Code 全般向けの fallback (リポジトリ root に置く流儀)

個別ファイルパスを skill 引数で渡す方式は持たない。Claude Code 全般指示が `.claude/CLAUDE.md` と `CLAUDE.md` の両方に存在する場合は `.claude/CLAUDE.md` のみが採用される (連結はしない)。

### ディレクトリ別方針 (monorepo 向け)

root の共通方針に加え、**変更ファイルの祖先ディレクトリにある `REVIEW.md`** が root → 親 → 子の順に読み込まれる。パッケージごとに方針を分けたい monorepo では、root を触らずに各ディレクトリへ `REVIEW.md` を置けばよい。

```text
REVIEW.md                       # 全体共通
apps/web/REVIEW.md              # apps/web/ 配下
apps/web/src/auth/REVIEW.md     # 認証まわり
apps/api/REVIEW.md              # apps/api/ 配下
```

- `apps/web/src/auth/login.ts` の指摘 → root → web → auth の方針を適用
- `apps/api/src/users.ts` の指摘 → root → api を適用 (web / auth は適用しない)

補足:

- 各方針は **出典ディレクトリの配下にだけ** 適用される。親の方針は子に継承され、矛盾する論点だけ子が優先される。
- レビュー全体の書式・言語・総括の構成は root の共通方針に従う。
- 階層探索の対象は `REVIEW.md` だけ (配下の `AGENTS.md` / `CLAUDE.md` は読まれない)。`node_modules/` / `vendor/` 配下も読まれない。
- `エスカレーション基準` 見出しは各階層に置ける。root の基準は差分全体、`apps/web/REVIEW.md` の基準は `apps/web/` 配下に照らされ、どれか 1 件でも該当すれば `escalate: true` になる。
- 読み込む方針が多すぎるとコンテキストを圧迫するため、祖先の `REVIEW.md` は **10 個程度まで** が目安。超えた分は総括 `body` の `## レビュー観点` に「方針として不採用」として開示される。
- 実際に読み込んだ指示ファイルは、総括 `body` 末尾 (`## 良かった点` の後) の `## レビュー観点` セクションに出典として一覧される (PR モードはレビューした head のパーマリンク。`## 良かった点` から末尾までを切り出している caller は、このセクションで区切るよう更新が必要)。同セクションには自前レビューが採用した観点と、併用した外部レビュースキル (`scan-diff-findings` なら起動した観点スラッグ) の観点も並ぶ。
- root に候補が無く配下の `REVIEW.md` だけを置いた場合も動く。**この構成の monorepo は、これまで「方針なし」だったものが読まれるようになる**点に注意。
- `distill-pr-reviews` はこの階層に合わせて、過去 PR から蒸留したレビュー観点を配置先 `REVIEW.md` ごとに振り分けて提案する (root は横断ルールのみ)。

### `AGENTS.md` / `.claude/CLAUDE.md` / `CLAUDE.md` を fallback として使う際の注意

`AGENTS.md` / `.claude/CLAUDE.md` / `CLAUDE.md` はもともとレビュー専用ではなく、`claude /init` が生成する雛形には「テストを必ず走らせる」「lint をかける」「編集後に X を実行する」等の **アクション指示** が含まれることが多い。本 plugin (`compose-review`) は read-only レビュー専念で、これらのアクション指示は **実行しない** (レビュー観点に翻訳できる範囲のみ参照する) ように `compose-review` Step 3 で明示的に防いでいるが、念のため次のいずれかを推奨する:

- レビュー方針として意図されていないアクション指示が多い場合は、リポジトリ root に **`REVIEW.md` を新規作成** してレビュー方針だけを書き、`AGENTS.md` / `.claude/CLAUDE.md` / `CLAUDE.md` は読まれないようにする (上記優先順で `REVIEW.md` が最優先)。
- `AGENTS.md` / `.claude/CLAUDE.md` / `CLAUDE.md` 内でレビュー専用セクションを設けて他から分離する。

## `post-pr-review` を他から呼ぶ場合

`skills/post-pr-review` は **「レビュー本文を受け取って GitHub Review として 1 つの Review として投稿する」専用の投稿 skill** として、`run-pr-review` 経由だけでなく外部 skill / 外部ワークフロー / 人手起動からも直接呼べる設計になっている (投稿経路は `CHANNEL=gh|mcp|gh-rest` の 3 チャネル対応。後述「GitHub アクセスチャネル」参照)。「レビューを書く」フェーズと「レビューを投稿する」フェーズを分離したい場合、書く側 (別 skill / 別エージェント / 人) が下記 Payload を生成して post-pr-review に流し込めばよい。

Payload (caller が渡す JSON 相当) の概要:

- `body` (string, 必須): 総括コメント本文。AI 自動投稿マーカーと機械可読サマリ行は skill 側で自動 prepend するため caller は付けない。
- `event` (literal `"COMMENT"`, 必須): `APPROVE` / `REQUEST_CHANGES` は禁止。
- `comments` (array, 必須・空配列可): インライン指摘の配列。各要素は単一行 (`path` / `line` / `side` / `body`) または複数行範囲 (上に加えて `start_line` / `start_side`)。
- `commit_id` (string, 任意): head commit の SHA。force-push / rebase での行ズレ防止に推奨。CI が「head SHA に対するレビューか」を review の `commit_id` で判定する運用では常に渡す。
- `label_counts` (object, 任意): ラベル別指摘件数 (`{"must":1,"should":2,...}`)。機械可読サマリ行の件数の正典値になる。省略時は `comments[]` の先頭ラベルから skill 側が集計する。

詳細なスキーマ・呼び出し経路 (Skill ツール経由 / prompt 経由) は [`skills/post-pr-review/SKILL.md`](skills/post-pr-review/SKILL.md#public-payload-interface) を参照。インライン指摘本文の規約 (`[must]` / `[should]` 等の重要度ラベル) は本 skill では規定せず caller のレビュー方針に従う想定で、当 plugin 既定の体裁は `/pr-review-style-reference` を参考にできる。

## 機械可読サマリ行 (CI からの機械判定)

`post-pr-review` は投稿する Review の `body` に、ラベル別指摘件数の **機械可読サマリ行を必ず 1 行埋め込む** (指摘 0 件でも省略しない)。「AI レビュー済みかつブロッキング指摘なし」を CI の required status check で判定する用途を想定した **公開契約** で、正典は [`skills/post-pr-review/references/machine-readable-lines.md`](skills/post-pr-review/references/machine-readable-lines.md)。

```
<!-- AI-REVIEW-RESULT: must=0 should=1 nit=2 question=0 pre_existing=0 other=0 -->
```

- **HTML コメント**なので人間向け表示は汚さないが、REST API (`GET /repos/{owner}/{repo}/pulls/{pull_number}/reviews`) が返す review の `body` には残るので正規表現でパースできる (例: `AI-REVIEW-RESULT:.*?must=(\d+)\s+should=(\d+)`。**係留キー `AI-REVIEW-RESULT` を必ず前置する** — 省くと body 中のプレーンな `must=0 should=0` にもマッチし、サマリ行が無い review を「レビュー済み」と誤判定する)。
- 挿入位置は AI 自動投稿マーカーの直後 (区切り線 `---` の前) に固定。キーは 6 つを固定順で常に全出力し、値は 0 以上の整数。
- 件数の正典は caller から渡される `label_counts`。`run-pr-review` 経路では `compose-review` が **`MAX_INLINE_COMMENTS` で省略した指摘も含めた** 件数を算出して引き回すため常に正確。`label_counts` が無い場合は `post-pr-review` が `comments[]` の先頭ラベルから集計する (省略分は数えられないため個々の件数は実際より小さくなりうる。安全側に倒れるのは **「`must=0` かつ `should=0`」という複合条件**のみで、`should` 単独では倒れない — 例えば `MAX_INLINE_COMMENTS=1` で `[must]` 1 件 + `[should]` 2 件なら結果は `must=1 should=0` になるため、`should` 単独の条件を組むと実在する should 指摘を「なし」と扱ってしまう)。
- 標準 5 ラベル以外 / ラベル無しの指摘は `other` に合算する。ラベル体系を独自定義している caller は、`label_counts` で標準ラベルへマッピングして渡す (でなければ CI 側の合格条件に `other=0` も加える)。
- CI が「PR の現在の head SHA に対するレビューか」を判定する場合は review の `commit_id` を head SHA と比較する。`post-pr-review` は `COMMIT_ID` が渡されたときだけ `commit_id` を送るため (未指定時は GitHub が投稿時点の最新 commit を採用)、`run-pr-review` は取得済みの `headRefOid` を常時転送する。
- caller が `EXTERNAL_REVIEW` を渡した場合、サマリ行の直後に **外部レビュー行** も 1 行埋め込まれる。こちらは「レビュー体制が健全だったか (外部レビューを併用できたか / 縮退したか)」を機械判定するための行で、`run-pr-review` 経路では常に付く。

  ```
  <!-- AI-REVIEW-EXTERNAL: skill=scan-diff-findings mode=agent verify_degraded=false finders=5/5 findings=9 omitted=0 -->
  ```

  `skill=none` / `mode=inline|partial|empty` / `verify_degraded=true` はレビュー体制の縮退シグナル (前述「外部レビュースキルの併用」参照)。パース時は `AI-REVIEW-RESULT` と同様に係留キーを前置する。

- caller が `ESCALATION` を渡した場合、外部レビュー行の直後に **エスカレーション行** も 1 行埋め込まれる。「この PR は重要な判断 (仕様 / 挙動 / 設計) を含むので第三者の確認が要る」と `compose-review` が判定したかを機械判定するための行。

  ```
  <!-- AI-REVIEW-ESCALATE: escalate=1 reasons=2 -->
  ```

  `escalate` は `1` / `0`、`reasons` は理由の **件数** (人間向けの理由本文はレビュー本文の `## エスカレーション` セクションに出る)。用途は **CI が該当者をレビュアーに追加するためのルーティング**で、マージをブロックするゲートではない (`event` は常に `COMMENT`)。required status check にするかは利用側の判断。

  **判定基準は当 plugin 側に持たない** — `compose-review` はプロジェクト指示ファイル (root は `REVIEW.md` / `AGENTS.md` / `.claude/CLAUDE.md` / `CLAUDE.md` の優先順で最初の 1 つ、加えて変更パスの祖先の `REVIEW.md`) に **見出しタイトルが `エスカレーション基準` を含むセクション** があるときだけ判定し、そのセクション配下の記述だけを基準として扱う (各階層の基準は積み増され、それぞれの配下の変更に照らされる) (opt-in の閾値を自由文の解釈に委ねると、`CLAUDE.md` によくある「破壊的変更は相談して」の一文でこの機能を使う気のないリポジトリまで判定が走ってしまうため)。**opt-out = 見出しを置かない**。見出しが無い利用側では判定を行わず `escalate: false` になり、`run-pr-review` は **`escalate: true` の回だけ `ESCALATION` を転送する**ため **この行自体が出ない** (= 従来と同じ出力)。したがって CI が見るべきは `escalate=1` の存在だけで、行が無い状態は「エスカレーション不要」と「基準が無く判定なし」の両方を含む。**本行は常在しないため、パースは body 冒頭のマーカー行から最初の `---` までの範囲に限る** (総括本文中のフォーマット例を拾わないため)。利用側は (1) プロジェクト指示ファイルへの `## エスカレーション基準` セクションの記述、(2) この行をパースしてレビュアーを追加する workflow を自前で用意する (誰をアサインするかはプロジェクト固有なので plugin 側では行わない)。

## 重要度ラベル

インライン指摘は以下のいずれかのラベルで開始する (詳細は `/pr-review-style-reference`):

- `[must]` 不具合・脆弱性。マージ前対応必須。
- `[should]` 設計・保守性で強く推奨される改善。放置すると次の修正で `[must]` 化する蓋然性が高いもの。
- `[nit]` 軽微・好み寄り。実装者が無視してよい。
- `[question]` 質問。実装者の意図確認のみで修正要求ではない。
- `[pre_existing]` 本 PR で導入されたものではない既存バグ。マージ判断には影響させない。

## GitHub アクセスチャネル (gh / GitHub MCP / gh の REST のみ)

GitHub API 操作 (PR メタ取得 / CI ログ / reviewThreads / Review 投稿 / スレッド resolve) は実行環境によって使える経路が異なるため、`run-pr-review` は実行時にチャネルを検出して選ぶ (`CHANNEL=gh|mcp|gh-rest`)。gh と GitHub MCP ツールは**対等な正規チャネル**であり、どちらか一方への決め打ちはしない。どちらも使えず gh の REST だけが通る環境では、resolve を除いて REST で進める縮退チャネル `gh-rest` を使う:

| 環境 | gh (REST) | gh (GraphQL) | GitHub MCP ツール | 選ばれる `CHANNEL` |
|---|---|---|---|---|
| GitHub Actions (claude-code-action) | ✅ (`github_token` で動く) | ✅ | ❌ 通常無い | `gh` |
| ローカル Claude Code | ✅ (`gh auth login` 済みなら) | ✅ (同左) | △ 接続していれば有る | `gh` (gh が使えず MCP を接続していれば `mcp`) |
| Claude Code のクラウドセッション (web / remote) | ✅ (プロキシ経由で届く) | ❌ HTTP 403 (`GitHub GraphQL is not available from Claude Code sessions`) | △ 接続していれば有る | `mcp` (MCP が無ければ `gh-rest`) |

クラウドセッションでは、gh の REST も GitHub MCP も **セッションに追加したリポジトリにしか届かない**。追加していないリポジトリの PR には gh でも MCP でも届かず、チャネル解決か後続 step のどこかで失敗するので、先にそのリポジトリをセッションに追加する。

gh チャネルは REST (`gh api repos/...` / Review 投稿 / CI ログ) と GraphQL (`gh pr view` / reviewThreads の取得 / スレッドへの reply・resolve) の両方を使う。クラウドセッションのように REST だけが通る環境で gh を選ぶと、reviewThreads の取得や resolve が途中で失敗する。そのため gh を選ぶ条件は「REST と GraphQL の両方が通ること」にしている。

REST だけが通り MCP も無いときは `gh-rest` を選ぶ。GraphQL を使っていた箇所は次の REST に置き換える (手順の正典は `run-pr-review` Step 2):

| 用途 | `gh` (GraphQL) | `gh-rest` (REST) |
|---|---|---|
| PR メタ (title / body / head・base) | `gh pr view --json` | `gh api repos/{o}/{r}/pulls/{n}` |
| 既存スレッド (重複指摘の抑制用) | `reviewThreads` | `gh api repos/{o}/{r}/pulls/{n}/comments` を `in_reply_to_id` でスレッドにまとめる |
| CI 状態とログ | `statusCheckRollup` / `gh run view --log` | `commits/{sha}/check-runs` + `commits/{sha}/status` / `actions/jobs/{job_id}/logs` |
| Review 投稿 | (もともと REST) | `gh` と同じ `POST .../pulls/{n}/reviews` |
| 過去スレッドへの返信と resolve | `addPullRequestReviewThreadReply` / `resolveReviewThread` | **見送る** (REST に resolve が無い。返信だけ残すと「resolve します」と書いたスレッドが畳まれずに残るので、返信もしない) |

`gh-rest` で見送るのは resolve だけで、レビューの投稿までは行い、見送ったことを `run-pr-review` の報告に明記する。MCP があれば MCP を優先する。

チャネル解決手順は `run-pr-review` Step 1-2 を正典とし (gh の REST probe `gh api repos/<OWNER>/<REPO>` と GraphQL probe `gh api graphql` (repository 起点の最小クエリ) が両方とも成功すれば `gh` → そうでなければ MCP ツールの有無 → REST probe が成功し GraphQL probe が `GitHub GraphQL is not available` の 403 で失敗していれば `gh-rest` → どれにも当たらなければエラー)、`run-pr-review` が 1 回だけ解決して `post-pr-review` / `resolve-pr-threads` へ `CHANNEL` として転送する。各 skill を単独で呼ぶ場合は skill 側が `run-pr-review` Step 1-2 と同じ手順で自力解決する (手順の全文は各 skill には再掲せず正典を参照)。

SKILL.md に書いた GitHub MCP のツール名 (`pull_request_read` など)・method・引数名は、GitHub 公式 MCP サーバー (github-mcp-server) の執筆時点の名前を例として書いたもの。ツールの完全な名前の接頭辞 (`mcp__<サーバーの登録名>__`) は MCP の接続のしかたで、ツール名や引数はサーバーのバージョンで変わるため、SKILL.md の手順には接頭辞を書かず、実行時にセッションのツールの schema で確かめさせている (正典は `run-pr-review` Step 1-2「MCP ツール名の扱い」)。名前が変わっても skill の修正を待たずに動き、「GitHub に書き込まない」等の禁止も名前の一覧ではなく目的で決まる。

クラウドセッションの GraphQL 403 の応答本文は、代わりに CCR 専用の REST ルート (`GET /repos/{owner}/{repo}/pulls/{n}/ccr/review_threads` / `POST /repos/{owner}/{repo}/pulls/{n}/ccr/comments/{comment_id}/resolve` 等) を案内する。本 plugin は `gh-rest` でもこれを使わず、resolve を見送る (resolve したいときは MCP を使う)。理由は次の 3 つ:

- 公開ドキュメントが無く、エラー応答の中でしか案内されていない (Claude Code のプロキシ固有で、仕様が予告なく変わりうる)。
- `ccr/review_threads` の返り値はスレッドごとの `resolved` / `outdated` / `path` / `line` / `comment_ids` だけで、スレッドの node ID・コメントの author・本文を含まない。`resolve-pr-threads` の判定 (`THREAD_RESOLVE_SCOPE=own` の author 判定、指摘内容と現在のコードの突き合わせ) に使うには REST でコメントを引き直して突き合わせる必要があり、resolve もコメント ID 起点の別手順になる。gh / MCP と並ぶ resolve の 3 本目の手順を、仕様の保証が無いまま抱えることになる。
- resolve は過去の指摘を畳む後片付けで、見送ってもレビューの投稿は止まらない。見送ったことは報告に出るので、MCP を接続して `resolve-pr-threads` を単独で実行するか、人が resolve すればよい (`run-pr-review` ごと再実行すると Review が重複する)。

例外は `distill-pr-reviews`: 収集ロジックが bash スクリプト (`scripts/collect-signals.sh`) にあり、bash からは MCP ツールを呼べないため **gh チャネル専用** (gh が使えない環境では実行できない)。PR 一覧 (`gh pr list`) と PR 詳細の取得が GraphQL なので、gh の REST だけが通るクラウドセッションでも実行できない。

なお PR 差分と指示ファイルの取得 (`compose-review`) は **pure-git (read-only fetch + `git diff` / `git show`) が主経路** で、どちらのチャネルにも依存しない。ただし git が使えない / head object を fetch できない環境では `gh` 経路に degrade する (詳細は `compose-review` Step 3 / Step 4)。変更ファイル一覧・祖先 `REVIEW.md` の列挙・指示ファイルの全文取得と `エスカレーション基準` 見出しの検出・「参照した指示ファイル」のリンク描画・件数上限の適用と `label_counts` の集計は、入力で結果が決まる処理なので bash + jq スクリプト (`skills/compose-review/scripts/`) に切り出してある (`gh` 経路への degrade もスクリプトが行う)。スクリプトのテストは `bash plugins/pr-review/skills/compose-review/scripts/test-scripts.sh` で実行できる (一時 git リポジトリと `gh` のスタブで検証する)。

## レビューの委譲 (`delegate-pr-review`)

開発した会話 (A) が作った PR を、実装履歴を渡さないレビュー役 (B) に `run-pr-review` でレビューさせ、投稿された Review に A が対応する。手順の正典は [`skills/delegate-pr-review/SKILL.md`](skills/delegate-pr-review/SKILL.md)。ホストごとの起動・結果取得と、[検証後の対応](skills/delegate-pr-review/references/respond-to-review.md) を分けている。

### Codex

履歴を渡さない subagent の起動と最終結果の取得が必要。`collaboration.spawn_agent` の場合は `fork_turns: "none"` と明示した `model` を使い、A が同じターンで結果を待つ。B には対象 PR・head SHA・依頼 ID・スキルの絶対パスと、FETCH_HEAD を共有しない専用の Git 領域を渡す。モデルは指定があればそれを使い、なければ A のモデルを明示する。

B は `EXPECTED_HEAD_SHA` と `DELEGATION_ID` を指定して `run-pr-review` を実行する。同じホストでは PR ごとの共有ロックで別チャットからの重複起動を防ぐ。Review 本文の依頼マーカーで投稿を識別し、投稿後に中断しても同じ依頼の Review を再投稿しない。結果は [JSON schema](skills/delegate-pr-review/references/result.schema.json) に従い、投稿確認済み・未投稿の失敗・対象 SHA の更新・成否不明を区別する。A も GitHub で帰属と現在の SHA を検証してから対応する。

Codex に `Skill` ツールが無い場合は、`SKILL.md` を読み現在コンテキストで実行する。更新時は `delegate-pr-review` の `references/` と、`EXPECTED_HEAD_SHA` / `DELEGATION_ID` に対応した同じ版の `run-pr-review`・`post-pr-review` を配置する。インストール済みの旧版に Codex 未対応の停止節がある場合は、そのエントリポイントも更新する。

別チャットによる非同期運用と `codex exec` 経路は未実装。A のターン終了後の自動再開は保証せず、待機が中断した場合は agent ID と状態の保存先を報告する。詳細は [Codex 手順](skills/delegate-pr-review/references/codex-subagent.md) を参照。ロックの同時実行・所有者確認は `python3 plugins/pr-review/skills/delegate-pr-review/scripts/test-review-lock.py` で検証できる。

### Claude

ネスト起動が使える環境ではサブエージェント、クラウドでは別セッションに委譲する。[Claude 手順](skills/delegate-pr-review/references/claude-sessions.md) を使う。

```text
A: PR 作成 → delegate-pr-review → B を起動
B: run-pr-review で Review を投稿 → 投稿した Review の ID を A に知らせる (最後の報告 / send_message)
A: 指摘を検討・修正・push・スレッドに返信 (MAX_REVIEW_ROUNDS が残っていれば B に再レビューを依頼)
   ※ A が対応するのは B が知らせた ID の Review だけ (Review の webhook や PR モニタの通知では始めない)
A: 再レビューを依頼しないなら終える (クラウド経路では用済みの B をアーカイブする)
```

### 経路

B の起動のしかたは 2 通りある。サブエージェントのネスト起動が使えるならサブエージェント経路、使えないクラウドセッションならクラウド経路を使う。経路の決め方の正典は [Claude 手順](skills/delegate-pr-review/references/claude-sessions.md) Phase 1 Step 1-1。

| | サブエージェント経路 | クラウド経路 |
|---|---|---|
| 主に使う環境 | ネスト上限 (`CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH`) が 2 以上 (未設定なら既定の 3) のローカル CLI / デスクトップアプリ等 | ネスト上限が 1 のクラウドセッション (Claude Code on the web) |
| B | A のサブエージェント (Agent ツールで background 起動。専用の worktree で動く) | 別のクラウドセッション (`claude-code-remote` MCP の `create_session`) |
| B → A の報告 | B の最後の報告の 1 行目。完了通知とともに届く | `send_message` |
| 再レビュー・やり直しの依頼 | 依頼のたびに新しい B を起動する (B の worktree は B の終了とともに片付くため) | 同じ B に `send_message` |
| B の異常終了の通知 | 完了通知 | `<child-session-event>` |
| 用済みの B | 何もしない | `archive_session` でアーカイブ |

サブエージェント経路を優先するのは、B の起動と A への報告が Agent ツールで完結し、セッション間のメッセージ・B のアーカイブ・B 用の環境のセットアップが要らないため。ネスト上限が 1 の環境でクラウド経路を使うのは、B の `run-pr-review` が外部レビュー (`scan-diff-findings` 等) で観点別のサブエージェントを起動するため (上の「呼び出し構成とネスト深さ」)。B が A のサブエージェントだとそれは 2 階層目になり、上限が 1 では外部レビューが同じコンテキストでの逐次自己適用に縮退する。執筆時点のクラウドセッションは、上限が 1 に設定されている。上限が 1 でクラウド経路のツールも無い環境では、縮退を承知でサブエージェント経路を使う (縮退は Review 本文に開示される)。

B を専用の worktree で動かすのは、`run-pr-review` が作業ツリーを読まない (PR の head を fetch して読む) ので A と共有する必要が無く、共有すると、レビュー中も作業を続ける A と B の `git fetch` が同じ `FETCH_HEAD` を書き換え合うため。

### 必要なもの

- **A がメイン会話で動いていること**: A がサブエージェントだと、A がターンを終えた時点で A も終わり、B の報告で A が起こされない。
- **どちらかの経路のツールがあること**: サブエージェント経路は Agent ツール、クラウド経路は `claude-code-remote` MCP の `get_session` / `create_session` / `send_message`。どちらも無い環境では委譲しない。B のアーカイブに使う `archive_session` が無ければ、アーカイブだけを飛ばす。`claude-code-remote` MCP は公開ドキュメントに載っていないツールなので、仕様が変わる可能性がある。
- **B が権限確認で止まらないこと**:
  - サブエージェント経路: A を auto モードで動かすのが確実。承認を求めるモードでも、B の権限確認が A のセッションに出る版 (執筆時点のドキュメントの記述) で、ユーザーがその場で答えられるなら委譲できる。版によっては、background のサブエージェントは事前に承認されていないツールを確認なしで拒否する (詳細と出典は [Claude 手順](skills/delegate-pr-review/references/claude-sessions.md)「前提」)。
  - クラウド経路: A が auto モード (または bypassPermissions) で動いていること。B の permission mode は A から引き継がれる。A が操作のたびに承認を求めるモードだと、B は誰も見ていないところで承認待ちのまま止まる。
  - どちらでも、事前許可の無いツールを拒否するモード (dontAsk 等) では、B はレビューに要るツールを使えずに失敗する。
- **B で `run-pr-review` が使えること**: B で `run-pr-review` が見つからなかったときは、B が `[delegate-pr-review:failed]` を A に知らせる。
  - サブエージェント経路: B は A と同じ環境で動くので、A で使えれば B でも使える。
  - クラウド経路: B は A と同じ環境で、対象リポジトリを checkout して起動する。どのリポジトリでも使えるよう、環境のセットアップスクリプトで plugin を user scope にインストールしておく。

    ```bash
    claude plugin install pr-review --marketplace abeyuya/skills --scope user -y \
      || echo "[setup] WARN: pr-review plugin install failed" >&2
    ```

    - セットアップスクリプトが 0 以外で終わるとセッションが起動しないため、失敗しても 0 で終わるようにしておく。
    - セットアップスクリプトの結果は環境ごとにキャッシュされ、再実行されるのはスクリプトを変更したときかキャッシュが切れたときだけ。plugin を更新しても、すぐには反映されない。

### 呼び出し方

PR を作ったら呼ぶよう、全プロジェクト共通の指示に書いておく (クラウドなら、セットアップスクリプトで書き出す `~/.claude/CLAUDE.md`)。

```markdown
- PR を作成したら、確認なしで `delegate-pr-review` skill を呼び、レビューを委譲する。
  委譲したレビュー用のサブエージェントの報告や完了通知、レビューセッションからの
  `[delegate-pr-review:done]` / `[delegate-pr-review:failed]`、
  またはレビューセッションについての `<child-session-event>` が届いたら、同じ skill の Phase 2 で対応する。
```

クラウド経路の B のアーカイブはユーザーに確認せずに行う (PR を作るたびに B が増えるため)。B が失敗したとき、再レビューの依頼を送れなかったとき、A が B の Review に対応できなかったときは、同じ B で再開できるようにアーカイブしない。

委譲中の PR では、A と同じアカウントの AI レビュー (AI 自動投稿マーカーと `AI-REVIEW-RESULT` 行を持つ Review) とその指摘コメント (重要度ラベルで始まるもの)、同じアカウントの AI 投稿の返信 (先頭行に `[AI 自動投稿]` を含むもの) を、通常の PR 監視 (クラウドの webhook、デスクトップアプリの PR モニタ) では扱わない。B も A と同じユーザーの GitHub 認証で投稿するので、監視と委譲の両方で同じ Review に二重に対応しないようにするため。そのぶん、委譲中に同じアカウントから手動実行した AI レビューには自動では対応しない (対応させたいときは A に明示的に頼む)。委譲中に見送った webhook は再送されないので、委譲を終えたあとも自動では扱われない。委譲を終えたあとに届いた Review は、B から知らされて対応済みのものを除き、通常の PR 監視で扱う。

A は、B の Review に属する指摘コメントを `gh api` (GitHub REST API) で Review の ID から取る (GitHub MCP ツールには Review ごとのコメント一覧を取る手段が無いため)。`gh api` が REST を呼べない環境では、A は B の Review に対応できない。それ以外の GitHub の読み取りとスレッドへの返信は、`run-pr-review` と同じ手順で決めたチャネル (クラウドでは GitHub MCP があれば MCP、無ければ gh-rest。ローカルでは通常 gh) で行う。A は resolve をしないので、gh-rest でも対応に要る操作はすべてできる。

B のモデルと effort は、既定で `claude-opus-5-5` / `medium`。`REVIEW_MODEL` / `REVIEW_EFFORT` で変えられる。

- サブエージェント経路: Agent ツールの `model` / `effort` で指定する。`model` は別名 (`opus` / `sonnet` 等) しか受け付けないので、`REVIEW_MODEL` に含まれる別名を渡す (詳細は [Claude 手順](skills/delegate-pr-review/references/claude-sessions.md)「入力」)。
- クラウド経路: `create_session` には effort を指定する引数が無いため、B の最初のプロンプトを `/effort <REVIEW_EFFORT>` にして設定し、レビューの開始は別途 `send_message` で知らせる (詳細は [Claude 手順](skills/delegate-pr-review/references/claude-sessions.md) Phase 1 Step 2-B / Step 3)。

## 利用方法 (GitHub Actions)

`run-pr-review` の動作には以下の権限が必要。job の `permissions:` で明示する (Review 投稿 / 過去スレッド resolve で使用):

```yaml
permissions:
  contents: read         # PR 差分 / リポジトリ root のレビュー方針ファイル参照
  pull-requests: write   # Review 投稿 / 過去スレッドへの reply / resolve (GraphQL)
```

> 本 skill 群はトップレベル PR コメント (`POST /repos/.../issues/{n}/comments` 経路) を投稿しないため `issues: write` は不要。caller が `claude-code-action` 等を経由している場合は action 側の要件で `issues: write` が要求されることがあるため、その場合のみ caller が追加する。

```yaml
- uses: actions/checkout@v4
  with:
    fetch-depth: 0        # compose-review の git 主経路 (SHA 解決 / diff / 指示ファイル取得) に必要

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
      caller プロジェクトの共通方針はリポジトリ root の REVIEW.md / AGENTS.md / .claude/CLAUDE.md / CLAUDE.md のいずれかに置けば自動で読み込まれます (この順で最初に見つかった 1 つだけ)。加えて変更ファイルの祖先ディレクトリにある REVIEW.md が読み込まれ、それぞれの配下にだけ適用されます。
    claude_args: |
      --allowedTools "Read,Write,Glob,Grep,Agent,Task,Skill,Bash(gh api:*),Bash(gh pr view:*),Bash(gh pr diff:*),Bash(gh run view:*),Bash(gh repo view:*),Bash(git log:*),Bash(git blame:*),Bash(git diff:*),Bash(git fetch origin:*),Bash(git fetch https://github.com/*),Bash(git show:*),Bash(git cat-file:*),Bash(git ls-remote:*),Bash(git rev-list:*),Bash(git rev-parse:*),Bash(git symbolic-ref:*),Bash(git remote:*),Bash(grep:*),Bash(sed -E:*),Bash(date:*),Bash(mkdir:*),Bash(dirname:*),Bash(jq *),Bash(bash '/home/runner/.claude/plugins/*),Bash(bash "/home/runner/.claude/plugins/*)"
```

> checkout の `fetch-depth: 0` は `compose-review` の git 主経路のためのもの。既定の `fetch-depth: 1` では共通祖先がローカルに無く `git diff <BASE_SHA>...<HEAD_SHA>` が `fatal: no merge base` になる (`fetch-depth: 0` の代わりにジョブ内で `git fetch --unshallow` を挟んでもよい)。checkout を置かない構成でも `gh` 経路への degrade でレビュー自体は動くが、SHA 解決・差分・指示ファイルの取得がすべて `gh` 頼みになり、**外部レビュースキルの併用 (`compose-review` 5-2) は ref range を渡せなくなる**。`code-review` を解決順 1 で使えるコンテキスト (条件は `compose-review` 5-2「`code-review` の呼び出し可能性判定」) なら PR URL を target にして併用は維持されるが、それ以外では解決順 2 も不成立になり、自前レビュー単独へ退化する (その場合は未併用である旨が総括 `body` に開示される)。品質を落としたくなければ checkout を置くこと。

> `Bash(sed -E:*)` は skill が remote URL / ref 名の抽出に使う読み取り専用の置換 (`sed -E 's#...#...#'`) のためのもの。skill は sed の `e` / `w` コマンド、`s///e` / `s///w` フラグ、`-i` を使わない。前方一致なので `-E` 以降の引数までは許可設定で制限できない点に注意し、より厳しくしたい場合は sed の許可を外して `OWNER` / `REPO` / `BASE_BRANCH` を caller から明示的に渡す運用にする (抽出が不要になる)。

> `Bash(bash '/home/runner/.claude/plugins/*)` / `Bash(bash "/home/runner/.claude/plugins/*)` は、skill が同梱スクリプト (`compose-review` / `post-pr-review` の `scripts/*.sh`) をインストール先の絶対パスで `bash '<パス>' KEY=VALUE ...` の形で呼ぶためのもの。許可規則はコマンドの文字列そのままで照合され、クォートも一致させる必要があるので、単一引用符と二重引用符の両方を並べている。`/home/runner/.claude/plugins/` は GitHub ホストランナー (`HOME=/home/runner`) で plugin が入る場所なので、self-hosted ランナー等で `HOME` が違う場合はそこを書き換える。`Bash(bash:*)` のように `bash` 全体を許可すると `bash -c '...'` で任意のコマンドを実行できてしまうので、インストール先に限定している。値を `MODE=pr bash ...` のような先頭の環境変数代入で渡すと許可規則に一致しないため、skill は値を引数で渡す。`Bash(jq *)` は、skill がスクリプトの出力 JSON を読む・組み立てるために使う (jq はコマンドを実行できない)。

> 上記 `--allowedTools` は GitHub Actions (= gh チャネル) 用。gh の GraphQL が使えず GitHub MCP ツールも無い環境では `CHANNEL=gh-rest` が選ばれ、`gh api` (REST) だけを使う (上の `Bash(gh api:*)` で足りる)。gh の GraphQL が使えず GitHub MCP ツールが使える環境 (Claude Code のクラウドセッション等) では `CHANNEL=mcp` が選ばれ、PR の一覧と読み取り・CI ログの取得・Review の投稿・スレッドへの返信と resolve に GitHub MCP のツールが代わりに使われる (詳細は「GitHub アクセスチャネル」)。執筆時点の github-mcp-server での名前は `pull_request_read` / `list_pull_requests` / `get_job_logs` / `pull_request_review_write` / `add_comment_to_pending_review` / `add_reply_to_pull_request_comment` / `resolve_review_thread` で、許可設定には接頭辞を付けた完全な名前 (サーバーを `github` の名前で登録していれば `mcp__github__pull_request_read` 等) を書く。この一覧は許可設定の目安であり、名前は MCP サーバーの登録名とバージョンで変わるので、実際の名前は利用環境のツール一覧で確かめる。

## 利用方法 (ローカル Claude Code)

```bash
/plugin marketplace add abeyuya/skills
/plugin install pr-review@abeyuya-skills
```

## 利用方法 (apm 経由)

[apm (Agent Package Manager)](https://github.com/microsoft/apm) は Claude Code 形式の `marketplace.json` / `plugin.json` をネイティブに解釈するため、本リポジトリの配布物 (`.claude-plugin/marketplace.json` と `plugins/pr-review/`) を **そのまま** 依存として扱える。配布ファイルの二重管理は不要。

```bash
# marketplace 経由 (recommended)
apm marketplace add abeyuya/skills
apm install pr-review@abeyuya-skills

# または subdirectory を直接指定する primitive form
apm install abeyuya/skills/plugins/pr-review
```

`apm install` 後、`pr-review` plugin の skill / command は consumer 側の `.claude/skills/` および `.claude/commands/` に展開される (ローカル Claude Code 経由で `/plugin install` した場合と同じファイルがインストールされる)。

## 開発時 (このリポジトリ自身で plugin を編集しながら使う)

`/plugin install` 経由だと `~/.claude/plugins/cache/` にコピーされた版が使われ、
ローカルの未コミット変更が反映されない。編集中の内容をそのまま動かすには
`--plugin-dir` でディスクを直接読ませる:

```bash
claude --plugin-dir plugins/pr-review
```

セッション中に `SKILL.md` や `commands/*.md` を編集したら `/reload-plugins` で再読込できる。

### 別ブランチで新規 skill を追加した PR を試す場合 (`Unknown skill: <name>` エラー対処)

ローカルでブランチをチェックアウトしても Claude Code は **自動的に plugin install を更新しない**。`/plugin install` 済みの main 版に compose-review が無ければ、本ブランチをチェックアウトしても `Skill ツール (skill: "compose-review")` 呼び出し (`run-pr-review` / `run-local-review` のいずれの現在コンテキスト直接呼び出しも) が `Unknown skill: compose-review` で失敗する。対処:

1. **推奨**: `claude --plugin-dir plugins/pr-review` で起動する。`--plugin-dir` 指定は同名の install 済み plugin より優先され、本ブランチの未コミット内容も含めてその場で読み込まれる。
2. **代替**: `/plugin marketplace add abeyuya/skills && /plugin install pr-review@abeyuya-skills` を再実行する (marketplace の HEAD コミットを再 fetch して install を更新)。
3. **緊急 workaround**: orchestrator (`/run-pr-review` / `/run-local-review`) を手動で停止し、`compose-review/SKILL.md` を `Read` で直接読んで手順を実行する (skill 経由ではなくなるので戻り値の構造化は崩れる)。

これは plugin marketplace 仕様であり本 plugin のバグではない。PR merge 後 marketplace の HEAD が更新されれば通常の `/plugin install` で同梱される。
