<p align="center"><img src="docs/logo.png" width="160" alt="pcagent logo — 溶接くん"></p>

# pcagent — 自宅 Windows PC を Gemini Task などから HTTPS で操作する

自宅の Windows PC 上で動く小さな HTTP サーバー（`pcagent.exe`）と、クライアント CLI（`pcctl`）。
Gemini Task の VM のように、テイルネットに入っていない場所からでも、Tailscale Funnel 経由で
自宅 PC のファイル操作・コマンド実行ができる。

認証は Bearer トークン＋ Ed25519 リクエスト署名。ファイル操作・コマンド実行はすべて非同期ジョブ。
設計の詳細は [docs/pcagent-spec-v1.md](docs/pcagent-spec-v1.md)。

## 必要なもの

- Windows PC（サーバー側）
- Tailscale（Funnel を使う）
- Go 1.22 以上（ビルド用。標準ライブラリのみで外部モジュール不要）
- クライアント側の Linux / macOS / VM（`pcctl` を置く場所）

## ビルド

```sh
GOOS=windows GOARCH=amd64 go build -o pcagent.exe ./cmd/pcagent
GOOS=linux   GOARCH=amd64 go build -o pcctl        ./cmd/pcctl

go test ./...   # 全テスト
```

## セットアップ

### 1. 鍵の生成（クライアント側）

```sh
./pcctl gen-key --out ~/pcctl-keys
```

`client.key`（秘密鍵、600）、`client.pub`（公開鍵）、`token`（600）が生成される。
表示される `credential_id` を控える。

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

### 4. サーバーを起動して Funnel で公開する

```powershell
pcagent.exe serve --data-dir <install-dir>\data --listen 127.0.0.1:18787 --install-dir <install-dir>
```

```sh
tailscale funnel --https=443 --bg 127.0.0.1:18787
```

Windows なら `windows/pcagent-gui.cmd` の GUI から起動・停止・鍵更新ができる（下記）。

### 5. クライアント側の設定

`~/.config/pcctl/config.json` に公開 URL を書く：

```json
{"url": "https://<あなたのマシン>.ts.net"}
```

`key_id` は省略可（鍵ファイルから自動で導出する）。使うたびに、鍵とトークンを
ストレージから `/tmp/pcctl/` へコピーする（ディレクトリ 700、ファイル 600）。

```sh
pcctl status
pcctl ls "C:\Users\you\Documents"
pcctl exec --cwd C:\Users\you -- dir
```

## Windows GUI（`windows/`）

`pcagent-gui.cmd` をダブルクリックすると GUI が開く。フォルダはどこに置いてもよい
（パスはすべてスクリプトのあるフォルダ基準。`pcagent.exe` と `pcctl.exe` を同じフォルダに置くこと）。

- **接続情報**：URL・鍵 ID・期限・サーバー/Funnel の状態。「AIに渡す情報をコピー」で
  AI に貼れる文面（URL・鍵 ID・鍵フォルダ名・簡単な指示）をクリップボードへコピー。
- **起動 / 停止**：サーバーと Funnel の起動・停止。起動中は「起動」が、停止中は「停止」が押せない。
- **鍵を更新**：期限を任意の日付で指定して新しい鍵を作成・登録。Drive へのコピー確認後に
  「コピー完了・古い鍵を失効」で古い鍵を失効させる。
- **設定**：鍵フォルダ（ストレージ側）の場所を変更できる。
- コンソール版の鍵更新は `rotate-key.cmd`（同じ手順・同じ安全確認あり）。

初回起動時は自動で初期設定が走る（データ作成 → 鍵の生成 → 鍵の登録、期限は当日+1年）。

## セキュリティの考え方

- 認証は Bearer トークン＋ Ed25519 署名（プロトコル版・メソッド・ホスト・パス・
  ボディのハッシュ・時刻・ランダムノンス・トークンのハッシュ・鍵 ID を署名対象にする）。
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
