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
  ・「最近の接続」… 直近5分の認証済みリクエストを IP ごとに集計し、最終時刻順に最大5件表示。
    IP は端末識別子ではなく、表示はオンライン状態を保証しません。認証拒否等の記録は監査ログに残ります。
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

起動・停止と状態確認
  ・通常の Windows ユーザー権限で GUI から pcagent.exe serve を起動・停止できます。
    常駐エグゼキュータから起動する場合も、同じ実行ファイル・設定・データを使い、
    同時に複数のサーバーを起動しないでください。自動再起動の設定にも注意してください。
  ・停止時は対象の Funnel を先に解除し、対象 PID のプロセスツリーを終了します。
    プロセス消滅、待受ポート閉鎖、Funnel 公開解除設定を個別に確認します。
  ・Funnel のオフ表示はローカル設定の確認です。外部からの接続遮断は別途確認してください。
  ・他用途の 443 ルートを検出した場合は変更せず、エラーを表示します。
  ・F: / Google Drive のアクセス権は起動したユーザーとセッションに依存します。
