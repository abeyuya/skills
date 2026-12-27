# Claude 向けのレビュー委譲

この参照は Claude Code 専用。Codex は [Codex 手順](codex-subagent.md) を使う。

```text
A: PR 作成 → Phase 1 → B を起動してターンを終える
B: run-pr-review で Review を投稿 → A に知らせる
A: 知らせを受けて Phase 2 → マーカーで Review を特定 → 検討・修正・push・返信
   └ MAX_REVIEW_ROUNDS が残っていれば、新しい B を起動して繰り返す
```

**B は依頼 1 回ごとに使い捨てる**。やり直しと再レビューでも、新しい B を起動する。依頼の全文を起動時の `prompt` で渡せるので、起動後に B へ指示を送る手順が要らない (`send_message` で送ったものは、B には別セッションからのデータとして届き、指示として扱われる保証が無い)。

## 経路

| | サブエージェント経路 (`ROUTE=subagent`) | クラウド経路 (`ROUTE=cloud`) |
|---|---|---|
| B | A のサブエージェント (Agent ツールで background 起動) | 別のクラウドセッション (`claude-code-remote` MCP の `create_session`) |
| `B_ID` | agent ID | セッション ID (`session_` で始まる) |
| B の知らせ | 最後の報告の 1 行目。報告は完了通知に載るか、別のメッセージ (hand-back) で届く。両方のこともある | `send_message` |
| B の異常終了 | 完了通知 | `<child-session-event>` |
| 用済みの B | まだ動いていれば止める | アーカイブする |

起動も報告も Agent ツールで完結するサブエージェント経路を優先する。ただし B の `run-pr-review` は、外部レビュー (`scan-diff-findings`) で観点別のサブエージェントを起動する。B がサブエージェントだとそれは A から 2 階層目になるので、ネスト上限が 1 の環境では外部レビューが B のコンテキストでの逐次自己適用に縮退し、レビューの独立性と深さが落ちる。その環境では、B を最上位のセッションとして起動するクラウド経路を使う (執筆時点のクラウドセッションは上限が 1)。

## 前提

