---
name: run-pr-review
description: PR レビュー全体を 1 コマンドで実行する thin orchestrator。PR 情報取得 / `compose-review` (現在コンテキストで直接呼ぶ) でのレビュー本文生成 / `post-pr-review` でのレビュー投稿 / `resolve-pr-threads` での過去スレッド整理を順に呼ぶ。レビュー方針 (`/pr-review-style-reference` 読み込み / プロジェクト指示ファイル / 本文生成 / `code-review` 等外部レビュースキルの併用) は `compose-review` に委ねる。
---

# run-pr-review skill

PR レビュー一式 (PR 情報取得 → compose-review でレビュー本文生成 → post-pr-review で投稿 → resolve-pr-threads で過去スレッド整理) を **1 つの skill 呼び出しで完結** させる thin orchestrator。

`compose-review` は **sub-agent を立てず現在コンテキストで直接呼ぶ** (Step 3 参照)。理由は次の 3 つ:

1. **結果を同期的に受け取る必要がある**: ホストは sub-agent を background 化することがある (`run_in_background: false` が無視される事例をリモート実行環境で実測。`scan-diff-findings` Step 2)。`compose-review` が background 化されると本 skill は完了を待ってターンを明け渡すしかなく、headless CI ではそのまま投稿されずに終わりうる。finder の background 化は `compose-review` 5-1 の自前レビューが取りこぼしを補うが、`compose-review` 自体の background 化を補う仕組みは無い。
2. **手動 `/code-review` の findings を採用する運用** (`compose-review` 5-2「`code-review` の呼び出し可能性判定」の例外) は、同じコンテキストに findings が残っていることが前提。sub-agent からは親のコンテキストが見えない。
3. Agent ツールを持たない caller / ホストでも同じ手順で動き、sub-agent 起動のオーバーヘッドも無い。

「外部レビューの fan-out を成立させるため」は理由ではない。sub-agent のネスト起動が可能なので (既定でメイン会話から 3 階層まで。`CLAUDE_CODE_MAX_SUBAGENT_SPAWN_DEPTH` で変更可)、上限の範囲内なら sub-agent の中でも fan-out は動く。トレードオフとして、大きい PR 差分 + 外部レビューの実行が orchestrator のコンテキストを膨らませる点は許容する。

## 入力 (任意, caller から prompt 経由で渡される想定)

すべて省略可。省略時の挙動は各項目に記載。

- `OWNER` / `REPO` / `PR_NUMBER`: 対象 PR の識別情報。省略時は後述の手順で自動取得する。
- `MAX_INLINE_COMMENTS`: インライン指摘の総数上限。正の整数または `unlimited`。`compose-review` にそのまま転送する。
- `THREAD_RESOLVE_SCOPE`: `resolve-pr-threads` に渡す resolve 範囲。`all` / `own` / `none`。省略時は `all`。
- `SELF_LOGIN` (任意, `THREAD_RESOLVE_SCOPE=own` 時): 自身を判定するための `author.login`。caller が判明していれば渡す。Step 5 で `resolve-pr-threads` に転送される。
- `EXPECTED_HEAD_SHA` (任意): 委譲元が確定したレビュー対象の 40 桁小文字 hex SHA。指定時は Step 2 と投稿直前に API の現 head と照合する。不一致なら投稿・resolve をせず停止する。
- `DELEGATION_ID` (任意): 委譲依頼の小文字 UUID。指定時は Step 4 で Review 本文に識別マーカーを付ける。`EXPECTED_HEAD_SHA` と組にして渡す。不正な形式や片方だけの指定は API 書き込み前にエラー停止する。両方未指定なら従来の手順を使う。

caller プロジェクト固有の方針 (技術観点 / スタイル上書き / 全方針置換) は **プロジェクト指示ファイル** に置く運用。読み込み手順は `compose-review` skill 側に集約しているため、本 skill では扱わない。

## 手順

`EXPECTED_HEAD_SHA` / `DELEGATION_ID` が渡された場合は上記の形式と組を先に検証する。依頼 ID は `^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$` と一致する値だけを受け付ける。

### Step 1. PR 識別情報と GitHub アクセスチャネルを確定する

#### 1-1. OWNER / REPO (pure-git)

caller から渡されていればそれを使う。未指定なら `git remote get-url origin` の URL から抽出する (SSH 形式 / HTTPS 形式の両対応: `git remote get-url origin | sed -E 's#\.git$##; s#.*[:/]([^/]+/[^/]+)$#\1#'`。先に末尾 `.git` を除去してから最後の 2 セグメントを取る。1 段で `(\.git)?` を末尾任意にすると貪欲マッチで `repo.git` ごと拾い `.git` が残るため 2 段に分ける)。**抽出元の URL がローカルパスでないことと、抽出結果が `^[^/]+/[^/]+$` に一致することの両方を検証する** (リモート / ローカルパスの判定規則は `compose-review` Step 1 の cross-repo 判定を正典として参照する。`file://` 以外の `scheme://` か、最初の `/` より前に `:` がある scp 形式だけがリモートで、`./` の付かない相対パスや Windows のドライブパスはローカル) — 末尾スラッシュ付き URL では sed が非マッチで URL 全体を返し、ローカルパス remote (`/srv/git/myrepo.git` → `git/myrepo`) では形式チェックだけ通って誤った owner/repo になる。どちらもそのまま渡すと `gh api repos/...` が 404 になり、CHANNEL 判定や停止理由を誤らせる。一致しなければ、gh が使える環境では `gh repo view --json nameWithOwner -q .nameWithOwner` を試し、それでも得られなければ caller に `OWNER`/`REPO` の明示を促してエラー停止する (gh で解決できる環境まで止めないため、補助を先に試す)。

#### 1-2. GitHub アクセスチャネル (`CHANNEL`) の解決

後続 step の GitHub API 操作 (Step 2 の PR メタ / reviewThreads / CI ログ取得、Step 4 の投稿、Step 5 の resolve) で使うチャネルを本 step で 1 回だけ確定し、`CHANNEL` として保持する。値は `gh` / `mcp` / `gh-rest` の 3 つ。gh チャネルは REST (`gh api repos/...` / Review 投稿 / CI ログ) と GraphQL (`gh pr view` / reviewThreads の取得 / スレッドへの reply・resolve) の両方を使うので、**gh の probe は REST と GraphQL の 2 本を打つ**:

