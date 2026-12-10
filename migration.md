# Zig移行の進捗（2026-12-10 時点）

ブランチ: `zig-p1`（作業ツリーはクリーン）

## このセッションで完了したコミット

- `204046e` zig: port the server's navigation into the index
- `b90ba7f` zig: poll the server's indicators into the statusline
- `6d3b36a` zig: follow the workspace on disk for the index
- `85617c5` zig: run the built-in language servers from the server
- `9b468ac` zig: answer lsp_request in the Zig server
- `c998479` zig: answer navigation from the language servers when they can
- `724b4be` zig: store language-server diagnostics and draw their marks
- `1f5bc95` docs: say what the Zig server runs

P5のサーバー側の穴はすべて埋まった。残りはP6（Lua設定・capture・プラグイン）とP7。

## 実装の要点

### ナビゲーション（`zig/server/nav.zig`、`nav_test.zig`）

- ピッカー（ワークスペースシンボル、grep、ドキュメントシンボル）、goto definition系、ホバー、ジャンプリスト、`gf`
- インデックスへの問い合わせは `Job.view` としてサーバーロック外で実行し、`finishViewQuery` が古いトークンの回答を捨てる
- テストは実インデックス相手に gd、逐次ピッカー、hover、grep、古い回答の破棄を確認

### ステータスラインのインジケータ

- `Server.setIndicators` が変化時だけ全ビューに差分を配る
- `ipc.pollIndicators` が250ms間隔（アイドル時は実質2秒）で更新

### ワークスペースの再帰監視

- 起動時にルート配下を走査して全ディレクトリを監視（`.git` 除外、上限8192）
- kqueue は新規ディレクトリを「親が変わった」としか言わないため、親を再走査して新しい子を追い、その中の既存ファイルを保留リストに入れる
- `.git` を含むパスを除いて `Services.notifyPaths` へ
- 開いている文件が全部閉じても、インデックス用の監視は残す（`watcher.removeFiles`）
- テストは「初回スキャン完了を status で確認→新規ディレクトリにファイル作成→grep で引ける」までを確認

### LSP（組み込みサーバー・同期・状態・live answers・診断）

- `config.rs` の組み込みサーバー（rust-analyzer / lua-language-server / pyright）を無設定で起動。スロットは最初のドキュメントで遅延起動
- `lsp_sync.zig`: 各ドキュメントの open / change / save / close をサーバーが把握し、メッセージ処理ごとに manager へ渡す
- `lsp_request` は `Job.lsp` としてロック外で実行し `lsp_response` を返す
- 定義系・hover・document symbols は LSP を先に、インデックスを後に。live の回答は両ファイルのハッシュ付きで edge として保存
- 診断はテキストにアンカーして保存し、編集・undo・外部書き込みに追随。ビューの差分に marks と gutter severity を載せ、購読クライアントには `Event::Diagnostics` を配信
- marks の適用は差分計算の前に移動（マークだけの変化が届くように）
- テスト: fake LSP で open/change/save/close、status、raw request のエラー、定義・hover・シンボル、診断のアンカー移動

## 既知の問題

`zig build test` 全体で、コンパイル直後の初回実行時にごく稀に「failed command」だけが出てテストプロセスが落ちる。sigkill テスト（100回の fork+SIGKILL）実行時直後に起き、同じシードの再実行では再現しない。`zig build` 自体は exit 0 を返し、ステップは成功扱いでキャッシュされる。セッション開始前（変更前）にも一度観測しており、既存の問題。検証は「失敗したら再実行」で回しているが、終了コードが 0 のため出力の `failed command` を grep して判定している。

## 残り

### P6: Lua設定・capture・プラグイン

- `init.lua` の読み込み（キーマップ、テーマ、dialect、index/lsp/external の設定、プラグインの有効化）
- サーバー側 capture（`CaptureStore`、`:output`、`gf` の cwd、`prev_prompt`/`next_prompt`）
- wasm プラグイン ABI（コアモジュール）と Zig プラグイン SDK、`apply_edits` とプラグインイベント
- LSP の設定は Lua から上書きできるようにする（現在は組み込みのデフォルトのみ、タイムアウト2000ms・再起動5回固定）

### P7

- `pb` バイナリ、PTY シェル
- ベンチマーク（`zig/bench/baseline.json` との比較）
- Rust の削除

## 検証

- `zig build test`: 全テスト通過（361件、355 pass / 6 skip）。コンパイル直後の初回は上記の不安定さがあるため、失敗時は再実行で確認
- `cargo test --workspace`: セッション開始時に全通過
- `zig fmt build.zig build.zig.zon zig`: 差分なし

## 参考

- フェーズ定義: `zig/README.md` の Phases 表
- チェック方法: 同 README の "Checking the port against Rust"