- **A がメイン会話で動いていること**。A がサブエージェントだと、A のターンの終わりで A 自身も終わり、B の知らせで起こされない。
- **どちらかの経路のツールがあること**。サブエージェント経路は Agent ツール (旧名 Task)、クラウド経路は `claude-code-remote` MCP の `get_session` / `create_session` / `send_message` (`archive_session` は無くてもよい)。ツール名の接頭辞や遅延ロードの扱いは `run-pr-review` Step 1-2「MCP ツール名の扱い」に従う。末尾が同じ別サーバーのツール (例: メールの `send_message`) と取り違えない。
- **B で `run-pr-review` が使えること**。サブエージェント経路の B は A と同じ環境で動く。クラウド経路の B は A と同じ environment で起動し、対象リポジトリを checkout するので、どのリポジトリでも使えるよう environment のセットアップスクリプトで plugin を入れておく (plugin README「Claude Code のクラウドセッション」)。
- **B が権限確認で止まらないこと**。事前許可の無いツールを拒否するモード (dontAsk 等) では、B は `run-pr-review` に要る Bash / Write を使えずに失敗する。
  - クラウド経路: A が auto (または bypassPermissions) で動いていること。B の permission mode は A から引き継がれる。承認を求めるモードだと、B は誰も見ていないところで承認待ちのまま止まり、A に何も届かない。
  - サブエージェント経路: A を auto で動かすのが確実。承認を求めるモードでは、B の権限確認が A のセッションに出る版で (執筆時点のドキュメントの記述。https://code.claude.com/docs/en/sub-agents )、ユーザーがその場で答えられるときだけ使える。

## 委譲の状態

PR ごとに次を会話に記録し、ターンをまたいで使う。複数の PR を委譲することもあるので、必ず PR URL と組にして残す。

- `PR` / `ROUTE` と、呼び出し時の `MAX_REVIEW_ROUNDS` / `REVIEW_MODEL` / `REVIEW_EFFORT` / `REVIEW_OPTIONS`
- `A_SESSION_ID`: A のセッション ID (クラウド経路だけ)
- `ROUND`: 依頼中のレビューの回数 (1 始まり)
- `REQUEST_ID`: 今のラウンドの依頼の UUID ([SKILL.md](../SKILL.md)「依頼と Review の対応付け」)。前のラウンドの値も控えておく (遅れて届いた通知を、自分の依頼のものと見分けるため)
- `REVIEW_ID`: ユーザーが対応する Review を選んだ回だけ。以後は `REQUEST_ID` の代わりに `find-review.sh` に渡す。`REQUEST_ID` を新しくしたら消す
- `B_ID`: 最後に起動した B (起動できたか分からなかった回は不明)
- `STATUS`:

| 値 | 意味 |
|---|---|
| `waiting` | B を起動し、知らせを待っている |
| `responding` | Review に対応している (ユーザーの判断待ちを含む) |
| `completed` | 対応を終えた |
| `failed` | B を起動できなかったか、Review を特定できず、報告して止めた |

## Phase 1: B を起動する (PR 作成直後)

### Step 1. 前提と対象 PR を確定する

どこかで停止したときは、B を起動せずに理由を報告する。この会話に同じ PR の状態があれば 5 から始め、1〜4 は B を起動するときだけ行う (投稿済みの Review への対応には、B を起動する条件が要らないため)。

1. A がサブエージェントの中で本 skill を実行しているなら停止する。
2. 経路を決める。`echo "depth=${CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH-unset}"` でネスト上限を読む (`unset` か空なら既定の 3、2 以上の整数ならその値、それ以外は 1 とみなす)。上から順に、最初に当てはまるものにする。
   - Agent ツールがあり、上限が 2 以上 → `ROUTE=subagent`
   - クラウド経路のツールがそろう → `ROUTE=cloud`
   - Agent ツールがある → `ROUTE=subagent`。B の外部レビューが縮退することを Step 3 の報告で伝える
   - どれにも当たらない → 停止する
3. クラウド経路では、自セッションを `get_session` (`session_id` を省略) で引く。`session_context.permission_mode` が `auto` か `bypassPermissions` でなければ停止する。自セッションの ID を `A_SESSION_ID` とする。
4. `OWNER` / `REPO` / `PR_NUMBER` を確定し、[SKILL.md](../SKILL.md)「依頼と Review の対応付け」の起動前の確認を行う。
5. この会話に同じ PR の状態があれば、次のとおり扱う (経路は、2 で決め直さずに記録した `ROUTE` を使う)。
   - `STATUS=completed` → 新しい委譲として、`ROUND=1` と新しい `REQUEST_ID` で B を起動する (Phase 1 Step 2)。
   - B がまだ動いている → レビュー中と伝えて終える。止まっているなら、そう伝えれば続きを行うことを添える。ユーザーが既にそう言っていれば、動いていないものとして扱う。
     - クラウド経路: `get_session` で B を 1 回引き (`B_ID` が不明なら、Step 2 で付ける title を `list_sessions` で探す)、`status_bucket` が `working` を含む (大文字小文字は区別しない) とき。
     - サブエージェント経路: A からは確かめられないので、`waiting` なら動いているとみなす。
   - それ以外 → `find-review.sh` ([共通の対応手順](respond-to-review.md) Step 1) で Review を探す。B の知らせだけが失われていることがあるため。
     - `found` → B は起動しない。Phase 2 Step 1 の `found` のときの処理をして、Phase 2 Step 2 に進む (対応の途中なら、残りから再開することになる)。
     - `not_found` → 前の B を片付けてから (Phase 2「B の片付け」。遅れて投稿させないため)、同じ `ROUND` と `REQUEST_ID` で B を起動する (Phase 1 Step 2)。
     - `conflict` かスクリプトの失敗 → 内容を報告して終える。`conflict` で、ユーザーが対応する Review を選んだら、`REVIEW_ID` に記録して Phase 2 Step 1 から続ける。改めてレビューを指示されたら `completed` と同じに扱い、`conflict` の Review の指摘には対応していないことを最後の報告に含める (新しい B は、既にある指摘を原則として繰り返さないため)。

   状態が無く、クラウド経路なら、Step 2 で付ける title のアーカイブされていないセッションを `list_sessions` で探す (PR の作成時刻より新しいものを `after_id` でページングする)。あれば別の会話が起動した B なので、起動せずにユーザーに確認する。

### Step 2. B を起動する

初回は `ROUND=1` とし、`REQUEST_ID` を `(uuidgen 2>/dev/null || cat /proc/sys/kernel/random/uuid) | tr 'A-F' 'a-f'` で作る (クラウドのコンテナには `uuidgen` が無いことがある)。**起動する前に、`STATUS=waiting`・`B_ID` は不明として状態を記録する** (起動できたか分からなくなっても、前の B と取り違えずに Review を探せるようにするため)。下の依頼文の `<...>` を埋めて `prompt` に渡す。

````text
あなたは PR レビュー役です。依頼元 (この PR を実装した会話) の PR をレビューするためだけに起動されました。実装の経緯は渡していません。差分とプロジェクトの方針だけを見てレビューしてください。

- 対象: OWNER=<OWNER> REPO=<REPO> PR_NUMBER=<PR_NUMBER>
- 依頼の ID: DELEGATION_ID=<REQUEST_ID>
- run-pr-review への追加入力: <REVIEW_OPTIONS。無ければ「なし」>

## やること

1. Skill ツールで run-pr-review を呼び (plugin として入っている場合は pr-review:run-pr-review)、上の OWNER / REPO / PR_NUMBER / DELEGATION_ID と追加入力を渡して、Review の投稿と報告まで完了させる。
2. 結果を次のどちらか 1 行にする。
   - Review を投稿できた: [delegate-pr-review:done] pr=<PR URL> round=<ROUND> review=<run-pr-review が報告した Review の数値 ID。分からなければ unknown>
   - 投稿できなかった (run-pr-review が見つからない / エラーや照合で停止した等): [delegate-pr-review:failed] pr=<PR URL> round=<ROUND> reason=<理由を 1 行で>
3. <報告のしかた>

判断に迷っても、ユーザーや依頼元に質問して止まらない。続けられなければ failed を知らせる。

## してはいけないこと

- コードの変更・commit・push・PR の作成
- 作業ツリーへのファイルの作成 (一時ファイルは /tmp 等に置く)
- PR の監視 (subscribe_pr_activity 等。PR のイベントは依頼元が受け取る) と、定期チェックインの設定 (send_later / ScheduleWakeup / CronCreate 等)
- 別のセッションの起動 (create_session 等) と delegate-pr-review の呼び出し
````

`<報告のしかた>` は経路で変える。

- サブエージェント経路: `最後の報告をその 1 行で始めて終える。1 行目には他の文を書かない。`
- クラウド経路: `claude-code-remote MCP の send_message で session_id=<A_SESSION_ID> にその 1 行を送り、ターンを終える。`

経路ごとの引数は次のとおり。ホストのツールに無い引数は省く。引数を理由に拒否されたら、その引数を省いて 1 回だけ呼び直し、最後の報告に書く。

**サブエージェント経路** (Agent ツール):

- `subagent_type`: `general-purpose` (fork は A の会話を引き継ぐので使わない)
- `description`: `review PR #<PR_NUMBER>`
- `model`: `<REVIEW_MODEL>`。別名 (`opus` / `sonnet` 等) しか受け付けないので、モデル ID を指定されたときは、それに含まれる別名を渡す。無ければ `opus` を渡し、最後の報告に書く
- `effort`: `<REVIEW_EFFORT>`
- `run_in_background`: `true`。A のターンの終わりでプロセスも終わる非対話の実行 (`claude -p` 等) では `false`
- `isolation`: `"worktree"`。`run-pr-review` は PR の head を fetch して読むので、A の作業ツリーは要らない。共有すると、作業を続ける A と B の `git fetch` が同じ `FETCH_HEAD` を書き換え合い、B が別の commit をレビューしかねない。この引数を省いた回は、B の知らせが届くまで A は `git fetch` / `git pull` / `git checkout` をしない
- `name` は渡さない (ホストによっては teammate として起動されるため)

B の worktree は A のリポジトリの中 (`.claude/worktrees/` 等) に作られることがある。A が commit するときは、ファイルを指定して add する。

**クラウド経路** (`create_session`):

- `source_url`: `https://github.com/<OWNER>/<REPO>`
- `title`: `review: <OWNER>/<REPO>#<PR_NUMBER>` / `tags`: `["delegate-pr-review"]`
- `model`: `<REVIEW_MODEL>` / `effort`: `<REVIEW_EFFORT>`
- `extra_allowed_tools`: `Skill` / `Read` / `Glob` / `Grep`、`claude-code-remote` MCP の `send_message`、GitHub MCP があれば `run-pr-review` が使うツール (PR の一覧と読み取り・CI ログの取得・Review の投稿・スレッドへの返信と resolve)。MCP のツールは、A のツール一覧にある完全な名前 (`mcp__<サーバーの登録名>__<ツール名>`) で書く。`Bash` / `Write` / `Edit` / `Agent` は入れない (B はコードを変えないので、誤った編集や push を auto モードの判定で止められるようにしておく。`bypassPermissions` では効かない)
- `environment_id` / `permission_mode` は指定しない (A から引き継ぐ。`plan` にすると、承認待ちで止まる)

返った ID を `B_ID` として記録する。起動できなかったら `STATUS=failed` にし、理由を報告して終える。起動できたかが分からないときは、`waiting` のままその旨を報告し、もう 1 体を起動しない。

### Step 3. 報告してターンを終える

経路・B の ID・結果が届いたら対応する旨・知らせが来ないときは本 skill を呼び直せばよい旨を 1〜2 行で報告して、ターンを終える。B の報告がその場で返った (foreground で動いた) ときは、ターンを終えずに Phase 2 に進む。

B の完了をポーリングで待たない (sleep / `send_later` / `ScheduleWakeup` / `get_session` や `list_events` の繰り返し / サブエージェントの出力の読み取り)。知らせか異常終了の通知が A を起こす。

## Phase 2: レビュー結果に対応する

### トリガー

状態を記録した PR について、**`B_ID` の B** (`B_ID` が不明なら、PR と round が一致する知らせの送り主) から、報告・完了通知 (サブエージェント経路)、`[delegate-pr-review:done]` / `[delegate-pr-review:failed]`・`<child-session-event>` (クラウド経路) のどれかが届いたら始める。

- `STATUS` が `responding` / `completed` なら何もしない (1 回の依頼に、報告と完了通知が別々に届くことがあるため)。
- B がまだ動いているなら、次の知らせを待つ。`<child-session-event>` では `get_session` で B を 1 回引き、`status_bucket` が `working` を含む (大文字小文字は区別しない) とき。サブエージェント経路では、完了通知に、報告は別のメッセージで届くとだけあるとき。
- それ以外は Step 1 に進む。`STATUS` が `failed` でも同じ (失敗と報告した後に B の知らせが届いた場合)。

やり直しで置き換えた前の B から `done` が届いたら、対応はせず、その 1 行をユーザーに伝える (別の Review が投稿されているため)。

PR の webhook やアプリの PR モニタの通知では始めない ([SKILL.md](../SKILL.md)「PR のイベント通知の扱い」)。Review の投稿後も、B は過去スレッドの整理を続けているため。例外は、`STATUS=responding` の間に、まだ返信していない指摘のスレッドに人が返信したとき。Step 1 から続ける。

### B の片付け

クラウド経路では `archive_session` でアーカイブし、サブエージェント経路ではまだ動いていれば `TaskStop` で止める。ユーザーへの確認は不要。ツールが無い・失敗したときは再試行せず、最後の報告に書く。

### Step 1. Review を特定する

[共通の対応手順](respond-to-review.md) の Step 1 を行う。B の知らせが `failed` でも行う (投稿した後で失敗した場合に、Review を見落とさないため)。

`found` なら `STATUS=responding` にする。先に失敗と報告していたら、それを取り消す旨を伝える。B が失敗を知らせていたら、その内容を最後の報告に含める。B は用済みなので片付ける。

それ以外は `STATUS=failed` にし、次を報告して終える。既に `failed` で、伝えることが増えていなければ、繰り返し報告しない。B は片付けない (原因を調べるのに B の会話が要るため)。

- 届いた内容 (`reason`、通知の内容) と、`find-review.sh` の `reason` かエラー
- `done` が届いたのに `not_found` なら、B の `run-pr-review` が `DELEGATION_ID` を扱えない古い版の可能性がある。B が知らせた ID の Review の URL を添え、対応するかをユーザーに確認する。対応するなら、その ID を `REVIEW_ID` に記録し、この Step からやり直す
- 2 回目以降のラウンドなら、前のラウンドまでの「最後の報告」の内容
- 一時的な理由なら再開の提案。再開の指示を受けたら Phase 1 Step 1 から行う。再開しても同じ結果になる理由 (plugin が見つからない、`run-pr-review` が古く `DELEGATION_ID` だけの指定を受け付けない、前の B が GitHub MCP で投稿しかけた下書きの Review が残っている等) なら、原因と直し方

### Step 2. 指摘に対応する

[共通の対応手順](respond-to-review.md) の Step 2〜5 を行う。

### Step 3. 再レビューを依頼するか、終える

上から順に、最初に当てはまるものを行う。

- ユーザーの判断待ちの指摘がある: `STATUS=responding` のまま、判断してほしいことを報告して終える。答えが届いたら、この Phase の Step 1 から続ける。
- PR が open で、`ROUND < MAX_REVIEW_ROUNDS` であり、PR の現 head が Review の `commit_id` から進んでいる: `ROUND` を 1 増やし、新しい `REQUEST_ID` で Phase 1 Step 2〜3 を行う。起動できなければ、下の最後の報告にその理由を添える。
- それ以外: `STATUS=completed` にし、共通の対応手順「最後の報告」の内容を報告する。