```bash
# REST probe
gh api repos/<OWNER>/<REPO> --jq .full_name

# GraphQL probe (後続 step と同じ repository 起点のクエリで、対象リポジトリまで届くかを確かめる)
gh api graphql \
  -f owner=<OWNER> \
  -f name=<REPO> \
  -f query='query($owner: String!, $name: String!) { repository(owner: $owner, name: $name) { nameWithOwner } }' \
  --jq .data.repository.nameWithOwner
```

1. REST probe と GraphQL probe が両方とも exit code 0 で終わる → `CHANNEL=gh`。成否は exit code で判定し、出力の有無では判定しない (gh は HTTP エラーのときもエラー本文を stdout に出すので、「非空なら成功」とすると 403 を成功と取り違える)。
2. 1 が不成立で、GitHub MCP サーバーのツールで PR の読み取りと Review の作成・submit ができる (執筆時点の名前では `pull_request_read` と `pull_request_review_write` に当たるツールが同じサーバーにある) → `CHANNEL=mcp`。特定の接頭辞 (`mcp__github__` 等) の有無では判定しない (下記「MCP ツール名の扱い」)。GitHub に関わる MCP サーバーがあっても、これがそろわなければ (例: インラインコメントの作成だけができるサーバー) `CHANNEL=mcp` にしない。ツール名だけが deferred tool として見えている場合も、ToolSearch 等で読み込めば使えるので「利用可能」とみなす (method がそろっているかは読み込んだ schema で確かめる)。1 が不成立になるのは、gh が使えない場合 (未インストール / 未認証 / 403) と、**REST は通るが GraphQL だけが遮断される場合** の 2 通り。後者は Claude Code のクラウドセッション (web / remote) で起きる: gh はプロキシ経由で REST に届くが、GraphQL は HTTP 403 (`GitHub GraphQL is not available from Claude Code sessions`) で拒否される。ここで gh を選ぶと、Step 2 の `gh pr view` と reviewThreads 取得、Step 5 の reply / resolve が途中で失敗する。だから REST probe の成功だけで gh を選ばない。
3. 1 / 2 が不成立で、REST probe が exit code 0 で終わり、GraphQL probe が **GraphQL の提供自体を拒む 403** (stdout と stderr を合わせた出力に `GitHub GraphQL is not available` を含む。gh は HTTP エラーの本文を stdout に出すので、stderr だけを見ない) で失敗していた → `CHANNEL=gh-rest` (gh の REST だけを使う)。MCP の無いクラウドセッションがこれに当たる。GraphQL probe がそれ以外 (5xx / rate limit / 権限不足等) で失敗した回は gh-rest にせず 4 に進む (一時的な失敗で resolve を黙って落とさないため)。gh チャネルで GraphQL を使う箇所は REST に置き換える (Step 2 の各箇条の `CHANNEL=gh-rest`)。REST に代わりの無い過去スレッドの resolve (Step 5) だけは見送り、レビューの投稿までは行う。
4. どれも不可 → エラー停止し、caller に「gh を認証するか、GitHub MCP を接続してほしい」と報告し、probe のエラー出力を添える。REST probe だけが成功していた場合は、GraphQL probe が 3 の 403 以外で失敗したことと、一時的なエラーなら再実行で解消しうることを添える。

優先順は gh → MCP → gh-rest。gh-rest を最後にするのは、resolve ができない分だけ gh / MCP より機能が欠けるため。MCP があるなら、gh の REST が通っていても MCP を選ぶ。

クラウドセッションの GraphQL 403 の応答本文は、代わりに CCR 専用の REST ルート (`/repos/{owner}/{repo}/pulls/{n}/ccr/review_threads` 等) を案内するが、本 skill 群はこれを使わない (gh-rest でも使わない。理由は README「GitHub アクセスチャネル」)。GraphQL probe が失敗したら 2 / 3 / 4 に従う。

gh と MCP は**対等な正規チャネル** (MCP は劣化代替ではない)。GitHub Actions では通常 gh だけが (REST・GraphQL とも) 使え、クラウドセッションでは gh が REST 限定なので MCP だけが全 step を通せる。だからどちらか一方に決め打ちしない。gh-rest は、そのどちらも使えないときに、resolve 以外を通すための縮退チャネル。確定した `CHANNEL` は Step 4 (`post-pr-review`) / Step 5 (`resolve-pr-threads`) にもそのまま転送し、skill 間で判定をブレさせない。

##### MCP ツール名の扱い (本 plugin 共通の正典)

本 plugin の SKILL.md に出てくる MCP のツール名 (GitHub MCP の `pull_request_read`、claude-code-remote MCP の `send_message` など)・method・引数名は、執筆時点の名前を **例として** 書いたもの (GitHub MCP は GitHub 公式の github-mcp-server)。実際の名前は実行環境で変わるため、次のように読み替える。

- **接頭辞を決め打ちしない**: ツールの完全な名前は `mcp__<サーバーの登録名>__<ツール名>` で、登録名は MCP の接続のしかたで変わる (例: `github` / plugin 経由の別名)。本文には接頭辞を書いていない。接頭辞 (登録名) とツールの説明からどのサーバーのツールかを見分け、目的のサーバーのツールのうち末尾が本文の名前と一致するものを使う。末尾が同じでも別のサーバーのツール (例: メールの `send_message`) は使わない。
- **1 回の実行では 1 つのサーバーに揃える**: 同じ種類のサーバーが複数つながっている (例: GitHub MCP が 2 つ) ときは、次の規則で 1 つを選び、その実行の間使い続ける。単独で呼ばれた skill も同じ規則で選ぶので、`run-pr-review` から呼ばれた skill と同じサーバーになる。GitHub MCP では、本 step の 2. の条件 (PR の読み取りと Review の作成・submit) を満たすサーバーのうち、本 plugin が使うほかの操作 (pending review へのコメント追加・スレッドへの返信・resolve・ジョブログの取得) がいちばん多くそろうものを選ぶ。それでも複数残れば、登録名の辞書順で最初のものにする。pending review の作成とコメント追加を別のサーバーで行うと、認証ユーザーが違って組み立てが壊れるため。
- **schema を正とする**: ツール名・method・引数名はサーバーのバージョンでも変わる。呼ぶ前にツールの説明と引数を見て (遅延ロードの環境では、method や引数で判断する前に schema を読み込む)、本文に書いた目的に合うものを選ぶ。本文の引数名や必須かどうかが schema と食い違えば、schema に従う (名前が変わっただけで同じ意味の引数が schema にあれば、それに渡す)。同じ意味の引数が schema に無いときは、本文が値を指定している引数 (例: `commitID` / `event`) を黙って落とさず、その操作ができないものとして扱う。
- **見当たらなければ探す**: 本文の名前のツールが一覧に無いときは、すぐに「使えない」と結論しない。ツールの一覧 (遅延ロードされる環境ではツール検索) から目的に合うものを探す。代わりに使うのは、本文のツールと同じ対象に同じ操作をするものに限る (例: スレッドへの返信の代わりに PR へのコメントを投稿しない)。
- **見つからなければ失敗として扱う**: その操作が失敗したものとして扱い (続けるか停止するかは、各 skill のその操作が失敗したときの扱いに従う)、ツールが見つからなかったことを caller に報告する。
- **禁止は目的で決まる**: 「GitHub に書き込むツールを使わない」等の禁止は、本文に名前が挙がっていないツールにも及ぶ。

