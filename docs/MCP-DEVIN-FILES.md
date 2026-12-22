# Devin Cloud：永続的なファイル操作（専用リスナー）

このWindows専用モードは既存の Google/Gemini・pcctl とは別の pcagent プロセス、HTTPS URL、インストール先、データ領域で起動します。Devin は OAuth クライアントで、認可・トークン発行・ローカル承認は pcagent が行います。Devin の認証トークンや Google の資格情報は流用しません。

- 提供ツールは `check_connection`、`pc_ls`、`pc_read`、`pc_write`。削除、コマンド、ジョブ、管理API、署名RESTルートはありません。作業フォルダの限定は設けず、実行アカウントのファイル権限と、従来からの保護ディレクトリを維持します。保護先を別名で参照しても許可しないよう、実際に開いたファイルを確認します。特殊デバイス、ソケット、名前付きストリーム、安全に確認できない対象は開きません。
- 一般公開の動的クライアント登録はありません。専用データ領域からのローカル事前登録だけが可能です。登録済みのクライアントIDは公開識別子で、固定コールバック・S256 PKCE・接続先バインド・期限・ローカル承認・更新時のローテーションを使います。

## 起動と一度限りの接続

1. Windowsでは管理者として起動せず、通常のユーザー権限で動かします。検証済みの配布バイナリを別のインストール先にコピーし、**`pcagent-devin-files.exe`** とします。既存の `pcagent.exe` と別のプロセス名なので、既存画面の起動・停止判定に混ざりません。専用データ領域を事前に作り、実行アカウントと信頼する管理者だけが読み書きできるようにします。起動時に、非昇格、専用バイナリ／ディレクトリ、資格ファイルのWindows ACLを確認します。既存の保護先は実体を照合して除外し、所有者やACLは変更しません。保護先の実体を確認できなければ起動しません。通常のファイルは権限の範囲で複数の作業フォルダを横断して読み書きできます。
2. `pcagent-devin-files.exe serve --listen 127.0.0.1:<port> --install-dir <devin-install> --data-dir <devin-data> --mcp-public-url <https-origin> --mcp-devin-files --mcp-protect-dir <existing-pcagent-install>` を起動します。既存データ領域が既存のインストール先の外にあるときは、もう一度 `--mcp-protect-dir <existing-pcagent-data>` も指定します。追加の鍵保存先・同期先が別に設定されていれば、それぞれも `--mcp-protect-dir` で保護します。`--mcp-devin-files` 自体はHTTPSを公開しません。起動設定はOSの通常の方法でこの別プロセスに限定します。
3. `pcagent-devin-files.exe admin mcp --data-dir <devin-data> --public-url <https-origin> provision-devin-files` を実行します。専用データ領域にのみ1件のクライアントIDが作成されます。公開APIから登録する必要はありません。
4. Devin Customize の既存の個人用行で、HTTP URLを `<https-origin>/mcp` にし、OAuthクライアントIDに上記の公開ID、スコープに `mcp:read mcp:write` を指定します。Plugin JSONなら `oauthClientId` と `oauthScopes: ["mcp:read", "mcp:write"]` を使用します。
5. `admin mcp` の `open` で認可を短時間だけ受け付け、元のブラウザと `list` の Request ID・固定コールバック・ファイル操作専用であることを照合して `approve ID` を実行します。直後に `close` を実行します。利用停止は `revoke ID` で失効し、この専用プロセス・公開ルートだけを停止します。既存Googleのデータや公開設定は変更しません。

## 継続運用と再認可

常設とはプロセスと専用HTTPSを継続稼働させる設定のことで、期限のない資格情報を意味しません。既存のアクセス資格は最長1時間、更新資格は更新の都度最大30日（ローテーション必須）、Grantは絶対上限90日です。更新履歴は台帳全体で1,024件までで、上限や期限に達した場合は止まって再認可が必要です。1件を毎時更新した場合、履歴上限に約43日で達することがあります。永続的な再認可なしの利用は保証しません。ローカルで同じ専用クライアントを再認可し、不要なGrantは失効してください。制限を回避するために台帳の過去版を戻したり、管理者権限で動かしたりしないでください。

## 検証と制限

読み取りと一覧はプロトコルの既存の1 MiB予算を使います。収まらない場合は途中の内容を返さずエラーになります。既存ファイルの書き込みは、ファイルを切り詰めずに開いて現在の書き込み権限を確かめた後に行います。書き込みは同じディレクトリの一時ファイルに全量を保存・同期してから置換します。Windowsの置換では元のファイルのアクセス制御を無視するオプションを使いません。置換に失敗し復元も確認できない場合は、元データの復旧用ファイルを残して理由を返します。

試験では専用OAuthフロー、任意の正常な一時ファイルの一覧・作成・読み書き、既存保護領域の維持、別名経由の保護、禁止ツール、直接REST、公開DCR、他方のOAuth資格、再起動・更新後の権限を確認します。既存の公開DCR方式は実Devinで `invalid_scope` を返しましたが、固定クライアントIDと明示スコープを使う方式でOAuthと `check_connection` の列挙を実機確認しました。その試験用資格やサーバーを本番に転用しません。このファイル操作用のコードで本番接続を行ったことを意味しません。

### Windows GUI で連携する
専用リスナーが既に構成・起動されている場合は「Devin をつなぐ」で、表示された接続先を明示的に選びます。GUI はサービスを作成せず、公開設定も変更しません。第 3 段階のクライアント ID 作成・フィールドごとのコピー、受付の開始/停止、リクエストの承認/拒否、Grant の失効は、この画面から実行できます。

1. **このPC**: Server URL と公開 Client ID をコピーします。ID が空欄の場合だけ作成します。
2. **Devin の Customize → MCPs → Personal**: 同じ pcagent 用の個人向け項目があれば編集し、古い URL と Client ID を更新します。なければ「+ → New MCP」。以前の接続試験がプラグインとして登録されている場合、その項目は個人向けフォームとは別です。個人向け項目が既にあれば増やしません。HTTP・OAuth・Personal を選び、Server URL と OAuth credentials の Client ID を入力します。Client Secret は空欄です。[Devin の HTTP/OAuth 設定](https://docs.devin.ai/work-with-devin/mcp#sse-and-http-transports)
3. **このPC**: Devin 側の設定を保存してから「受付を開始（5分）」を押します。「受付中」を確認して Devin 側の Connect を押します。
4. **このPC → Devin**: 元のブラウザと Request ID が一致する一覧の行を選び、接続先・Callback・権限を照合して承認します。最後は Devin に戻り、接続を確認します。このPCでの承認表示は、Devin 側で接続が完了したことを示しません。

対象は、プロセス起動時に明示したループバックの listen・専用 data-dir・正規の HTTPS origin に束縛されます。再起動や対象変更後は選び直してください。画面に出ない場合も GUI が別の接続先へ切り替えることはありません。この機能には同じ配布版の GUI と実行ファイルが必要です。

[DevinのOAuth設定](https://docs.devin.ai/product-guides/plugin-mcp-setups) ｜ [接続試験用モード](MCP-DEVIN-PROBE.md)

