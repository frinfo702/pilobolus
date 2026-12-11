# Zig移行の進捗（2026-12-11 時点）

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
- `59e14b3` zig: stream captured commands into a read-only buffer
- `ff4f4ab` zig: vendor Lua 5.4 and bind the config VM's API
- `43abba9` zig: evaluate and validate init.lua's config schema
- `61ca877` zig: load init.lua in the server and apply its sections
- `85ad84e` zig: apply the theme and keymap from init.lua
- `f9cc09b` plugins: add case, sort and trim
- `bf922d7` zig: add pb-zig server stop and status
- `34c19ad` ui: a rounded picker and hover box, and a quiet dirty mark
- `c8e4f00` docs: ship midnight and gruvbox theme presets
- `b77c109` docs: the Zig server applies themes and keymaps now
- `647b52c` docs: how to install and enable the sample plugins
- `dcfb325` zig: spawn a small indexing executable for the SIGKILL test
- `814aeef` zig: drop unreadable messages instead of closing the connection
- `0e56367` zig: run commands and the shell under a pty, recording them
- `e1916d8` ui: say when a picker is loading or has no matches
- `9e5e36b` ui: draw a scrollbar on long pickers
- `856a3cd` ui: keep the cursor position when the statusline is narrow
- `c237ded` zig: time the rope port against the Rust baseline
- `39e6f18` zig: count chars a word at a time
- `8446403` zig: time the editor-core benches too

P5のサーバー側の穴はすべて埋まり、P6の capture・Lua 設定（テーマとキーマップの適用まで）・サンプルプラグインと、P7の `pb run`/`pb shell`・rope ベンチマークまで進んだ。残りは Zig 側のプラグインランタイム、ほかのベンチマーク、`pb` の切り替えと Rust 削除。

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

### P6で完了したもの（このセッションの後半）

- **capture**: `zig/server/capture.zig` とサーバー統合。`:output` の読み取り専用バッファ、`[p`/`]p`、`gf` の cwd、終了コードの記録、`capture.max_records`/`max_bytes` による追い出し、購読者への完成レコード配信。`phase4_capture.rs` の3シナリオを移植
- **Lua 5.4**: `lua-src` 550.0.0（Lua 5.4.8）を crates.io から取得してビルド。`zig/lua/` に手書き束縛（メモリ上限付きアロケータ、命令数フック、base/string/math/utf8 のみ、サンドボックス、`pb.setup`）
- **設定スキーマ**: `zig/server/config.zig`。dialect/editor/syntax/ui/external/index/capture/plugin_workers/lsp（servers 含む）を serde の形と `deny_unknown_fields` で検証。`init_options`/`settings` は Lua テーブルから JSON へ。theme/keymap/plugins は受理して「未適用」を警告
- **起動配線**: `--config` または XDG/HOME の `init.lua` を読み、サーバー設定へ反映。LSP は組み込みサーバー（rust-analyzer / lua-language-server / pyright）にユーザー設定を重ねて解決。設定なしでも Rust と同じ既定サーバーが動く

### P6後半で完了したもの（夜間作業）

- **テーマ**: `theme` セクションをパースして wire スタイルへ（名前付き ANSI、`ansi:N`、`ansi256:N`、`#rrggbb`、スタイル表の fg/bg と属性）。クライアント設定として配送
- **キーマップ**: `keymap` を読み込み時に前解析し、Rust と同じ検証（Shift 付き文字、insert の単一 Ctrl/Alt、prefix 衝突）。入力をエディタへ渡す前に照合し、外れたキーはそのまま入力として再生
- **プラグイン**: `plugin-example` に `case`（upper/lower/snake/kebab/camel）、`sort`（asc/desc/unique）、`trim`（末尾空白の除去、保存時にも）を追加し、WASI 0.3 コンポーネントとしてビルド。`editor_plugin` のモックホストで動作をテスト
- **server コマンド**: `pb-zig server stop|status` でソケット経由の停止と確認。pkill 不要に
- **UI**: ピッカーとホバー箱を角丸ボーダーに、選択行に `▍` マーカー、ステータスラインの未保存マークを `●` に。空のピッカーには `loading…`/`no matches`、長いリストには右ボーダーのスクロールバーを追加。ステータスラインは右端から詰めて配置し、狭い端末ではインディケータより先にタイトル・未保存マーク・カーソル位置を残す。Rust と Zig の両クライアントを同じセルで描き、スナップショットとトランスクリプトを再生成
- **テーマプリセット**: `docs/themes/` に midnight と gruvbox の完全な `init.lua` 例。config のテストが両方を評価して壊れていないことを確認
- **`pb-zig run` / `pb-zig shell`**: `pb run` と `pb shell` を `zig/shell/` に移植。擬似端末を開いて子をセッションリーダーにし、端末の入出力とリサイズをそのまま通す。`run` はコマンド行と整形済み出力を、`shell` は zsh/bash の OSC 133 統合スクリプト（ソケット隣の私有ディレクトリ、終了時に削除）を介して各コマンドを capture としてサーバーへ送る。`CaptureSink` と同じハンドシェイク（サーバーの自動起動、`capture.enabled` の尊重）を行い、フレームは呼び出しスレッドで書く

