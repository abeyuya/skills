---
name: post-pr-review
description: 'PR レビュー結果を1つの Review として GitHub に投稿する。複数のインライン指摘や総括コメントを含むレビューを投稿する場合は必ずこの skill を使うこと。`gh pr comment` / `gh pr review` / MCP の個別コメント投稿ツールを使った個別投稿は禁止。gh CLI / GitHub MCP ツールのどちらのチャネル (`CHANNEL=gh|mcp`) でも、gh の REST だけが使える環境 (`CHANNEL=gh-rest`) でも投稿できる。Review body には AI 自動投稿マーカーと、CI が required status check で機械判定するための機械可読サマリ行 (`AI-REVIEW-RESULT` 行、指摘 0 件でも必ず出力) を自動で付与する。入力は `compose-review` の完成 JSON のパス (`HANDOFF_PATH`) か、本文とインライン指摘の Payload。'
---

# post-pr-review skill

レビュー結果を **「1 つの Review」として投稿** する skill。人間レビュアーの "Submit Review" と同じ構造になる。
投稿だけを担い、レビューの書き方 (どの skill / エージェントがどんな観点で書くか、重要度ラベルの体系) には関与しない。

## 守ること

- レビュー結果は **必ず「1 つの Review」** として投稿する (`CHANNEL=gh` / `gh-rest` は 1 回の API コール、`CHANNEL=mcp` は pending review を組み立ててから 1 度に submit)。
- Review を介さずに、コメントをその場で 1 件ずつ公開するツールは **使わない** (`gh pr comment`、PR / Issue へのコメント投稿ツール、PR に単独のインラインコメントを付けるツール。執筆時点の名前の例: GitHub MCP の `add_issue_comment`、claude-code-action の `create_inline_comment`。名前が変わっても同じ目的のツールは使わない)。手順 2-b で pending review にコメントを足すツールは、submit した Review の一部になるのでこれに当たらない。
- `event` は **常に `COMMENT`**。`APPROVE` / `REQUEST_CHANGES` は使わない (Bot がマージブロックや承認権を持つことを避けるため)。
- 総括 `body` の先頭の **AI 自動投稿マーカーと機械可読行は手順 1 のスクリプトが付ける**。caller もモデルも書かず、件数も数えない (結果が入力だけで決まる処理なので、手作業にすると数え間違いがそのまま CI の判定を誤らせる)。フォーマットと集計ルールの正典は [`references/machine-readable-lines.md`](references/machine-readable-lines.md) (CI がパースする公開契約)。
- インラインコメント (`comments[].body`) には個別マーカーを付けない (Review 本文側のマーカーで帰属は十分なため)。

## 入力

- `OWNER` / `REPO` / `PR_NUMBER` (必須): 対象 PR。本 skill は PR を推定しない。
- `CHANNEL` (任意): `gh` / `mcp` / `gh-rest`。未指定なら `run-pr-review` Step 1-2 の手順で解決し、どれも使えなければ投稿せずエラーを caller に報告して停止する。
- レビュー本文。次のどちらか:
  - **`HANDOFF_PATH`** (`run-pr-review` 経由): `compose-review` が PR モードで書き出した完成 JSON の絶対パス。中身を読み上げたり書き写したりせず、手順 1 のスクリプトにパスのまま渡す。併せて次を受け取る:
    - `COMMIT_ID`: 投稿先の head SHA。JSON の `commit_id` と違えばスクリプトが投稿を止める。
    - `DELEGATION_ID` (任意): 委譲依頼の UUID。スクリプトが `body` の末尾に識別マーカーを 1 行付ける。
  - **Payload** (人手 / 外部システムから直接): 下記のスキーマ。

### Payload スキーマ (公開インターフェース)

後方互換性に注意して変更する (キー追加は可、既存キーの削除 / 型変更 / 必須化はインターフェース変更扱い)。

