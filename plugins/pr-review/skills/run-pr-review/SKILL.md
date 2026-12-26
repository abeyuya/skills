---
name: run-pr-review
description: PR レビュー全体を 1 コマンドで実行する thin orchestrator。PR 情報取得 / `compose-review` (現在コンテキストで直接呼ぶ) でのレビュー本文生成 / `post-pr-review` でのレビュー投稿 / `resolve-pr-threads` での過去スレッド整理を順に呼ぶ。レビュー方針 (`/pr-review-style-reference` 読み込み / プロジェクト指示ファイル / 本文生成 / `code-review` 等外部レビュースキルの併用) は `compose-review` に委ねる。
---

# run-pr-review skill

PR レビュー一式 (PR 情報取得 → `compose-review` でレビュー本文生成 → `post-pr-review` で投稿 → `resolve-pr-threads` で過去スレッド整理) を **1 つの skill 呼び出しで完結** させる thin orchestrator。3 つの skill はいずれも **現在のコンテキストで Skill ツールから直接** 呼び、同等の処理を本 skill で再実装しない。レビュー方針 (重要度ラベル / プロジェクト指示ファイル / 外部レビューの併用) は `compose-review` の責務。

## 入力 (任意, caller から prompt 経由で渡される想定)

すべて省略可。省略時の挙動は各項目に記載。

- `OWNER` / `REPO` / `PR_NUMBER`: 対象 PR の識別情報。省略時は後述の手順で自動取得する。
- `MAX_INLINE_COMMENTS`: インライン指摘の総数上限。正の整数または `unlimited`。`compose-review` にそのまま転送する。
- `THREAD_RESOLVE_SCOPE`: `resolve-pr-threads` に渡す resolve 範囲。`all` / `own` / `none`。省略時は `all`。
- `SELF_LOGIN` (任意, `THREAD_RESOLVE_SCOPE=own` 時): 自身を判定するための `author.login`。caller が判明していれば渡す。Step 5 で `resolve-pr-threads` に転送される。
- `EXPECTED_HEAD_SHA` (任意): 委譲元が確定したレビュー対象の 40 桁小文字 hex SHA。指定時は Step 2 と投稿直前に API の現 head と照合する。不一致なら投稿・resolve をせず停止する。
- `DELEGATION_ID` (任意): 委譲依頼の小文字 UUID。指定時は `post-pr-review` が Review 本文に識別マーカーを付ける。`EXPECTED_HEAD_SHA` と組にして渡す。不正な形式や片方だけの指定は API 書き込み前にエラー停止する。両方未指定なら従来の手順を使う。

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

`EXPECTED_HEAD_SHA` 指定時は、以下の PR メタ情報の head SHA と一致することを先に確認する。不一致・取得不能なら Step 3〜5 を行わず Step 6 へ進む (以降の照合でも、`EXPECTED_HEAD_SHA` 指定時は SHA を取り直して依頼対象を変えることはしない)。

本 step の取得はすべて Step 1 で確定した `CHANNEL` の経路で行う。cwd の git remote と PR の所属リポジトリが異なる場合 (ドッグフーディングや別リポジトリ向け caller) に意図しない PR を参照しないよう、対象リポジトリは常に明示する: `CHANNEL=gh` では Step 1 で確定した `OWNER`/`REPO` を `--repo <OWNER>/<REPO>` で必ず明示し (`gh api graphql` は除く)、`CHANNEL=gh-rest` では `gh api repos/<OWNER>/<REPO>/...` のパスに含め、`CHANNEL=mcp` では各ツールの必須引数 `owner` / `repo` に Step 1 の値を渡す (引数が必須なので明示が内在化される)。

- **PR メタ情報** (title / body / head ref / head SHA / base ref):
  - `CHANNEL=gh`: `gh pr view <PR_NUMBER> --repo <OWNER>/<REPO> --json title,body,headRefName,headRefOid,baseRefName,statusCheckRollup` (CI 状態 `statusCheckRollup` も同時に取れる)。
  - `CHANNEL=mcp`: PR 読み取りツール (現行は `pull_request_read`) を method=`get` で呼ぶ (`head.sha` = headRefOid 相当 / `head.ref` = headRefName 相当 / `base.ref` = baseRefName 相当)。
  - `CHANNEL=gh-rest`: `gh api repos/<OWNER>/<REPO>/pulls/<PR_NUMBER> --jq '{title, body, headRefName: .head.ref, headRefOid: .head.sha, baseRefName: .base.ref}'`。CI 状態は下記「CI 状態と失敗ログ」で別に取る。
  - head SHA (`headRefOid`) を控える。Step 3 で `compose-review` の `COMMIT_ID` に渡し、戻り後に投稿先の head を決める材料にする。
  - `baseRefName` (PR の base ブランチ名) も控え、Step 3 で `BASE_BRANCH` として渡す (非 default base の PR で `compose-review` が base を default branch と誤推定し、差分範囲がズレるのを防ぐ)。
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

