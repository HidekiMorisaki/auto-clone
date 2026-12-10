# auto-clone

`repo.json` に登録した Git リポジトリを、Windows 上でまとめてクローン・更新する PowerShell スクリプトです。

## 必要な環境

- Windows PowerShell 5.1 または Windows 上の PowerShell 7
[PowerShell 7 のインストール手順](https://learn.microsoft.com/ja-jp/powershell/scripting/install/installing-powershell-on-windows)
- Git for Windows。PowerShell から `git --version` を実行できるように、`git.exe` を `PATH` に追加してください
[Git for Windows のインストール](https://git-scm.com/install/windows)
- クローン元のリポジトリにアクセスできること。認証が必要な場合は、使用する URL に合わせて Git の資格情報ヘルパーや SSH を設定

### PowerShell と Git のバージョンは次のコマンドで確認できます。

```powershell
$PSVersionTable.PSVersion
git --version
```

## repo.json の設定例

このリポジトリを取得し、`Check-Json.ps1`、`Clone-Repo.ps1`、`repo.json` を同じフォルダーに置きます。`repo.json` は1件以上の設定を含む配列にし、各設定の `Url`、`Branch`、`Folder` には空でない文字列を指定します。文字コードは UTF-8（BOM あり）、改行コードは CRLF です。

```json
[
  {
    "Url": "https://github.com/HidekiMorisaki/auto-clone.git",
    "Branch": "main",
    "Folder": "auto-clone"
  },
  {
    "Url": "https://github.com/HidekiMorisaki/sample.git",
    "Branch": "main",
    "Folder": "sample"
  }
]
```

| 項目 | 指定する値 |
| --- | --- |
| `Url` | クローン元の Git URL。各 URL は配列内で一意にし、認証情報は Git 側で管理します。 |
| `Branch` | 取得・更新するブランチ名。`main` を使う場合も明記します。 |
| `Folder` | クローン先のフォルダー名。プロジェクトフォルダー直下の単一名にし、大文字・小文字を区別せず一意にします。Windows で有効な名前を使用し、`log`、`_system`、`.git` 以外を指定します。 |

## 実行方法

PowerShell でプロジェクトフォルダーを開き、以下の順に実行します。

### 1. 設定を検証する

```powershell
.\Check-Json.ps1
```

JSON の構文、必須項目、値、`Url` と `Folder` の重複を検証します。画面に `[エラー]` が表示されたら、メッセージをもとに `repo.json` を修正して再実行してください。個別の設定に問題がある場合は、設定番号や項目名が手がかりになります。

### 2. クローンまたは更新する

```powershell
.\Clone-Repo.ps1
```

最初に設定全体を検証します。検証に通ると、クローン先が存在しないリポジトリを履歴の深さ `1` でクローンします。

既存のクローンは、`origin` と現在のブランチが設定と一致し、ローカル変更がない場合に `git pull --ff-only` で更新します。リモートで削除された追跡ファイルも更新時に反映されます。個別のクローンや更新に失敗した場合は、エラーを記録して後続のリポジトリの処理を続けます。

対話実行では結果表示のあとにキー入力を待ちます。バッチ処理などで待機を省くには、どちらのスクリプトにも `-NoPause` を指定できます。認証が必要なリポジトリを `Clone-Repo.ps1 -NoPause` で扱う場合は、資格情報を事前に設定してください。

| 終了コード | `Check-Json.ps1` | `Clone-Repo.ps1` |
| --- | --- | --- |
| `0` | 検証成功 | 全件成功 |
| `1` | — | 個別の失敗またはスキップあり |
| `2` | 設定エラー | 設定不備などで開始または継続できない |

## ログの保存先と見方

`Clone-Repo.ps1` は、プロジェクトフォルダー内の `log\yyyyMMdd_HHmmss\` にログを保存します。実行時に画面に表示される `[開始] ログ` の行で保存先を確認できます。同じ秒に実行した場合は、フォルダー名の末尾に `-02` などの連番が付きます。

```text
log/
└── 20261211_091530/
    ├── _system.log
    ├── auto-clone.log
    └── claude-code-filetree.log
```

1. `_system.log` の末尾にある `[集計]` で、成功・エラー・スキップの件数と終了コードを確認します。
2. `[失敗]` がある場合は、同じ行の `Folder` と `Branch` を確認し、`{Folder}.log` を開きます。個別ログで処理の種類（クローン・更新）、結果、失敗理由を確認できます。
3. 設定エラーなどで `[停止]` がある場合は、`_system.log` の理由と対処法を確認します。設定の検証で停止した場合は、`[エラー]` に詳細が表示されます。ログの作成や書き込みで停止した場合は、画面のメッセージを確認してください。
