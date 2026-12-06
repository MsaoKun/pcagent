# Issue #1 GUI 停止機能修正報告

## 判定

A・B・C のコード修正と、隔離された GitHub-hosted Linux / Windows での自動検証を完了。
**実機への反映・公開運用は未実施。実機の GUI・Funnel・Drive については下記の受入確認が必要。**

- 作業ブランチ: `fix/gui-stop-button`
- ベース: `9121b3b8fb6e6c3eca6a86b52fdf48bddf0917a5`
- 自動検証済みコード: `5775d93b0147673281032157382349488f51ecd8`
- 検証: [GitHub Actions #47626754112](https://github.com/MsaoKun/pcagent/actions/runs/47626754112)

main への直接変更、実機 PC の操作・配備、実機の鍵・トークン・Drive フォルダの参照や変更は行っていない。
Issue 本文には元のローカル作業環境専用の指示が含まれるが、今回のユーザー指示に従い GitHub の専用ブランチを成果物の置き場所とした。

## A. PowerShell の停止・起動処理

- SCM の `pcagent` サービスが登録されている場合は `sc.exe start/stop`。従来のコンソール起動の場合は対象バイナリの serve/service プロセスを識別し、PID 指定の taskkill で終了する。サービスは原則として SCM 管理のまま扱い、停止失敗時に無条件の強制終了はしない。
- 各外部コマンドの終了コードを取得。標準出力・標準エラーは別々に非同期で読み、待ち時間に上限を設ける。失敗時の画面表示にはコマンドの終了コードと検証結果を使う。
- 停止では対象の Funnel 443 公開解除を先に試行する。サーバー停止、対象プロセスの消滅、LISTEN ポートの閉鎖、Funnel 状態を独立して再確認する。確認不能・残存・コマンド異常を無条件の成功にしない。
- 起動ではサーバーの起動と HTTP 応答を確認してから Funnel を公開する。HTTP は無認証の 401 かつ pcagent の missing_auth エラーを確認する。公開設定に失敗した場合、ローカルサーバーが起動していても全体成功とはしない。
- 不明な状態や他用途の 443 を検出した場合は安易に上書き・解除しない。Tailscale 全体の切断や funnel reset は行わない。
- 停止操作中はクリックされたボタンを無効化せず、操作中フラグで二重操作を防ぐ。停止完了時に起動ボタンを有効化し、フォーカスを明示的に移してから停止ボタンを無効化する。

## B. GUI の状態管理

- PowerShell の別実行環境（PowerShell.Create / BeginInvoke）に起動、停止、状態照会を移した。WinForms のタイマーはバックグラウンド処理の完了を確認し、UI スレッドで結果だけを反映する。
- 状態照会は前回完了後 5 秒で再実行する。重複ワーカーは作らず、照会中の起動・停止要求は保留して次に実行する。
- サーバーの停止、起動、処理中、不明・異常と、Funnel のオン、オフ、不明、他用途を別々に表示する。HTTP 無応答時にも停止できるようにする。
- `tailscale funnel status --json` の AllowFunnel / Web / TCP を用いて 443 の対象ルートを判定。JSON を取得・解釈できない場合のテキストフォールバックは No serve config、off、対象プロキシを伴う Funnel on に限定する。
- 監査ログの集計も状態照会側で実行し、UI スレッドの定期照会をブロックしない。
- Funnel オフ表示はローカルの公開設定を確認した意味であり、外部クライアントからの実際の到達不能を直接証明するものではない。

## C. Windows サービス

- Go に Windows 専用 `pcagent.exe service` サブコマンドを追加。StartServiceCtrlDispatcherW / RegisterServiceCtrlHandlerExW / SetServiceStatus を標準ライブラリの syscall 経由で使用し、SCM の STOP / SHUTDOWN を受け取る。
- `pcagent.exe serve` は維持。共通のサーバー起動・停止コードを使い、正常終了時は新規受付の停止、待機中・実行中ジョブのキャンセル、HTTP Shutdown、ジョブ終了待機を行う。
- `windows/install-service.ps1` は任意の手動登録手段。専用の非管理者アカウントの Credential を指定し、Manual 起動で登録するだけ。自動起動や Funnel の有効化は行わない。SCM 操作権限とサービスとしてログオンする権限を別途設定すること。
- `windows/README.txt` に使用方法・コンソール起動の互換性・Session 0 / Google Drive の制約を追記。
- 外部モジュールは追加していない。go.mod は変更なし。x/sys/windows/svc を使う方法は実装を簡略化できるが、Issue の標準ライブラリ優先方針から今回は Win32 API を選択した。タスクスケジューラは依存関係を増やさないが、SCM による状態管理と標準 STOP 制御が得られないためサービスモードを主とし、従来の serve は残した。
- SCM のみで停止すると Funnel 設定が残る場合がある。GUI の停止は両方を対象にする。管理用 HTTP API は追加しない。

## Job Object とジョブ停止

旧実装の問題は実在した。Win32 の最終エラー戻り値で CreateJobObject の成功を判定、AssignProcessToJobObject の第2引数に PID を渡す、構造体定義の誤り、共有 map の排他不足、登録失敗の黙殺があった。

- 正しい Win32 構造体とハンドルによる登録、戻り値による成否判定、排他制御を実装。
- CREATE_SUSPENDED で子を起動し、Job Object への割り当てに成功してから初期スレッドを再開。割り当てに失敗したプロセスは終了・回収し、作業は失敗扱いとする。
- KILL_ON_JOB_CLOSE / TerminateJobObject により、対象ジョブ内の子孫プロセスを停止する。キャンセルとタイムアウトの処理をランナーに集約。
- ジョブのキャンセル情報はキュー投入時に登録。サーバー停止開始後は新規ジョブを受付せず、待機中ジョブを含めて終了状態を保存する。
- テスト終了時もジョブを待機するようにした。既存の TestExecJobIDConflict が TempDir 削除と非同期ジョブ書き込みの競合で一度失敗したため、テスト用サーバーの cleanup を変更した。

## 自動検証結果

[検証 run 47626754112](https://github.com/MsaoKun/pcagent/actions/runs/47626754112) の Linux / Windows ジョブがともに success。

| 項目 | 結果 |
|---|---|
| Linux: go test ./... -count=3 | PASS（3 回） |
| Linux: go vet ./... | PASS |
| GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go build ./cmd/pcagent | PASS |
| GOOS=linux GOARCH=amd64 CGO_ENABLED=0 go build ./cmd/pcctl | PASS |
| GOOS=windows GOARCH=amd64 CGO_ENABLED=0 go vet ./... | PASS |
| Windows: TestShutdownCancelsQueuedJobs / TestWindowsJobTree | PASS |
| Windows: SCM サービスの起動・停止・再起動、HTTP 応答と停止後の待受ポート閉鎖 | PASS（隔離環境、2 サイクル） |
| Windows PowerShell 5.1: 全 ps1 の Parser::ParseFile | PASS |
| ps1 の UTF-8 BOM、cmd の ASCII + CRLF | PASS |
| PowerShell の Funnel 判定、起動/停止成否、SCM 分岐のモックテスト | PASS |

Windows Job Object テストでは実際に孫プロセスのハンドルを保持し、停止後にシグナル状態を確認した。SCM テストは GitHub-hosted Windows の一時サービス・一時ディレクトリ・ループバックポートのみを使用し、実機の SCM や Funnel には触れていない。
既存の .cmd ファイルは変更していない。追加・変更した .ps1 は UTF-8 BOM 付き。ProcessStartInfo.ArgumentList は使用していない。

ビルド成果物: [pcagent-lifecycle-build.zip](https://github.com/MsaoKun/pcagent/actions/runs/47626754112/artifacts/15978246432)（pcagent.exe、Linux pcctl）。
バイナリは Git 履歴には追加せず Actions artifact とした。元のローカル ~/workspace パスへの配置は今回の GitHub 作業の範囲外。lane.done の 0 はコード修正・CI が完了した意味で、実機への配備承認を意味しない。

## 実機で確認が必要な項目（未実施）

- [ ] 配置済み ps1 / exe を同じ版に更新したうえで GUI を起動。通常停止時に DateTimePicker へフォーカスが飛ばず、起動ボタンへ移ること。
- [ ] WinForms 上の非同期起動・停止、連打抑止、定期更新、処理中と失敗の表示。外部から停止された場合も GUI を開き直さず更新されること。
- [ ] 常駐エグゼキュータが起動した Session 0 のコンソールサーバーを Session 1 の GUI から対象 PID 指定で停止し、再起動されないこと。
- [ ] 実機 Tailscale バージョンの JSON 形式、443 の対象ルート、Funnel 停止後に別ネットワークから pcagent に到達できないこと。Tailnet 自体と無関係なサービスを維持すること。
- [ ] 実機にサービスを登録する場合の ACL、SCM 権限、サービスアカウントでの F: / Google Drive 仮想ドライブのアクセス。必要に応じて従来のコンソール運用を選択すること。
- [ ] 既存ジョブがある状態での停止、実機の常駐エグゼキュータとの Job Object の入れ子制約、異常終了と再起動時の状態を確認。
- [ ] 実機の鍵更新・失効フローが従来通り動くこと。秘密鍵・トークンの値をログや画面に表示しないこと。

実機試験のために公開アクセスや本物の認証情報を新たに導入してはいない。
