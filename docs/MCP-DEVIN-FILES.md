# Devin Cloud：永続的なファイル操作（専用リスナー）

このモードは既存の Google/Gemini・pcctl とは別の pcagent プロセス、HTTPS URL、インストール先、データ領域で起動します。Devin は OAuth クライアントで、認可・トークン発行・ローカル承認は pcagent が行います。Devin の認証トークンや Google の資格情報は流用しません。

- 提供ツールは `check_connection`、`pc_ls`、`pc_read`、`pc_write`。削除、コマンド、ジョブ、管理API、署名RESTルートはありません。作業フォルダの限定は設けず、実行アカウントのファイル権限と、従来からの保護ディレクトリを維持します。保護先を別名で参照しても許可しないよう、実際に開いたファイルを確認します。特殊デバイス、ソケット、名前付きストリーム、安全に確認できない対象は開きません。
- 一般公開の動的クライアント登録はありません。専用データ領域からのローカル事前登録だけが可能です。登録済みのクライアントIDは公開識別子で、固定コールバック・S256 PKCE・接続先バインド・期限・ローカル承認・更新時のローテーションを使います。

## 起動と一度限りの接続

1. 専用のインストール先・データ領域を準備し、アクセス権を管理者・実行アカウントに限ります。既存 pcagent のフォルダを指定しません。本番と異なるHTTPSオリジン・ループバックポートを使います。
2. `pcagent serve --listen 127.0.0.1:<port> --install-dir <devin-install> --data-dir <devin-data> --mcp-public-url <https-origin> --mcp-devin-files --mcp-protect-dir <existing-pcagent-install>` を起動します。既存データ領域が既存のインストール先の外にあるときは、もう一度 `--mcp-protect-dir <existing-pcagent-data>` も指定します。`--mcp-devin-files` 自体はHTTPSを公開しません。起動設定はOSの通常の方法でこの別プロセスに限定します。
3. `pcagent admin mcp --data-dir <devin-data> --public-url <https-origin> provision-devin-files` を実行します。専用データ領域にのみ1件のクライアントIDが作成されます。公開APIから登録する必要はありません。
4. Devin Customize の既存の個人用行で、HTTP URLを `<https-origin>/mcp` にし、OAuthクライアントIDに上記の公開ID、スコープに `mcp:read mcp:write` を指定します。Plugin JSONなら `oauthClientId` と `oauthScopes: ["mcp:read", "mcp:write"]` を使用します。
5. `admin mcp` の `open` で認可を短時間だけ受け付け、元のブラウザと `list` の Request ID・固定コールバック・ファイル操作専用であることを照合して `approve ID` を実行します。直後に `close` を実行します。利用停止は `revoke ID` で失効し、この専用プロセス・公開ルートだけを停止します。既存Googleのデータや公開設定は変更しません。

## 検証と制限

試験では専用OAuthフロー、任意の正常な一時ファイルの一覧・作成・読み書き、既存保護領域の維持、別名経由の保護、禁止ツール、直接REST、公開DCR、他方のOAuth資格、再起動・更新後の権限を確認します。既存の公開DCR方式は実Devinで `invalid_scope` を返しましたが、固定クライアントIDと明示スコープを使う方式でOAuthと `check_connection` の列挙を実機確認しました。その試験用資格やサーバーを本番に転用しません。このファイル操作用のコードで本番接続を行ったことを意味しません。

[DevinのOAuth設定](https://docs.devin.ai/product-guides/plugin-mcp-setups) ｜ [接続試験用モード](MCP-DEVIN-PROBE.md)

