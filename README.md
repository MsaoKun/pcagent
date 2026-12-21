# pcagent — 自宅 Windows PC を Gemini Task などから HTTPS で操作する

自宅の Windows PC 上で動く小さな HTTP サーバー（`pcagent.exe`）と、クライアント CLI（`pcctl`）。
Gemini Task の VM のように、テイルネットに入っていない場所からでも、Tailscale Funnel 経由で
自宅 PC のファイル操作・コマンド実行ができる。

既存 pcctl の認証は Bearer トークン＋ Ed25519 リクエスト署名。コマンド実行は非同期ジョブです。
v0.2.0 から任意の OAuth/MCP 接続にも対応します（既定 OFF）。
設計の詳細は [docs/pcagent-spec-v1.md](docs/pcagent-spec-v1.md)。

## 必要なもの

- Windows PC（サーバー側）
- Tailscale（Funnel を使う）
- クライアント側の Linux / macOS / VM（`pcctl` を置く場所）
- ビルドする場合のみ: Go 1.22 以上（標準ライブラリのみで外部モジュール不要）

## リリース版を使う（ビルド不要）

1. [Releases](https://github.com/MsaoKun/pcagent/releases) から `pcagent.zip` をダウンロードし、好きなフォルダに解凍する。
2. `pcagent-gui.cmd` をダブルクリックして GUI を開く（`make-shortcuts.cmd` でショートカットも作れる）。
3. 初回起動のとき:
   - 既存の鍵フォルダ（`client.key` と `token` のある場所）が見つかれば、その鍵を使うか確認される。別の PC で使っている鍵をそのまま使える。
   - 鍵が無ければ、新しい鍵を作ってよいか確認してから初期設定をする（データ作成 → 鍵の生成 → 鍵の登録、期限は当日+1年）。
4. 画面の案内に従い、`vm-keys` フォルダの中身3点（`client.key`、`client.pub`、`token`）だけを、共有していない鍵フォルダ（例: Google Drive の専用フォルダ）へコピーする。
5. クライアント側では、使うたびに鍵とトークンを鍵フォルダから `/tmp/pcctl/` へコピーし（ディレクトリ 700、ファイル 600）、`~/.config/pcctl/config.json` に公開 URL と、対象 PC の GUI「AIに渡す情報をコピー」またはローカル data/server-id.txt から確認した完全な Server ID を書く:

```json
{"url": "https://<あなたのマシン>.ts.net", "server_id": "<32桁の小文字16進ID>"}
```

```sh
pcctl status
pcctl ls "C:\\Users\\you\\Documents"
pcctl exec --cwd C:\\Users\\you -- dir
```

`key_id` は省略可（鍵ファイルから自動で導出する）。`server_id` は必須。署名プロトコル pcagent/2 へ一括移行するため旧クライアントは拒否されます。サーバー・pcctl・GUI を同時に更新し、既存の鍵と Grant はそのまま使います。詳細は [宛先検証・移行](docs/SERVER-IDENTITY.md)。GUI の詳しい使い方は zip 内の `README.txt` を参照。

## MCP（v0.2.0・任意）

Google/Gemini 用は、Windows GUI の「MCP 管理…」→「Google/Gemini MCP 管理」で、サーバー停止中に有効化を保存し、通常どおり起動します。
既存 Funnel 443 と同じ公開 URL の `/mcp` を使用します。新規認可の受付は5分間で、
元の端末ブラウザの Request ID と権限を確認して承認します。
Grant ごとの失効は同じ管理画面から行えます。無効化は次回起動から適用し、保存済み Grant は別途失効できます。

[Devin Cloud を使った接続確認](docs/MCP-DEVIN-PROBE.md)は既定無効の試験機能です。PC 操作の権限は付与しません。
Devin は、[別系統のファイル操作専用リスナー](docs/MCP-DEVIN-FILES.md)を選ぶ「MCP 管理…」→「Devin MCP 管理」から登録・承認・失効を行います。
GUI は、すでに構成されている専用リスナーの確認と連携操作のみ行い、起動設定や HTTPS 公開を変更しません。

OAuth と既存 pcctl の資格情報は別管理です。MCP は信頼した相手へのリモート管理権限であり、サンドボックスではありません。
本番公開前に data ディレクトリの NTFS ACL を確認してください。
PR 1 の Gemini 通常チャット接続試験は成功済みですが、実操作・本番443・実 Gemini の Refresh・対話型 Task は最終実機受入が必要です。
スケジュールタスクの作成画面ではカスタムアプリを添付できなかったという実測があります。

既存環境を更新する場合は、停止してから実行ファイルとスクリプトを更新し、既存の
`pcagent-settings.txt`、data、keys、vm-keys、Drive 側の鍵フォルダを上書き・削除しないでください。
配布 ZIP の設定は新規インストール用です。

詳しくは [GUI](docs/MCP-GUI.md)、[操作](docs/MCP-OPERATIONS.md)、[最終監査](docs/MCP-RELEASE-AUDIT.md)。

## ビルド

```sh
# サーバーとクライアント（Windows）
GOOS=windows GOARCH=amd64 go build -o pcagent.exe ./cmd/pcagent
GOOS=windows GOARCH=amd64 go build -o pcctl.exe   ./cmd/pcctl

# クライアント（Linux）
GOOS=linux GOARCH=amd64 go build -o pcctl ./cmd/pcctl

go test ./...   # 全テスト
```

配布 zip は `pcagent.exe` / `pcctl.exe` と `windows/` のファイル一式＋ `LICENSE` と `THIRD_PARTY_NOTICES.md` で構成される
（CI の package-windows ジョブが同じ構成で作成・検証している）。

## 手動セットアップ（CLI、GUI を使わない場合）

### 1. 鍵の生成（クライアント側）

```sh
./pcctl gen-key --out ~/pcctl-keys
```

`client.key`（秘密鍵、600）、`client.pub`（公開鍵）、`token`（600）が生成される。
表示される `credential_id` を控える。`token` には鍵との対応を示す署名と発行時の期限が入っている
（期限は `--expires` で指定可、既定は1年）。

### 2. 鍵・トークンをクラウドストレージへ

生成した `client.key` と `token` を**共有していない**フォルダ（例: Google Drive の専用フォルダ）へ置く。
ここが正本の置き場所。クライアントの `/tmp` はリセットで消えるため、使うたびにここからコピーする。

### 3. PC 側に鍵を登録（PC ローカルでのみ実行可）

```powershell
pcagent.exe admin init --data-dir <install-dir>\data
pcagent.exe admin add-key --data-dir <install-dir>\data `
  --pub-key <client.pub のパス> `
  --token-file <token のパス> `
  --expires 2027-12-06T00:00:00Z
```

- `--expires` は必須。自動延長なし。期限切れは再登録（この操作）が必要。
- サーバーはトークンの**ハッシュのみ**を保管する。平文は登録処理後に破棄する。
- 登録・失効・一覧は即時反映される（サーバーの再起動は不要）。
- 既存の鍵ペアをそのまま登録する場合は `admin link-key --key-file <client.key> --token-file <token>` でもよい
  （公開鍵は秘密鍵から導出する。旧形式の鍵は `--allow-legacy` と `--expires` が必要）。

### 4. サーバーを起動して Funnel で公開する

```powershell
pcagent.exe serve --data-dir <install-dir>\data --listen 127.0.0.1:18787 --install-dir <install-dir>
```

```sh
tailscale funnel --https=443 --bg 127.0.0.1:18787
```

Windows なら GUI から起動・停止・鍵更新ができる（下記）。

## Windows GUI（`windows/`）

`pcagent-gui.cmd` をダブルクリックすると GUI が開く。フォルダはどこに置いてもよい
（パスはすべてスクリプトのあるフォルダ基準。`pcagent.exe` と `pcctl.exe` を同じフォルダに置くこと）。

- **接続情報**：URL・鍵 ID・期限・サーバー/Funnel の状態。「AIに渡す情報をコピー」で
  AI に貼れる文面（URL・鍵 ID・鍵フォルダ名・簡単な指示）をクリップボードへコピー。
  鍵フォルダと登録が一致していないときはコピーできない。
- **起動 / 停止**：サーバーと Funnel の起動・停止。起動のときは、鍵の認証を確認してから
  Funnel を公開する。起動中は「起動」が、停止中は「停止」が押せない。
- **鍵を更新**：期限を任意の日付で指定して新しい鍵を作成・登録。Drive へのコピー確認後に
  「コピー完了・古い鍵を失効」で古い鍵を失効させる。途中で画面を閉じても、次回起動時に続きから再開する。
- **保存・リンク**：鍵フォルダを指定し直すと、そのフォルダの鍵にリンクし直す
  （古い鍵は切り替えと同時に失効し、サーバーは再起動する）。
  フォルダの中で鍵ファイルが差し替わった場合も、起動時と定期確認で検出して自動でリンクし直す。
  旧形式の鍵（署名のないトークン）は、自動検証できないため初回のみ「保存・リンク」での明示操作が必要。
- **初回起動**：既存の鍵フォルダが見つかれば、勝手に新しい鍵は作らない（上記「リリース版を使う」参照）。

## セキュリティの考え方

- 認証は Bearer トークン＋ Ed25519 署名（プロトコル版・メソッド・ホスト・パス・
  ボディのハッシュ・時刻・ランダムノンス・トークンのハッシュ・鍵 ID・宛先 Server ID を署名対象にする）。
  クエリパラメータは使わない（引数はすべて JSON ボディ）。
- 時刻は ±60 秒以内、ノンスは使い捨て（5 分保持）。期限切れ・失効した鍵は 401。
- サーバーはトークンのハッシュのみ保管。秘密鍵・トークン平文はサーバーに置かない。
- インストール先フォルダ配下のファイル操作は API から拒否（設定・鍵台帳・監査ログを守る）。
- 再起動・インストール・管理者昇格などのシステム操作は API に無い。
- サーバーは管理者権限ではない一般ユーザーで動かすこと。
- 緊急停止は 3 段階：鍵の失効 → サーバーの停止 → Funnel の停止。

## Funnel が必要な理由

Gemini Task の VM はテイルネットに入っていないため、インターネット経由でしか自宅 PC に届かない。
そのため Funnel（インターネット公開）が必須で、Funnel を切ると Gemini からは接続できなくなる。
GUI の「起動」は Funnel も一緒に有効にするので、別途 Funnel を有効にする必要はない。

## 制限（v1）

- ファイル操作は**テキストのみ**。バイナリは対象外。
- 1 回のリクエストは **1MB まで**。大きいファイルは分割が必要。
- ジョブはサーバー再起動後に「状態不明」となり、自動で再実行されない。

## ライセンス

MIT License（[LICENSE](LICENSE)）。