ほかの skill で MCP のツールを使う箇所も、この節に従う。

#### 1-3. PR_NUMBER

caller から渡されていればそれを使う。未指定なら現在のブランチ (`git rev-parse --abbrev-ref HEAD`) に紐づく open PR を引く:

- `CHANNEL=gh` / `CHANNEL=gh-rest`: `gh api -X GET repos/<OWNER>/<REPO>/pulls -f head=<OWNER>:<現在ブランチ名> -f state=open --jq 'map(.number)'` で open な PR の番号の配列 (例: `[73]`) を得る。exit code が非 0 (HTTP / ネットワーク / jq のいずれかのエラー) なら、stdout と stderr をすべて添えて API エラーとして停止する。
- `CHANNEL=mcp`: PR 一覧のツール (現行は `list_pull_requests`) を `owner` / `repo` / `head=<OWNER>:<現在ブランチ名>` / `state=open` で呼ぶ。ツールがエラーを返した場合と、応答が PR の配列でない場合は、その内容を添えて API エラーとして停止する。

どちらのチャネルも、返った配列がちょうど 1 件ならその PR の番号を使う。API エラーを「PR が無い」と取り違えると、caller に PR 番号の明示を促すだけで本当の原因 (リポジトリがセッションに追加されていない / 認証切れ等) が伝わらないので、件数の判定は API 呼び出しが成功した回だけ行う。gh 経路を `gh pr view <ブランチ名>` にしないのは、open な PR が無いと同じブランチの close / merge 済み PR を返すため。リポジトリは Step 1-1 で確定した `OWNER`/`REPO` をパスで明示する (gh のデフォルトリポジトリ設定に頼ると、origin から抽出した `OWNER`/`REPO` と別リポジトリの PR を引いて Step 2 以降と食い違うため)。

紐づく PR が無い場合 (0 件) と、open な PR が複数返った場合 (同じ head から別 base への PR) はエラーとして停止し、どちらだったか (件数) を添えて caller に明示的に PR 番号を渡すよう促す (どれか 1 つを選ぶと、意図しない PR にレビューを投稿しうるため。gh / mcp で同じ扱い)。**fork からの PR に注意**: PR head が fork リポジトリにある場合、head owner は `OWNER` (base 側) と異なるため、上記の pure-git 由来 `OWNER` を使った検索 (gh / mcp とも `head=<OWNER>:...` で絞る) では 0 件になりうる。この場合は「紐づく PR を自動特定できなかった」として停止し、caller に `PR_NUMBER` の明示 (と cross-repo なら base 側 `OWNER`/`REPO`) を促す (誤った PR を掴むより明示を求める方が安全)。

`OWNER` / `REPO` / `PR_NUMBER` の 3 つすべてが非空で、`PR_NUMBER` が正の整数 (`^[1-9][0-9]*$`) であることを確認してから次 step に進む。1 つでも空文字 / 未取得が混じると `compose-review` がローカルモードに falls through する可能性があるため、本 step で弾く責務は本 skill にある。

### Step 2. PR 状態と context を取得する

`EXPECTED_HEAD_SHA` 指定時は、以下の PR メタ情報の head SHA と一致することを先に確認する。不一致・取得不能なら Step 3〜5 を行わず Step 6 へ進む。

本 step の取得はすべて Step 1 で確定した `CHANNEL` の経路で行う。cwd の git remote と PR の所属リポジトリが異なる場合 (ドッグフーディングや別リポジトリ向け caller) に意図しない PR を参照しないよう、対象リポジトリは常に明示する: `CHANNEL=gh` では Step 1 で確定した `OWNER`/`REPO` を `--repo <OWNER>/<REPO>` で必ず明示し (`gh api graphql` は除く)、`CHANNEL=gh-rest` では `gh api repos/<OWNER>/<REPO>/...` のパスに含め、`CHANNEL=mcp` では各ツールの必須引数 `owner` / `repo` に Step 1 の値を渡す (引数が必須なので明示が内在化される)。