### Step 3. `compose-review` でレビュー本文を生成する

Skill ツール (`skill: "compose-review"`) を **現在のコンテキストで直接** 呼び出す。Task / Agent ツールで sub-agent を spawn しない (理由は `compose-review`「caller 向け呼び出し契約」)。

`compose-review` Step 5-2 が `code-review` を自動で使う条件と、使えないときに `/code-review` を先に手動実行して併用する手順は、`compose-review` 5-2「`code-review` の呼び出し可能性判定」を参照。

#### 渡す引数

以下を `KEY=VALUE` で渡す (未取得 / 空の行は省略する)。`HANDOFF_PATH` は `/tmp/compose-review-pr-<PR_NUMBER>-<UTCタイムスタンプ>-<ランダム英数字 4〜6 文字>.json` の形で **パス文字列だけ** を組み立てる (ファイルは作らない。`compose-review`「入力」節)。長文 value (`EXISTING_THREADS_CONTEXT` / `CI_FAILURE_CONTEXT`) は末尾に置く:

```
MODE=pr
OWNER=<OWNER>
REPO=<REPO>
PR_NUMBER=<PR_NUMBER>
COMMIT_ID=<Step 2 で取得した headRefOid>
BASE_BRANCH=<Step 2 で取得した baseRefName>
MAX_INLINE_COMMENTS=<値>
HANDOFF_PATH=<組み立てたパス文字列>
EXISTING_THREADS_CONTEXT=<Step 2 で組み立てたテキスト>
CI_FAILURE_CONTEXT=<Step 2 で組み立てたテキスト>
```

#### 戻った後

`compose-review` の完了は本 skill の途中経過。**応答を終えずに**、次のコマンドで投稿前の判定と Step 6 の報告に使う値だけを読む (完成 JSON 自体は Step 4 でパスのまま渡すので、本文や指摘を読み直さない):

```bash
jq '{error, mode, commit_id, inline_comments: (.comments | length), external_review, escalation}' '<HANDOFF_PATH>'
```

- **ファイルが無い / JSON として読めない / `error` がある / `mode` が `"pr"` でない** → Step 4 / 5 を行わず Step 6 へ進み、`error` の内容か「compose-review のハンドオフ JSON が取得できなかった / 想定形式でなかった」旨を報告する。
- **それ以外** → 投稿先の head SHA (Step 4 の `COMMIT_ID`) を決める。API の現 head は Step 2 と同じ経路で取り直す:
  - `EXPECTED_HEAD_SHA` 指定時: 現 head を取り直し、現 head と `commit_id` がともに `EXPECTED_HEAD_SHA` と一致すればその値 (`commit_id` の欠落は不一致として扱う)。
  - 未指定で、`commit_id` が Step 2 の `headRefOid` と一致する (または `commit_id` が無い): `headRefOid`。
  - 未指定で、一致しない (`compose-review` が force-push を検知して head を取り直した回): 現 head を取り直し、`commit_id` と一致すればその値。
  - **当てはまらない回と、現 head を取得できない回は、投稿も resolve もせず** Step 6 へ進み、再実行を促す。現 head に差し替えて投稿すると、レビューした差分と投稿先の head がずれ、コメントの anchor と CI の head SHA 照合が崩れるため。

### Step 4. `post-pr-review` skill でレビューを投稿する

`post-pr-review` を Skill ツールで呼び、次を渡す。`compose-review` の値を分解・加工して渡さない (機械可読行の付与・件数集計・欠落や壊れた値の扱い・委譲マーカーの付与は `post-pr-review` のスクリプトが行う):

```
OWNER=<OWNER>
REPO=<REPO>
PR_NUMBER=<PR_NUMBER>
CHANNEL=<Step 1 の CHANNEL>
HANDOFF_PATH=<Step 3 で渡したパス>
COMMIT_ID=<Step 3 で決めた head SHA>
DELEGATION_ID=<入力で渡された回だけ>
```