### P6の残り

- `init.lua` の読み込み（キーマップ、テーマ、dialect、index/lsp/external の設定、プラグインの有効化）
- サーバー側 capture（`CaptureStore`、`:output`、`gf` の cwd、`prev_prompt`/`next_prompt`）
- wasm プラグイン ABI（コアモジュール）と Zig プラグイン SDK、`apply_edits` とプラグインイベント
- LSP の設定は Lua から上書きできるようにする（現在は組み込みのデフォルトのみ、タイムアウト2000ms・再起動5回固定）

### P7

- `pb` バイナリの切り替え（クライアント・`query`・`run`・`shell`・`server` は移植済み）
- ベンチマーク: `zig build bench -Doptimize=ReleaseFast` で rope・editor_core・サーバー・ソケットの36件を測定し、`zig/bench/compare.py` で `baseline.json` と比較できる（初回の結果は下記）
- Rust の削除

### ベンチマーク（初回、Apple M4）

`zig build bench -Doptimize=ReleaseFast > zig-bench.json` と `python3 zig/bench/compare.py zig/bench/baseline.json zig-bench.json` で Rust の criterion 値と比較した。rope の入力の乱数（Zig の PRNG と rand）とサンプリング方法が違うため、倍率は範囲の目安。editor_core の入力は同じ。

- ほぼ同等以上: append（0.4〜1.0倍）、slice（0.8〜1.4倍）、bytes_in_range（0.8〜1.5倍）、point_to_offset（0.8〜1.0倍）、append many（0.4〜0.5倍）
- 遅い: push（2.1〜3.7倍）、clip_point（1.9〜2.8倍）、chars（1.4〜2.4倍）
- Zig が速い: cursor（0.2倍。Rust の Cursor の作り方との違い）、サーバーの入力経路（1MB 0.28倍、10MB 0.28倍、200回の外部書き込み後 0.3〜0.5倍、100KB の LSP tracking 0.09〜0.10倍）、multipane broadcast 0.70〜0.72倍、warm attach 0.77倍
- ソケット往復: local keystroke 1.73〜1.77倍遅い（サーバーの outbox スレッドとフレーム処理）、warm attach 0.77〜0.90倍、second pane 1.06〜1.27倍、multipane 0.70〜0.72倍
- cold open: treesitter on/off 1.21〜1.28倍遅い、first frame 0.88〜0.90倍
- ingest（20KB・50箇所）: 0.73倍

editor_core は keystroke 0.56〜0.62倍、external diff 0.59〜0.65倍、multicursor 0.87〜1.03倍。サーバー単体は config 評価 0.63倍、capture 追記 0.88倍。36件の幾何平均は実行ごとに 0.78〜1.19 倍程度（rope の入力差とサンプリングのばらつき）。

最初の計測では chars が13〜22倍遅く見えた。Rust の `chars().count()` は非継続バイトをワード単位で数える特殊化を使っており、Zig 側は `next()` の文字ループだったためで、`Chars.count()` を同じ方式で追加して計測を揃えた。次に効きそうなのは push と clip_point のチャンク割り当て。

## 検証

- `zig build test`: 全テスト通過（431件、425 pass / 6 skip）。コンパイル直後の初回は上記の不安定さがあるため、失敗時は再実行で確認
- `cargo test --workspace`: セッション開始時に全通過
- `zig fmt build.zig build.zig.zon zig`: 差分なし

## 参考

- フェーズ定義: `zig/README.md` の Phases 表
- チェック方法: 同 README の "Checking the port against Rust"