```ts
type ReviewPayload = {
  body: string;                // 必須。総括コメント本文 (Markdown 可)。指摘なし時も「特に指摘なし」相当の本文を入れる。
  event: "COMMENT";            // 必須。リテラル固定。
  comments: ReviewComment[];   // 必須。空配列 ([]) 可。
  commit_id?: string;          // 任意。head commit の SHA。force-push / rebase での行ズレ防止に推奨。省略時は GitHub 側で最新 commit を採用。
  label_counts?: Record<string, number>; // 任意。ラベル別指摘件数の正典値 (prompt 経由では `LABEL_COUNTS`)。渡されれば機械可読サマリ行の集計に優先採用される。詳細は `references/machine-readable-lines.md`。
  external_review?: {          // 任意。レビュー生成側が外部レビュースキルを併用したかの記録 (prompt 経由では `EXTERNAL_REVIEW`、1 行の JSON)。渡されれば `AI-REVIEW-EXTERNAL` 行として body に埋め込む。詳細は `references/machine-readable-lines.md`。
    skill: string;             // 併用した外部レビュースキル名。未併用は "none"。
    mode: string | null;       // "agent" / "partial" / "inline" / "empty" / "external" / null。
    verify_degraded?: boolean | null;
    finders?: number | null;
    finders_expected?: number | null;
    findings?: number;
    omitted?: number;          // 外部スキル側で件数上限により落とされた指摘数。
  };
  escalation?: {               // 任意。レビュー生成側が「この PR は人にエスカレーションすべき」と判定したかの記録 (prompt 経由では `ESCALATION`、1 行の JSON)。渡されれば `AI-REVIEW-ESCALATE` 行として body に埋め込む。詳細は `references/machine-readable-lines.md`。
    escalate: boolean;         // true / false。
    reasons?: string[];        // 理由の配列 (人間向け本文)。本行には件数だけを載せ、本文は載せない。
  };
};

type ReviewComment =
  | {                          // 単一行コメント
      path: string;            // 必須。リポジトリ root からの相対パス。
      line: number;            // 必須。1-based。
      side: "RIGHT" | "LEFT";  // 必須。新ファイル側 (RIGHT) / 旧ファイル側 (LEFT)。通常 "RIGHT"。
      body: string;            // 必須。本文 (重要度ラベル等は caller の方針に従う)。
    }
  | {                          // 複数行範囲コメント
      path: string;
      start_line: number;      // 必須。範囲開始行。`line` より前の行であること。
      start_side: "RIGHT" | "LEFT"; // 必須。
      line: number;            // 必須。範囲終了行。
      side: "RIGHT" | "LEFT";  // 必須。
      body: string;            // 必須。
    };
```

- `commit_id` は常に渡すことを勧める。省略すると GitHub が投稿時点の最新 commit を採用し、force-push と競合したときに行がずれ、「head SHA に対するレビューか」を review の `commit_id` で見る CI の照合も不確実になる。
- `label_counts` / `external_review` / `escalation` は prompt では **1 行の JSON** で渡す (折り返すと後続行が別 key として解釈され parse が壊れる)。key と値の区切りは `:` / `=` のどちらでもよい。

最小例:

```
post-pr-review skill を呼んでください。

OWNER: octocat
REPO: hello-world
PR_NUMBER: 42
COMMIT_ID: 9f8e7d6c1a2b3c4d5e6f7890abcdef1234567890
LABEL_COUNTS: {"must":0,"should":1,"nit":0,"question":0,"pre_existing":0,"other":0}

body: |
  ## 総合判断
  概ね問題なし。下記 1 点のみ確認お願いします。

event: COMMENT
comments:
  - path: src/example.ts
    line: 42
    side: RIGHT
    body: "[should] ここの処理は null チェックが抜けています。"
```

## 手順

### 1. `scripts/build-review-payload.sh` で最終 Payload を組み立てる