- **PR メタ情報** (title / body / head ref / head SHA / base ref):
  - `CHANNEL=gh`: `gh pr view <PR_NUMBER> --repo <OWNER>/<REPO> --json title,body,headRefName,headRefOid,baseRefName,statusCheckRollup` (CI 状態 `statusCheckRollup` も同時に取れる)。
  - `CHANNEL=mcp`: PR 読み取りツール (現行は `pull_request_read`) を method=`get` で呼ぶ (`head.sha` = headRefOid 相当 / `head.ref` = headRefName 相当 / `base.ref` = baseRefName 相当)。
  - `CHANNEL=gh-rest`: `gh api repos/<OWNER>/<REPO>/pulls/<PR_NUMBER> --jq '{title, body, headRefName: .head.ref, headRefOid: .head.sha, baseRefName: .base.ref}'`。CI 状態は下記「CI 状態と失敗ログ」で別に取る。
  - head SHA (`headRefOid`) を控え、Step 4 で `post-pr-review` の `COMMIT_ID` 引数 (force-push / rebase での行ズレによる誤コメント防止) として常時転送する。**ただし `compose-review` が返した `commit_id` が控えた値と異なる場合は、Step 2 と同じ経路 (`CHANNEL` に応じた上記の PR メタ情報の取得) で head SHA を取り直し、`compose-review` の `commit_id` と一致すればそれを転送する** (`compose-review` は Step 1 で force-push を検知すると head を取り直すが、`gh` が使えない環境では API と突き合わせずに決めているため、投稿前に本 skill 側で裏を取る)。**一致しなければ投稿せず停止し、Step 6 で再実行を促す** — API の現 head に差し替えて投稿すると、レビューした差分 (`compose-review` の `commit_id`) と投稿先の head がずれ、コメントの anchor と CI の head SHA 照合が崩れるため。`compose-review` が `commit_id` を返さなかった回だけ控えた `headRefOid` を使う。**`COMMIT_ID` の値の決め方の正典はこの箇条** (Step 4 はここを参照する)。`baseRefName` (PR の base ブランチ名) も控え、Step 3 で `compose-review` の `BASE_BRANCH` として転送する (非 default base の PR で compose-review が git 主経路の base を default branch に誤推定し差分範囲がズレるのを防ぐ)。
- **既存レビュー / コメント** (compose-review に渡す重複指摘抑制用 context):
  - `CHANNEL=gh`: GraphQL で `reviewThreads` を取得する。GraphQL は `-f owner=<OWNER> -f name=<REPO> -F number=<PR_NUMBER>` で渡す (`owner` / `name` は文字列のまま送る `-f`。`-F` は `2048` / `true` / `null` のような値を数値・真偽値・null に変換し、`String!` 変数と型が合わずに失敗する。`number` は `Int!` なので `-F`)。`reviewThreads(first: 100)` は API の 1 ページ上限なので、`pageInfo { hasNextPage endCursor }` を取得し `hasNextPage` が `true` の間 `-F after=<endCursor>` で全件取得する。各スレッドの `path` / `line` / `comments.nodes[].body` まで取る。
  - `CHANNEL=mcp`: PR 読み取りツールを method=`get_review_comments` で呼ぶ。スレッド単位で `path` / `line` / 各コメント `body` が返る。`pageInfo.hasNextPage` が `true` の間 `after=<endCursor>` を付けて全件取得する (`perPage` は最大 100)。
  - `CHANNEL=gh-rest`: REST のレビューコメント一覧 `gh api "repos/<OWNER>/<REPO>/pulls/<PR_NUMBER>/comments?per_page=100&page=<N>"` を `<N>=1` から順に、返った件数が 100 未満になるまで取る (`--paginate` は途中のページで黙って止まる環境があるので使わない)。REST にはスレッドの単位が無いので、`in_reply_to_id` が無いコメントをスレッドの先頭とし、`in_reply_to_id` が先頭の `id` を指すコメントをその返信としてまとめる。位置は先頭コメントの `path` と `line` (outdated で `line` が `null` なら `original_line`。ファイル単位のコメントで両方 `null` なら `path` だけ) を使う。resolve 済みかは REST では分からないので、gh / mcp と同じく resolve 済みのスレッドも含める。
  - 整形 (チャネル共通): 各スレッドを `<path>:<line> - <主旨 1〜2 文要約>` の形式で 1 行ずつ整形し改行で連結したテキストを **`EXISTING_THREADS_CONTEXT`** として保持する (`path:line` を必ず併記。自由文の段落要約では位置が落ちて dedupe 精度が下がる)。要約はコメント本文 (コード断片 / 設定例 `ENV=production` 等を含み得る) から作るため、各要約内の改行は除去して 1 スレッド 1 行に保ち、`^[A-Z_]+=` 行頭パターンが生じる場合は `CI_FAILURE_CONTEXT` と同様に先頭にスペース 1 文字を入れて escape する (compose-review 側 KEY=VALUE parser の早期切断防止。context 2 値で escape 方針を揃える)。
