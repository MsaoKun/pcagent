# Devin Cloud MCP: 接続確認（任意）

Devin Cloud を、pcagent が発行する OAuth 資格で認可する接続確認です。Devin は OAuth **クライアント**です。Devin ログインや Devin セッションの OIDC トークンを本人確認として受け付ける機能ではありません。既存の Gemini・pcctl の登録と資格情報は変更しません。

- 既定は無効です。隔離された試験環境の `pcagent serve` で、既存の `--mcp-public-url HTTPS_ORIGIN` に `--mcp-devin-probe` を追加すると、Devin Cloud のコールバック `https://api.devin.ai/mcp/oauth/callback` **だけ**が追加で許可されます。Windows GUI はこの試験用フラグを指定しません。この設定はネットワーク公開や認可を自動で行いません。
- Devin では **個人用**の Customize → MCP → MCP を追加 → HTTP を選び、試験用の `https://<origin>/mcp` を指定します。OAuth は動的クライアント登録、要求スコープは `mcp:read` のみです。固定クライアントID、APIキー、Google の資格情報は設定しません。
- pcagent 側のローカル管理画面か `admin mcp` から受付を短時間だけ開きます。元のブラウザに出る Request ID・上記のコールバック・「synthetic connection test only; no PC access」を照合し、その申請だけを承認します。受付を閉じ、Devin 側の状態と `check_connection` だけが列挙されることを確認してください。ライブ受入には隔離した試験ホストを用い、既存の Google 接続で使っている公開先では試さないでください。
- 承認後もファイル、ジョブ、コマンドなどすべての PC 操作が不可です。フラグを外して再起動すると Devin の登録・再認証・トークン更新・MCP 利用だけを拒否します。保存済みの Devin Grant を今後も使わせない場合はローカル管理から失効します。古いバイナリは新しいコールバックを含むストアを読めないため、機能を戻すときは対応バイナリのフラグを外してください。既存ストアの古いバックアップを復元しないでください。
- テストは HTTP ハンドラーでの OAuth 発見から登録、ローカル明示承認、コールバック、トークン交換、接続テスト、更新と失効、既存 Google 接続の維持を確認します。Devin Cloud 本体の認証・MCP 接続は別の受入です。要件に適合しない場合は実際の応答・内部の固定監査ラベルを確認し、認証や Origin の制約を緩めないでください。PC 操作用の Devin Grant はこの変更に含みません。

公式資料: [Devin MCP](https://docs.devin.ai/ja/product-guides/plugin-mcp-setups)、[Devin のワークロードOIDC](https://docs.devin.ai/ja/product-guides/oidc)。