スクリプト (bash 3.2 互換 + `jq`) の絶対パスは **本 SKILL.md の絶対パスの dirname に `scripts/build-review-payload.sh` を連結** して解決する (開発時・`/plugin install` 後・`apm install` 後のいずれでも一意に決まる)。コマンドは **この形のまま使い、引数や手順を変えない**。

- **`HANDOFF_PATH` を受け取った場合** (`COMMIT_ID` / `DELEGATION_ID` は受け取ったときだけ付ける):

  ```bash
  bash '<SKILL.md と同じディレクトリ>/scripts/build-review-payload.sh' HANDOFF_PATH='<HANDOFF_PATH>' COMMIT_ID='<COMMIT_ID>' DELEGATION_ID='<DELEGATION_ID>'
  ```

- **Payload を受け取った場合**:
  1. `bash '<SKILL.md と同じディレクトリ>/scripts/build-review-payload.sh' --init` を実行する。stdout の 1 行が入力ファイルのパス (一意で未作成なので、`Write` の前に `Read` は要らない)。
  2. 受け取った Payload を 1 つの JSON object にして、`Write` ツールでそのパスに書く (`heredoc` や `cat` リダイレクトは使わない)。キーは上記スキーマと同じで、渡されなかった任意キーは省く。`label_counts` / `external_review` / `escalation` は受け取った 1 行 JSON を文字列のまま入れてよい。**壊れた値を直したり省いたりしない** (parse 可否と異常時の扱いはスクリプトが判定する)。
  3. `bash '<SKILL.md と同じディレクトリ>/scripts/build-review-payload.sh' '<1 のパス>'` を実行する。

結果の扱い (どちらの場合も同じ):

- **exit 0**: stdout に報告 JSON が 1 行出る (`payload_path` / `counts` / `counts_source` / `lines` / `warnings`。スキーマはスクリプト冒頭のコメント)。
  - `payload_path` の `payload.json` が GitHub へ送る最終 Payload (`{commit_id?, body, event: "COMMENT", comments}`)。**この内容を手で編集しない**。
  - **`warnings[]` の各要素は caller への報告に 1 行ずつ転記する** (投稿は止めない)。`action` は `missing` (`compose-review` の必須キーが無かった) / `fallback_to_comments` (`LABEL_COUNTS` を無視して `comments[]` 集計にした) / `line_omitted` (その入力の機械可読行を省略した) / `reasons_zeroed` (`reasons` が配列でなく `reasons=0` にした) / `forced_comment` (`event` を `COMMENT` に固定した) / `commit_id_dropped` (`commit_id` が文字列でないため含めなかった)。
- **exit 2** (入力不正): `payload.json` は書かれない。投稿せず、stderr のメッセージを caller に報告して停止する。

### 2. CHANNEL に応じて「1 つの Review」として投稿する

`<OWNER>` / `<REPO>` / `<PR_NUMBER>` は caller から渡された値で置き換える。

#### 2-a. `CHANNEL=gh` / `CHANNEL=gh-rest` — `gh api` を 1 回だけ実行する

手順 1 の報告 JSON の `payload_path` をそのまま `--input` に渡し、1 回の API コールで投稿する:

```bash
gh api \
  -X POST \
  -H "Accept: application/vnd.github+json" \
  /repos/<OWNER>/<REPO>/pulls/<PR_NUMBER>/reviews \
  --input "<payload_path>"
```

#### 2-b. `CHANNEL=mcp` — pending review を組み立てて submit する