- **CI 状態と失敗ログ**: 失敗ジョブがあれば **失敗したジョブのログだけをピンポイントで読む** (全ジョブ一括のログ取得はログが巨大化しトークン上限超過 / タイムアウトを招くため使わない)。
  - `CHANNEL=gh`: `statusCheckRollup` に `FAILURE` のジョブがあれば、`statusCheckRollup.contexts[].detailsUrl` の末尾 (`https://github.com/<O>/<R>/actions/runs/<RUN_ID>/job/<JOB_ID>`) から `JOB_ID` を取り、失敗ジョブごとに `gh run view --job=<JOB_ID> --log --repo <OWNER>/<REPO>` で対象ジョブのログのみを取得する (`detailsUrl` に `JOB_ID` が無い旧形式では `RUN_ID` を取り `gh run view <RUN_ID> --log-failed --repo <OWNER>/<REPO>` で失敗 step に絞る)。
  - `CHANNEL=mcp`: PR 読み取りツールを method=`get_check_runs` で呼び head commit の check runs を取得する。加えて **method=`get_status` (combined commit status) も取得する**: `statusCheckRollup` は GitHub Actions の check runs と外部 CI (Jenkins / CircleCI 等) が status API で報告する legacy commit status の両方を集約するが、`get_check_runs` は前者しか返さないため、status API 経由の失敗を取りこぼさないよう `get_status` の `state=failure` / 各 context の `target_url` も併せて見る。check run の `conclusion` が `failure` / `timed_out` / `startup_failure`、commit status の `state` が `failure` / `error` のもの (以下「失敗」。gh-rest も同じ) について `details_url` (check run) / `target_url` (commit status) の末尾から `RUN_ID` / `JOB_ID` を取り (GitHub Actions の URL 形式は gh と同じ。外部 CI は自前 URL なのでログ本体は取得せず総括での言及に留める)、GitHub Actions の失敗ジョブごとにジョブログ取得ツール (現行は `get_job_logs`) を `job_id=<JOB_ID>` / `return_content=true` / **`tail_lines=500` (初期値。失敗内容は通常ログ末尾に出るため。見つからなければ値を広げる)** で呼んで対象ジョブのログのみを取得する (`details_url` に `JOB_ID` が無い旧形式では `run_id=<RUN_ID>` + `failed_only=true` + `tail_lines=500`)。全ログの無制限取得はしない (トークン上限超過を招くため。CI_FAILURE_CONTEXT は後段で 2000 文字に丸めるので末尾数百行で十分)。
  - `CHANNEL=gh-rest`: `CHANNEL=mcp` と同じく check runs と combined commit status の両方を見る。check runs は `gh api "repos/<OWNER>/<REPO>/commits/<headRefOid>/check-runs?per_page=100&page=<N>"` を返った `check_runs` が 100 件未満になるまで取り、commit status は `gh api "repos/<OWNER>/<REPO>/commits/<headRefOid>/status?per_page=100&page=<N>"` を返った `statuses` が 100 件未満になるまで取る。上の「失敗」に当たるものについて、`details_url` / `target_url` から `RUN_ID` / `JOB_ID` を取る (URL 形式と外部 CI の扱いは `CHANNEL=mcp` と同じ)。GitHub Actions の失敗ジョブごとに `gh api repos/<OWNER>/<REPO>/actions/jobs/<JOB_ID>/logs > <一時ファイル>` でログを取り、exit code が 0 のときだけその末尾 500 行 (`tail -n 500 <一時ファイル>`) を読む (パイプで `tail` に渡すと gh の失敗が exit code に出ず、エラー本文をログと取り違えるため)。失敗したら、そのジョブは `CI_FAILURE_CONTEXT` に「ログを取得できなかった」と書く。URL に `JOB_ID` が無い旧形式では、`RUN_ID` ごとに 1 回だけ `gh api "repos/<OWNER>/<REPO>/actions/runs/<RUN_ID>/jobs?filter=latest&per_page=100&page=<N>"` を返った `jobs` が 100 件未満になるまで呼んで `conclusion` が上の「失敗」に当たるジョブの `id` を取り、同じくジョブごとにログを読む。
  - 整形 (チャネル共通): 要点を **`CI_FAILURE_CONTEXT`** として整形する: 1 失敗ごとに `<ジョブ名>: <失敗箇所抜粋 1〜数行>` を 1 ブロックとし、空行で区切って連結する。ANSI escape は除去し、全体は 2000 文字以内に丸める (超過分は `(...truncated)` で打ち切る)。本値の中に `^[A-Z_]+=` 行頭パターン (例: `ENV=production`) があれば、compose-review 側の KEY=VALUE parser を破壊しないよう先頭にスペース 1 文字をインデントして escape する。失敗ジョブが無ければ本値は組み立てず、Step 3 で行ごと省略する。

### Step 3. `compose-review` でレビュー本文を生成する (sub-agent を立てず現在コンテキストで直接呼ぶ)

`Skill` ツール (`skill: "compose-review"`) を **現在のコンテキストで直接** 呼び出す。**Task / Agent ツールで sub-agent を spawn しない** — background 化されると結果を同期的に受け取れず投稿前に停止しうるため、および手動 `/code-review` の findings を `compose-review` がコンテキスト上で採用できなくなるため (冒頭の理由 1〜3)。レビュー方針の読み込み (`/pr-review-style-reference` / プロジェクト指示ファイル) ・差分取得・外部レビュースキル併用・本文生成は `compose-review` に委譲し、本 skill 側で再実装しない。

#### 外部レビューの手動併用 (任意, ユーザー向け運用)

`compose-review` Step 5-2 が `code-review` を自動で使う条件と、使えないときに同一セッションで先に `/code-review` を手動実行してその findings を併用する手順は、`compose-review` 5-2「`code-review` の呼び出し可能性判定」を参照 (正典)。本 skill 側で `code-review` を呼ぶ実装は持たない (Step 5-2 の責務)。

#### 渡す引数

`compose-review` に以下を `KEY=VALUE` で渡す (未取得 / 空の行は省略する)。`HANDOFF_PATH` は本 step で生成する **未作成のパス文字列** (例: `/tmp/compose-review-pr-<PR_NUMBER>-<UTCタイムスタンプ>-<ランダム英数字 4〜6 文字>.json`、`UTCタイムスタンプ` は `date -u +%Y%m%dT%H%M%SZ`)。同一秒の再呼び出しでの衝突を避けるため `compose-review` の既定パスと同様にランダムサフィックスを付ける。**ファイルは作らずパス文字列を組み立てるだけ** にする (空ファイルを先に作ると `compose-review` の `Write` が事前 `Read` を要求して書き出しに失敗するため)。長文 value (`EXISTING_THREADS_CONTEXT` / `CI_FAILURE_CONTEXT`) は短い key より後 (末尾) に置く (`compose-review` の KEY=VALUE parser が次の `^[A-Z_]+=` 行までを value とするため、末尾配置で早期切断を防ぐ):

```
MODE=pr
OWNER=<OWNER>
REPO=<REPO>
PR_NUMBER=<PR_NUMBER>
COMMIT_ID=<Step 2 で取得した headRefOid>
BASE_BRANCH=<Step 2 で取得した baseRefName>
MAX_INLINE_COMMENTS=<値>
HANDOFF_PATH=<本 step で生成した /tmp/compose-review-pr-<PR_NUMBER>-<UTCタイムスタンプ>-<ランダム英数字>.json のパス文字列>
EXISTING_THREADS_CONTEXT=<Step 2 で組み立てたテキスト>
CI_FAILURE_CONTEXT=<Step 2 で組み立てたテキスト>
```

#### 戻り値の扱い

`compose-review` は完成 JSON を `HANDOFF_PATH` に書き出し、最終メッセージとして「`HANDOFF_PATH` を `Read` して続行せよ」という継続指示を返す。`compose-review` の完了は本 skill の途中経過なので、戻ったら `Read` ツールで `HANDOFF_PATH` (本 skill が Step 3 で渡したパス) を読み、同じ応答の中で Step 4 → Step 5 → Step 6 まで続ける。現在コンテキストでの直接呼びには Task ツールのような戻り境界が無く、ここで応答を終えると PR に何も投稿されないまま止まる。

`Read` で取得した `HANDOFF_PATH` の中身は PR モードの JSON (`mode` / `body` / `event` / `comments[]` / `label_counts` / `external_review` / `escalation` / `commit_id`) または error JSON。これを parse して各フィールドを読み取り、後続 step に渡す:

