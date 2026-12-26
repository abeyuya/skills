# post-pr-review の Payload スキーマ (公開インターフェース)

`run-pr-review` を通さず、人手や外部システムから `post-pr-review` を直接呼ぶときの入力。後方互換性に注意して変更する (キー追加は可、既存キーの削除 / 型変更 / 必須化はインターフェース変更扱い)。

```ts
type ReviewPayload = {
  body: string;                // 必須。総括コメント本文 (Markdown 可)。指摘なし時も「特に指摘なし」相当の本文を入れる。
  event: "COMMENT";            // 必須。リテラル固定。
  comments: ReviewComment[];   // 必須。空配列 ([]) 可。
  commit_id?: string;          // 任意。head commit の SHA。force-push / rebase での行ズレ防止に推奨。省略時は GitHub 側で最新 commit を採用。
  label_counts?: Record<string, number>; // 任意。ラベル別指摘件数の正典値 (prompt 経由では `LABEL_COUNTS`)。渡されれば機械可読サマリ行の集計に優先採用される。詳細は `machine-readable-lines.md`。
  external_review?: {          // 任意。レビュー生成側が外部レビュースキルを併用したかの記録 (prompt 経由では `EXTERNAL_REVIEW`、1 行の JSON)。渡されれば `AI-REVIEW-EXTERNAL` 行として body に埋め込む。詳細は `machine-readable-lines.md`。
    skill: string;             // 併用した外部レビュースキル名。未併用は "none"。
    mode: string | null;       // "agent" / "partial" / "inline" / "empty" / "external" / null。
    verify_degraded?: boolean | null;
    finders?: number | null;
    finders_expected?: number | null;
    findings?: number;
    omitted?: number;          // 外部スキル側で件数上限により落とされた指摘数。
  };
  escalation?: {               // 任意。レビュー生成側が「この PR は人にエスカレーションすべき」と判定したかの記録 (prompt 経由では `ESCALATION`、1 行の JSON)。渡されれば `AI-REVIEW-ESCALATE` 行として body に埋め込む。詳細は `machine-readable-lines.md`。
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

- `commit_id` は常に渡すことを勧める。省略すると GitHub が投稿時点の最新 commit を採用するため、force-push と競合したときに行がずれ、CI の head SHA 照合も不確実になる。
- `label_counts` / `external_review` / `escalation` は prompt では **1 行の JSON** で渡す (折り返すと後続行が別 key として解釈され parse が壊れる)。key と値の区切りは `:` / `=` のどちらでもよい。

## 例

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
