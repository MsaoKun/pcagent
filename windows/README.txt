pcagent GUI — 使い方
================================

このフォルダの構成
  pcagent-gui.ps1 / pcagent-gui.cmd   GUI 本体（ここから操作します）
  pcagent-common.ps1                  GUI とコンソールの共通関数
  rotate-key.ps1 / rotate-key.cmd     鍵更新のコンソール版
  pcagent-settings.txt                設定ファイル（無ければ自動で作ります）
  pcagent.ico                         ウィンドウアイコン（無くても動きます）
  pcagent.exe / pcctl.exe             本体（このフォルダに置く必要があります）
  data\                               データフォルダ（自動生成）
  keys\                               鍵フォルダ（自動生成）

はじめに（新しいマシンでの手順）
  1. このフォルダを wherever に置けばよい（zip のまま解くだけで OK）。
     フォルダの中に pcagent.exe と pcctl.exe が入っていること。
  2. pcagent-gui.cmd をダブルクリック。
  3. 初回は自動で初期設定が実行されます
     （データ作成 → 鍵の生成 → 鍵の登録、期限は今日+1年）。
  4. 画面の手順に従い、keys フォルダの client.key と token を
     Google Drive の鍵フォルダ（例: G:\マイドライブ\pcagent-keys）へコピー。
  5. 接続する側で /tmp/pcctl にコピーして pcctl で接続。

日常の操作（GUI）
  ・「AIに渡す情報をコピー」… URL・鍵ID・Drive フォルダ名をまとめた文を
    クリップボードにコピー。そのまま AI に貼れます。
  ・「起動」「停止」… pcagent.exe と Tailscale Funnel の起動・停止。
  ・「鍵を更新」… 期限を変えて新しい鍵を作成・登録。成功したら
    「コピー完了・古い鍵を失効」が使えるようになります。
    古い鍵の失効前に、新しい client.key / token を Drive にコピー
    してください（画面に案内が出ます）。
  ・「設定」… 鍵フォルダ（KEY_FOLDER）の場所を変えられます。

コンソールで鍵を更新したい場合
  rotate-key.cmd を実行。手順は GUI と同じですが、Drive へのコピーは
  自動では行いません。「Drive にコピーしましたか？ (Y/N)」で
  Y と答えてから古い鍵が失効します。

設定ファイル（pcagent-settings.txt）
  KEY=VALUE 形式。相対パスはスクリプトのフォルダ基準。
    INSTALL_DIR  インストール先（serve の --install-dir）
    DATA_DIR     データフォルダ（既定: .\data）
    KEY_DIR      鍵フォルダ（既定: .\keys）
    KEY_FOLDER   Drive 側の鍵フォルダ（表示と案内にのみ使用）
    LISTEN       リッスン先（既定: 127.0.0.1:18787）
    FUNNEL_URL   公開 URL（空なら Tailscale のマシン名から自動生成）

困ったとき
  ・GUI が起動しない: powershell -ExecutionPolicy Bypass -File
    pcagent-gui.ps1 を直接実行してエラーメッセージを確認。
  ・pcagent.exe / pcctl.exe が見つからない: このフォルダに置いていますか。
  ・鍵を失効してしまった: 「鍵を更新」で新しい鍵を作り直せば使えます
    （古い鍵は失効済みなので戻りません）。

Windows サービス（任意、従来のコンソール起動も利用可能）
  ・pcagent.exe serve は従来通り動きます。サービスを登録していない場合は GUI から serve を起動します。
  ・サービスを登録する場合、停止・Funnel オフを確認した後、専用の非管理者アカウントを作成し、
    「サービスとしてログオン」権限と必要なデータフォルダのアクセス権を与えてください。
    管理者として起動した Windows PowerShell 5.1 で、配布フォルダから:
      .\install-service.ps1 -Credential (Get-Credential)
    パスワードをコマンドラインやログに書かないでください。
    インストーラは Manual 起動で登録するだけで、サーバーも Funnel も起動しません。
    GUI は SCM の pcagent サービスが存在すればそれを起動・停止します。
  ・サービスを LocalSystem / 管理者で動かさないでください。任意コマンド実行の権限が広がります。
    サービス登録・開始停止に必要な SCM 権限を管理者が設定してください。
    コンソール運用の GUI を安易に管理者として起動しないでください。
  ・サービスの Session 0 では Google Drive の仮想ドライブやユーザープロファイルが見えない場合があります。
    実際の利用アカウントで F: / Drive を確認してください。利用できなければコンソール運用を継続できます。
  ・サービス設定の data-dir / listen / install-dir は GUI の設定と一致させてください。
    設定変更時はサービス停止後に SCM の設定も更新してください。
  ・GUI は停止時に先に Funnel を解除し、サービスなら SCM stop、コンソールなら対象 PID を終了します。
    「停止中（ポート閉鎖確認済み）」と「オフ（公開解除設定確認済み）」が両方確認できるまで、
    停止完了と扱いません。Funnel のオフはローカル設定の確認であり、外部端末による疎通確認とは別です。
  ・他用途の 443 ルートを検出した場合は変更せず、エラーを表示します。
  ・サービスだけを SCM から停止した場合は Funnel の設定が残る可能性があります。
    GUI で停止するか、管理者が対象の公開設定を解除してください。
  ・実行中ジョブの停止、サービス復旧、実際の外部通信遮断は配備前に実機で確認してください。