- **`{"error": ...}` だけだった場合** → Step 4 / 5 は実行せず停止し、Step 6 の caller 報告でそのメッセージを転送する。
- **`HANDOFF_PATH` の `Read` が失敗した (file-not-found 等。compose-review が JSON を書き出す前に停止した場合に起こりうる)、`mode` が `"pr"` でない、または JSON として読めない (壊れている / 必須フィールド `body`・`event`・`comments` の欠落) 場合** → 整合性エラーとして Step 4 / 5 は実行せず停止し、Step 6 で「compose-review のハンドオフ JSON が取得できなかった / 想定形式でなかった」旨を caller に報告する (壊れた / 欠落した入力のまま post-pr-review へ進めない)。
- **正常時** → `body` / `event` / `comments` / `label_counts` / `external_review` / `escalation` / `commit_id` を Step 4 に渡し、**Step 4 → Step 5 → Step 6 を順に必ず実行する**。**唯一の例外は Step 2 の head SHA 照合で停止した回**: `compose-review` の `commit_id` が控えた `headRefOid` と異なり、API で取り直した現 head とも一致しなかった場合は、Step 4 (投稿) と Step 5 (resolve) を **両方とも実行せず** Step 6 だけを行う (ずれた head に投稿しないため。resolve も現 head に対するレビューを前提にしているので同じく行わない)。`commit_id` は差分なし時も含めて compose-review 側で **必須** (契約上)。万一欠落しているなら整合性違反としてログに 1 行記録した上で、Step 2 で取得済の `headRefOid` を defensive fallback として使う (Review 投稿自体は継続する)。
  - `external_review` も compose-review 側で必須 (契約上) だが、**欠落 / 壊れていても投稿は止めない**。本 skill は **欠落しているかどうかだけ** を見る (値が正しいかは判定しない。判定は `post-pr-review` のスクリプトに一元化している)。**欠落** なら `EXTERNAL_REVIEW` を渡さずに `post-pr-review` を呼び (`AI-REVIEW-EXTERNAL` 行が省略される)、Step 6 の報告では外部レビュー行を `不明 (compose-review が external_review を返さず)` と明記する。**それ以外** は値を直さず **そのまま** 1 行 JSON にして `EXTERNAL_REVIEW` として渡す。値が壊れていればスクリプトが行を省略し、`EXTERNAL_REVIEW` の `line_omitted` 警告を返す (Step 6 の扱い参照)。**黙って省略しない** — 「情報なし」と「正常併用」を取り違えさせないため。
  - `escalation` も compose-review 側で必須 (契約上) だが、**欠落 / 壊れていても投稿は止めない**。`external_review` と同じく本 skill は **欠落しているかどうかだけ** を見る。**欠落** なら `ESCALATION` を渡さずに `post-pr-review` を呼び (`AI-REVIEW-ESCALATE` 行が省略される)、Step 6 の報告では「エスカレーション判定: 不明 (compose-review が escalation を返さず)」と 1 行明記する。`escalate` が boolean の `false` なら Step 4 の規則どおり渡さない。**それ以外** (`escalate: true` に加え、壊れた値も含む) は直さず **そのまま** `ESCALATION` として渡す。値が壊れていればスクリプトが行を省略し、`ESCALATION` の `line_omitted` 警告を返すので、Review body は渡さない場合と同じになる (Step 6 の扱い参照)。**黙って省略しない** — 「判定なし」と「判定した結果エスカレーション不要」を取り違えさせないため。
  - `label_counts` も compose-review 側で必須 (契約上) だが、**欠落 / 壊れていても投稿は止めない**。本 skill は **欠落しているかどうかだけ** を見る。**欠落** なら `LABEL_COUNTS` を渡さず `post-pr-review` 側の `comments[]` 集計にフォールバックさせ、その旨を Step 6 の報告に 1 行添える。**それ以外** は直さず **そのまま** `LABEL_COUNTS` として渡す (壊れていれば スクリプトが `comments[]` 集計にフォールバックし、`fallback_to_comments` 警告を返すので、それを Step 6 に転記する)。どちらの場合も `MAX_INLINE_COMMENTS` 省略分は機械可読サマリ行の件数に反映されないが、**「`must=0` かつ `should=0`」という複合条件での判定は安全側に倒れる**。`should` 単独では倒れないため個々の件数を根拠にしないこと (詳細は `post-pr-review` の `references/machine-readable-lines.md`)。

### Step 4. `post-pr-review` skill でレビューを投稿する

`EXPECTED_HEAD_SHA` 指定時は、投稿の直前に Step 2 と同じ API から head を再取得する。現 head と `compose-review` の `commit_id` がともに `EXPECTED_HEAD_SHA` と一致することを必須にし、不一致・取得不能・`commit_id` 欠落なら投稿も Step 5 の resolve もせず Step 6 へ進む。この場合は SHA の取り直しや defensive fallback で依頼対象を変えない。

`DELEGATION_ID` 指定時は、`compose-review` から受け取った `body` の末尾に空行と `<!-- delegate-pr-review:request=<DELEGATION_ID> -->` の独立した 1 行を付けて渡す。このマーカーは依頼識別用で、`AI-REVIEW-RESULT` 等の公開契約は変えない。他の payload 値は加工しない。

Step 1 の `OWNER` / `REPO` / `PR_NUMBER` / `CHANNEL` と Step 3 で得たレビュー本文を `post-pr-review` skill に Skill ツール経由で渡し、**1 つの Review として** 投稿する (CHANNEL に応じた投稿方式は `post-pr-review` の責務。本 skill では再実装しない)。`gh pr comment` / `gh pr review` / MCP の個別コメント投稿ツールでの個別投稿はしない。

`compose-review` 出力 → `post-pr-review` 入力の対応 (加えて Step 1 の `CHANNEL` を `CHANNEL=<値>` としてそのまま転送する):