投稿できなかった回は Step 5 を行わず Step 6 へ進む。

### Step 5. `resolve-pr-threads` skill で過去スレッドを整理する

`EXPECTED_HEAD_SHA` 指定時は、投稿が完了した後にも API の現 head を再取得する。投稿中に head が変わった場合や取得不能の場合は、スレッドへの返信・resolve を行わず Step 6 へ進む。投稿済み Review の ID・URL・`commit_id` は保持し、投稿成功と「head の再照合により過去スレッド整理を見送った」ことを分けて報告する。Review は再投稿しない。

Step 1 の PR 識別情報 / `CHANNEL` と `THREAD_RESOLVE_SCOPE` (省略時 `all`) を `resolve-pr-threads` skill に渡して呼び出す。`THREAD_RESOLVE_SCOPE=none` の場合は呼び出すが skill 側で skip される。

`THREAD_RESOLVE_SCOPE=own` の場合、caller から `SELF_LOGIN` が渡されていれば一緒に渡す。

`CHANNEL=gh-rest` でも呼ぶ。`resolve-pr-threads` はスレッドに触れずに「resolve を見送った」と返すので、それを Step 6 で報告する。

### Step 6. caller への報告

以下を簡潔に caller へ返す:

- 投稿した Review の数値 ID・URL・`commit_id` (Step 4 のレスポンスから取得した値。取れなければ不明と明記し、時刻や同じ author から推測しない)。投稿後に Step 5 が失敗しても、この投稿結果を失敗理由と分けて返す。
- インライン指摘件数 (Step 3 の `inline_comments`) / ラベル別件数内訳 (`post-pr-review` の報告の `counts`。優先度順、件数>0 のもの)
- **外部レビュー併用の有無** — `external_review` を `compose-review` Step 6「`external_review` の 1 行表示」の書式で **常に 1 行**。外部レビュー併用は `compose-review` の主目的なので、退化したまま黙って完了していないかを caller が確認できるようにするため。
- **エスカレーション判定の結果** — **常に 1 行**。`escalate: true` なら `エスカレーション: 要 (理由 <reasons の件数> 件)`、`false` なら `エスカレーション: 不要`、欠落していれば `エスカレーション判定: 不明 (compose-review が escalation を返さず)`。「その PR を人に見てもらうべきか」の信号で、マージをブロックする判定ではない。
- **`post-pr-review` が返した警告 (`warnings[]`) は 1 件 1 行で転記する**。`EXTERNAL_REVIEW` / `ESCALATION` が `line_omitted` の回は、上の 2 行も `不明 (compose-review の値が不正: <警告の reason>)` にする。`ESCALATION` の行が落ちた回は、CI のレビュアー追加が発火していない。
- resolve したスレッド件数 (Step 5 の戻り値)。`resolve-pr-threads` が gh-rest のため見送ったと返した回 (`THREAD_RESOLVE_SCOPE=none` で skip した回は除く) は件数の代わりに「過去スレッドの resolve は見送った (gh の GraphQL が使えず GitHub MCP も無いため。resolve するには GitHub MCP を接続して `resolve-pr-threads` を単独で実行するか、人が resolve する。`run-pr-review` 全体を再実行すると Review がもう 1 つ投稿される)」と 1 行明記する
- **head SHA の照合 (Step 2 / 3) で停止した場合は、投稿も resolve もしていないことを先頭に明記する** (レビューした head / API の現 head の両 SHA を 1 行で併記し、再実行を促す。Review URL・インライン指摘件数・resolve 件数はこの回は出さない。外部レビュー併用とエスカレーション判定の行は `compose-review` の結果としてこの回も出す)

## 守ること

- `compose-review` から戻っても **そこで応答を終了しない**。Step 4 (投稿) → Step 5 (resolve) → Step 6 (報告) を同一応答内で続ける。
- GitHub API 操作は Step 1 で解決した `CHANNEL` の経路に統一し、下流 skill (`post-pr-review` / `resolve-pr-threads`) にも同じ値を転送する。gh が 403 になったことを理由に投稿や resolve を黙って skip しない — MCP チャネルが使えるならそちらで実行する (逆も同様)。どちらも使えず `CHANNEL=gh-rest` になった回に見送るのは resolve だけで、見送ったことは Step 6 で必ず報告する。