MCP には Payload 全体を 1 コールで受けるツールが無いため、pending review を組み立ててから 1 度に submit する (GitHub 上では 2-a と同じ 1 つの Review オブジェクトになる)。以下のツール名・method・引数名は執筆時点の例で、実際の名前と引数は `run-pr-review` Step 1-2「MCP ツール名の扱い」に従ってセッションのツールの schema で確かめる。手順 1 の `payload_path` を `Read` し、その `body` / `comments` / `commit_id` を **そのまま** 下記の各ツール引数に使う (値を書き換えない)。**ツールを呼ぶ前に**、下記の分岐で使うツール・method・引数がそろっているかを schema で確かめ、そろわなければ投稿せずに caller に報告して停止する (途中で止まると pending review が宙に浮くため)。`comments` が空なら Review 書き込みツールの `create` と `event` 引数、非空ならそれに加えて `submit_pending` / `delete_pending` と pending review へのコメント追加ツールを確かめる (どちらも、下記で値を渡す引数 (`commitID` / `startLine` 等) を含む)。`comments` の有無で分岐する:

- **`comments` が空配列 (`[]`) の場合 — 1 呼び出しで submit**: Review 書き込みツール (現行は `pull_request_review_write`) を method=`create` で呼ぶ。`owner` / `repo` / `pullNumber` に加え、`body` = `payload.json` の `body`、`event` = `"COMMENT"`、`commitID` = `commit_id` (Payload に含まれる場合のみ) を渡す (`event` を付けると作成と同時に submit される)。
- **`comments` が非空の場合 — pending review 組み立て**:
  1. **pending review 作成**: Review 書き込みツールを method=`create` で、**`event` を省略して** 呼ぶ (event 省略で pending review になる)。`owner` / `repo` / `pullNumber` と、`commitID` = `commit_id` (Payload に含まれる場合のみ) をここで渡す。`body` はここでは渡さず submit 時に渡す。
     - **既存 pending review との衝突に注意**: GitHub は 1 ユーザー 1 PR につき pending review を 1 つしか持てない。`create` が「既に pending review がある」旨で失敗した場合、その既存 pending review は**別プロセス / 人間が作成した未 submit のドラフトかもしれない**ため、**勝手に `delete_pending` してはならない** (他者のドラフトを破壊する / add_comment が他者のドラフトに混入する危険)。この場合は投稿を中止し、「既存の未 submit pending review があるため投稿できない。手動で確認してほしい」と caller に報告して停止する。既存 pending review が明らかに本 skill 自身の直前の中断に由来すると確証できる場合に限り、`delete_pending` 後に再作成してよい。
  2. **各インラインコメントを追加**: `payload.json` の `comments[]` の各要素について pending review へのコメント追加ツール (現行は `add_comment_to_pending_review`) を呼ぶ: `owner` / `repo` / `pullNumber`、`path` / `body` / `subjectType`=`"LINE"`、`line` / `side`。複数行範囲コメントは加えて `startLine` = `start_line` / `startSide` = `start_side` を渡す。
  3. **submit**: Review 書き込みツールを method=`submit_pending` で呼ぶ: `owner` / `repo` / `pullNumber`、`body` = `payload.json` の `body`、`event` = `"COMMENT"`。

**失敗時のクリーンアップ**: 2-b の組み立ては複数呼び出しに分かれるため、2-a の単一 atomic コールと違い途中失敗で pending review が宙に浮きうる。**本 skill が 2-b の 1 で `create` に成功して以降** (= 本 skill 自身が作った pending review が存在する状態) にコメント追加または submit が失敗したら、Review 書き込みツールを method=`delete_pending` (`owner` / `repo` / `pullNumber`) で **本 skill が作った pending review を破棄** してから caller にエラーを報告する (submit されないまま残った pending review は他の投稿の妨げになるため残さない)。2-b の 1 の `create` 自体が失敗したケース (上記の既存 pending review 衝突など) では本 skill は pending review を作っていないので `delete_pending` は呼ばない。

### 3. caller に投稿結果を返す

どちらのチャネルでも、成功した投稿レスポンスの数値 `id`・`html_url`・`commit_id` を caller に返す。MCP が別のキー名を使う場合は schema で確認して対応する値を取る。取得できない値は不明と明記し、投稿時刻や同じ author だけから Review ID を推測しない。投稿成否が不明の場合は再投稿せず、不明であることを返す。