| compose-review 出力 | post-pr-review 入力 |
|---|---|
| `body` | `body` |
| `event` | `event` |
| `comments` | `comments` |
| `label_counts` | `LABEL_COUNTS` (1 行の JSON 文字列として渡す。例: `LABEL_COUNTS={"must":1,"should":2,"nit":0,"question":0,"pre_existing":0,"other":0}`) |
| `commit_id` | `COMMIT_ID` |
| `mode` | (転送しない / 本 skill が `"pr"` 整合性チェック後に破棄。post-pr-review は `mode` を受け付けないため `--input` に含めると 422 になる) |
| `external_review` | `EXTERNAL_REVIEW` (1 行の JSON 文字列として渡す。例: `EXTERNAL_REVIEW={"skill":"scan-diff-findings","mode":"agent","verify_degraded":false,"finders":5,"finders_expected":5,"findings":9}`)。`post-pr-review` が Review body に `<!-- AI-REVIEW-EXTERNAL: ... -->` として埋め込むため、**GitHub 上にも外部レビュー併用の機械可読な痕跡が残る**。加えて本 skill 自身も Step 6 の報告に使う |
| `escalation` | **`escalate` が `true` のときだけ** `ESCALATION` として渡す (`escalate` が boolean の `false` 以外 — 壊れた値を含む — ならそのまま渡す。Step 3 の戻り値の扱い参照) (1 行の JSON 文字列。例: `ESCALATION={"escalate":true,"reasons":["外部から見える挙動の変更: ...","共通部品の変更が複数画面へ波及: ..."]}`)。`post-pr-review` が Review body に `<!-- AI-REVIEW-ESCALATE: escalate=1 reasons=2 -->` として埋め込み、CI はこの行を読んで該当者をレビュアーに追加できる。**レビュアーの追加は caller (CI) の責務** で、本 skill も `post-pr-review` も行わない (誰をアサインするかはプロジェクト固有)。`escalate` が `false` のときは **`ESCALATION` を渡さない** (下記参照)。転送の有無に関わらず本 skill 自身は Step 6 で常に 1 行報告する |

`ESCALATION` を転送するときは **必ず 1 行の JSON にシリアライズする** (`reasons[]` の各要素から改行を除去する)。`reasons` は自由文 (レビュー対象の差分内容に影響されうる) なので、改行が混ざると後続行が別 key として解釈され `post-pr-review` の `KEY=VALUE` parse が壊れる (`LABEL_COUNTS` / `EXTERNAL_REVIEW` と同じ制約。`reason` 自由文を含む `EXTERNAL_REVIEW` より更に壊れやすい前提で扱う)。1 行に収められない場合は **`reasons` を空配列にして `escalate` だけを転送する** (行は `reasons=0` で出る。理由本文は `body` の `## エスカレーション` セクションに残るので情報は失われない)。

`escalation` を **`escalate: true` の回だけ転送する**のは、エスカレーション基準を持たない caller (プロジェクト指示ファイルに基準の記載が無い = 大多数) の Review body に `AI-REVIEW-ESCALATE` 行を足さないため。`compose-review` は基準が無い回も `escalation` を `{"escalate": false, "reasons": []}` として **必ず返す** 契約 (フィールドを省略しない) なので、これを無条件に転送すると全 PR の Review body に `<!-- AI-REVIEW-ESCALATE: escalate=0 reasons=0 -->` が付き、この機能を使っていない caller の出力が変わってしまう。`escalate: false` は CI にとって何のアクションも生まない値 (レビュアー追加の信号は `escalate=1` のみ) なので、転送しないことで失われる情報は無い。**`escalate: false` だった回も Step 6 の報告では `エスカレーション: 不要` と 1 行出す** (黙って落とさない)。`escalation` の欠落 / 破損で転送しなかった回は「不要」ではなく `不明` と報告する (Step 3 の戻り値の扱い参照。両者を取り違えさせない)。

`label_counts` の転送は **Review body の機械可読サマリ行 (`<!-- AI-REVIEW-RESULT: must=… -->`) の件数を正確にするため**に必要 (`post-pr-review` は `LABEL_COUNTS` が無ければ `comments[]` から集計するが、それでは `MAX_INLINE_COMMENTS` で省略された指摘が件数から落ちる)。サマリ行は CI (required status check 等) がパースする契約なので、`compose-review` が返した値をそのまま転送し、本 skill 側で再集計・加工しない。`COMMIT_ID` も CI が「head SHA に対するレビューか」を review の `commit_id` で判定する前提のため常時転送する。**値の決め方は Step 2 の head SHA の箇条に従う** (ここで別の規則を持たない。規則が 2 箇所にあると force-push race の回にどちらに従うかで転送値が揺れるため)。

最終 Payload の組み立て (機械可読行の付与・件数集計。`post-pr-review` の `scripts/build-review-payload.sh` が担う) と投稿の実行 (`CHANNEL` に応じた `gh api .../reviews --input` または MCP での pending review 組み立て) は呼び先の `post-pr-review` 側で行うため、本 skill 側で先回りして Payload ファイルを書いたり API を叩いたりしない。上表の `LABEL_COUNTS` / `EXTERNAL_REVIEW` / `ESCALATION` は `compose-review` の値をそのまま渡せばよく、parse 可否の判定もスクリプトが行う (壊れた値を本 skill 側で直さない)。

### Step 5. `resolve-pr-threads` skill で過去スレッドを整理する

`EXPECTED_HEAD_SHA` 指定時は、投稿が完了した後にも API の現 head を再取得する。投稿中に head が変わった場合や取得不能の場合は、スレッドへの返信・resolve を行わず Step 6 へ進む。投稿済み Review の ID・URL・`commit_id` は保持し、投稿成功と「head の再照合により過去スレッド整理を見送った」ことを分けて報告する。Review は再投稿しない。

Step 1 の PR 識別情報 / `CHANNEL` と `THREAD_RESOLVE_SCOPE` (省略時 `all`) を `resolve-pr-threads` skill に渡して呼び出す。`THREAD_RESOLVE_SCOPE=none` の場合は呼び出すが skill 側で skip される。

`THREAD_RESOLVE_SCOPE=own` の場合、caller から `SELF_LOGIN` が渡されていれば一緒に渡す。

`CHANNEL=gh-rest` でも呼ぶ。`resolve-pr-threads` はスレッドに触れずに「resolve を見送った」と返すので、それを Step 6 で報告する。

### Step 6. caller への報告

以下を簡潔に caller へ返す:

- 投稿した Review の数値 ID・URL・`commit_id` (Step 4 のレスポンスから取得した値。取れなければ不明と明記し、時刻や同じ author から推測しない)。投稿後に Step 5 が失敗しても、この投稿結果を失敗理由と分けて返す。
- インライン指摘件数 / ラベル別件数内訳 (優先度順、`[must]` / `[should]` 等、件数>0 のもの)
- **外部レビュー併用の有無** (`compose-review` の `external_review` から。`skill != "none"` なら `<skill> (fan-out: <mode> / finder <finders>/<finders_expected> / findings <findings> 件)`。**`finders` または `finders_expected` が `null` の場合は `finder …` の部分を省く** (`fanout` を返さない `code-review` 等を併用した回では、`mode` の値や自動・手動を問わず必ず `null` になるため、`null/null` と描画すると取得不能なのか 0 観点なのか判別できない)。`mode="inline"` なら「独立性は限定的」、`mode="partial"` なら「観点欠落あり」、`mode="empty"` なら「外部は対象差分なしと判定」、`verify_degraded=true` なら「外部由来の指摘は未検証」を添える。`skill == "none"` なら `未併用 (<reason>)`。フィールド欠落時は `不明 (compose-review が external_review を返さず)`、`post-pr-review` が `EXTERNAL_REVIEW` の `line_omitted` 警告を返した場合は `不明 (compose-review の external_review が不正: <警告の reason>)` と明記する。「不正」かどうかは本 skill が判断せず、この警告の有無だけで決める)。外部レビュー併用は `compose-review` の主目的なので、退化したまま黙って完了していないかを caller が確認できるよう **常に 1 行報告する**。
- **エスカレーション判定の結果** (`compose-review` の `escalation` から 1 行。`escalate: true` なら `エスカレーション: 要 (理由 <reasons の件数> 件)`、`false` なら `エスカレーション: 不要`。フィールド欠落なら `エスカレーション判定: 不明 (compose-review が escalation を返さず)`、`post-pr-review` が `ESCALATION` の `line_omitted` 警告を返した場合は `エスカレーション判定: 不明 (compose-review の escalation が不正: <警告の reason>)` と明記する。「不正」かどうかは本 skill が判断せず、この警告の有無だけで決める)。これは「その PR を人に見てもらうべきか」の信号なので、`escalate: true` の回を caller が見落とさないよう **常に 1 行報告する** (マージをブロックする判定ではない点も含意として変えない)
- resolve したスレッド件数 (Step 5 の戻り値)。`resolve-pr-threads` が gh-rest のため見送ったと返した回 (`THREAD_RESOLVE_SCOPE=none` で skip した回は除く) は件数の代わりに「過去スレッドの resolve は見送った (gh の GraphQL が使えず GitHub MCP も無いため。resolve するには GitHub MCP を接続して `resolve-pr-threads` を単独で実行するか、人が resolve する。`run-pr-review` 全体を再実行すると Review がもう 1 つ投稿される)」と 1 行明記する
- **Step 2 の head SHA 照合で停止した場合は、投稿も resolve もしていないことを先頭に明記する** (レビューした head / API の現 head の両 SHA を 1 行で併記し、再実行を促す。Review URL・インライン指摘件数・resolve 件数はこの回は出さない。外部レビュー併用とエスカレーション判定の行は `compose-review` の結果としてこの回も出す)
- `label_counts` が欠落していて `LABEL_COUNTS` を渡さなかった場合はその旨 1 行 (機械可読サマリ行が `comments[]` 集計にフォールバックしたことの申告。壊れた値を渡した回は下記の警告の転記で兼ねる)
- **`post-pr-review` が警告 (スクリプトの `warnings[]`。`line_omitted` = 機械可読行を省略した / `fallback_to_comments` = `LABEL_COUNTS` を無視して `comments[]` 集計にした 等) を報告してきた場合は、各警告を Step 6 に 1 行ずつ転記する** (`ESCALATION` / `EXTERNAL_REVIEW` / `LABEL_COUNTS` のいずれでも同様)。特に `ESCALATION` が落ちた回は、本 skill 側の報告が `エスカレーション: 要` でも **Review body に行が無く CI のレビュアー追加が発火していない**ため、転記しないと caller が気づけない (例: `エスカレーション: 要 (理由 2 件) — ただし post-pr-review が ESCALATION を parse できず AI-REVIEW-ESCALATE 行は投稿されていない`)

## 守ること

- 各 step で使う既存資産 (`compose-review` / `post-pr-review` / `resolve-pr-threads`) は **必ず本 skill 経由で利用** する。本 skill 内で同等の処理を再実装してはならない (スタイル参考ガイド・投稿手順・resolve 判定・本文生成の二重管理を防ぐため)。
- `compose-review` は **Task / Agent ツールで sub-agent として起動せず、現在のコンテキストで Skill ツール経由で直接呼ぶ** (background 化による投稿前停止を避け、手動 `/code-review` の findings をコンテキスト上で採用できるようにするため。冒頭の理由 1〜3)。
- `compose-review` から戻っても **そこで応答を終了しない**。`compose-review` の出力は `HANDOFF_PATH` に書き出された中間成果物であり、**戻り後の次アクションは `HANDOFF_PATH` の `Read`**。そこから Step 4 (投稿) → Step 5 (resolve) → Step 6 (報告) を同一応答内で連続実行して初めて本 skill の責務が完了する (現在コンテキスト直接呼びには制御戻り境界が無く、投稿前に停止する事故が起きやすい。詳細は Step 3「戻り値の扱い」冒頭の警告)。
- レビュー方針 (重要度ラベル等) / プロジェクト指示ファイル読み込み / `/pr-review-style-reference` の参照は `compose-review` の責務。本 skill では再実装しない。
- GitHub API 操作は Step 1 で解決した `CHANNEL` の経路に統一し、下流 skill (`post-pr-review` / `resolve-pr-threads`) にも同じ値を転送する。gh が 403 になったことを理由に投稿や resolve を黙って skip しない — MCP チャネルが使えるならそちらで実行する (逆も同様)。どちらも使えず `CHANNEL=gh-rest` になった回に見送るのは resolve だけで、見送ったことは Step 6 で必ず報告する。
- 判定に迷ったら resolve しない / 投稿は 1 つの Review だけ、という既存 skill の安全側ルールはそのまま守る。
