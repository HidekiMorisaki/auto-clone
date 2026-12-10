#requires -Version 5.1
[CmdletBinding()]
param([switch]$NoPause)

function New-RunLogDirectory {
    $root = Join-Path $PSScriptRoot 'log'
    [void][IO.Directory]::CreateDirectory($root)
    $rootItem = Get-Item -LiteralPath $root -Force -ErrorAction Stop
    if ($rootItem.Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw 'The log directory is a link or junction.'
    }

    $timestamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    for ($sequence = 1; ; $sequence++) {
        $name = $timestamp
        if ($sequence -gt 1) { $name = '{0}-{1:D2}' -f $timestamp, $sequence }
        $path = Join-Path $root $name
        try {
            [void](New-Item -Path $path -ItemType Directory -ErrorAction Stop)
            return $path
        } catch {
            if (-not (Test-Path -LiteralPath $path)) { throw }
        }
    }
}

function Write-RunLog {
    param([string]$Path, [string]$Message)

    $line = '{0} {1}{2}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message, [char]13 + [string][char]10
    [IO.File]::AppendAllText($Path, $line, $logEncoding)
}

function Invoke-RepoGit {
    param([string[]]$GitArguments)

    $ErrorActionPreference = 'Continue'
    $PSNativeCommandUseErrorActionPreference = $false
    $output = @(& $gitExecutable '-c' 'core.hooksPath=/dev/null' @GitArguments 2>&1)
    $exitCode = $LASTEXITCODE
    return [pscustomobject]@{ ExitCode = $exitCode; Output = $output }
}

function Get-GitFailure {
    param([string]$Operation, [object]$GitResult)

    # Native diagnostics can contain credential-bearing URLs. Report a category and exit code.
    $nativeText = $GitResult.Output -join ' '
    $reason = 'Git が処理を完了できませんでした。Git の設定、ネットワーク、対象へのアクセス権を確認してください。'
    switch -Regex ($nativeText) {
        'could not resolve|could not connect|failed to connect|timed out|SSL certificate|network is unreachable' {
            $reason = '接続に失敗しました。ネットワーク、プロキシ、証明書を確認してください。'
            break
        }
        'authentication failed|permission denied|repository not found|could not read username|could not read password|403' {
            $reason = '接続先が見つからないかアクセスできません。URL、権限、Git の認証設定を確認してください。'
            break
        }
        'non-fast-forward|not possible to fast-forward|diverg' {
            $reason = '履歴が分岐しています。ローカルとリモートのブランチ状態を確認してください。'
            break
        }
        'couldn.t find remote ref|remote branch .* not found' {
            $reason = '指定ブランチが見つかりません。repo.json の Branch を確認してください。'
            break
        }
        'would be overwritten|local changes|unmerged' {
            $reason = 'ローカルに競合する変更があります。作業ツリーの状態を確認してください。'
            break
        }
        'destination path .* already exists|cannot create|unable to create|invalid path' {
            $reason = '出力先に書き込めません。既存のパス、アクセス権、パスの長さを確認してください。'
            break
        }
    }
    return "$Operation に失敗しました（Git 終了コード $($GitResult.ExitCode)）。$reason"
}

function Get-RepositoryUpdateProblem {
    param([string]$Path, [object]$Repository, [object]$Item)

    if (-not $Item.PSIsContainer -or ($Item.Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        return '更新先が通常のディレクトリではありません。Folder と既存パスを確認してください。'
    }
    $top = Invoke-RepoGit @('-C', $Path, 'rev-parse', '--show-toplevel')
    if ($top.ExitCode -ne 0 -or $top.Output.Count -ne 1) {
        return '更新先の Git 作業ツリーを確認できません。Folder と既存リポジトリを確認してください。'
    }
    $topPath = [IO.Path]::GetFullPath([string]$top.Output[0])
    if (-not [string]::Equals($topPath, $Path, [StringComparison]::OrdinalIgnoreCase)) {
        return '更新先が Git 作業ツリーのルートではありません。Folder を確認してください。'
    }

    $origin = Invoke-RepoGit @('-C', $Path, 'remote', 'get-url', '--all', 'origin')
    if ($origin.ExitCode -ne 0 -or $origin.Output.Count -ne 1 -or $origin.Output[0] -cne $Repository.Url) {
        return 'origin が repo.json の Url と一致しません。既存リポジトリと設定を確認してください。'
    }
    $branch = Invoke-RepoGit @('-C', $Path, 'symbolic-ref', '--quiet', 'HEAD')
    if ($branch.ExitCode -ne 0 -or $branch.Output.Count -ne 1 -or $branch.Output[0] -cne "refs/heads/$($Repository.Branch)") {
        return '現在のブランチが repo.json の Branch と一致しません。既存リポジトリと設定を確認してください。'
    }
    $status = Invoke-RepoGit @('-C', $Path, 'status', '--porcelain=v1', '--untracked-files=all')
    if ($status.ExitCode -ne 0) { return Get-GitFailure '作業ツリーの確認' $status }
    if ($status.Output.Count -gt 0) {
        return '作業ツリーに未コミットまたは未追跡の変更があります。変更を確認してから再実行してください。'
    }
}

function Invoke-RepositoryOperation {
    param([object]$Repository)

    $destination = [IO.Path]::GetFullPath((Join-Path $PSScriptRoot $Repository.Folder))
    $existing = Get-Item -LiteralPath $destination -Force -ErrorAction SilentlyContinue
    $ref = "refs/heads/$($Repository.Branch)"
    if ($null -eq $existing) {
        $action = 'クローン'
        $head = Invoke-RepoGit @('ls-remote', '--exit-code', '--heads', '--', $Repository.Url, $ref)
        if ($head.ExitCode -eq 2) {
            return [pscustomobject]@{ Action = $action; Error = '指定ブランチが存在しません。repo.json の Branch を確認してください。' }
        }
        if ($head.ExitCode -ne 0) {
            return [pscustomobject]@{ Action = $action; Error = Get-GitFailure 'リモートブランチの確認' $head }
        }
        $gitResult = Invoke-RepoGit @('clone', '--depth', '1', '--branch', $Repository.Branch,
            '--origin', 'origin', '--no-recurse-submodules', '--', $Repository.Url, $destination)
    } else {
        $action = '更新'
        $problem = Get-RepositoryUpdateProblem $destination $Repository $existing
        if ($problem) {
            return [pscustomobject]@{ Action = $action; Error = $problem }
        }
        $gitResult = Invoke-RepoGit @('-C', $destination, 'pull', '--ff-only', '--no-rebase', '--no-squash',
            '--no-autostash', '--no-recurse-submodules', '--no-stat', 'origin', $ref)
    }

    $problem = $null
    if ($gitResult.ExitCode -ne 0) { $problem = Get-GitFailure $action $gitResult }
    return [pscustomobject]@{ Action = $action; Error = $problem }
}

$logEncoding = [Text.UTF8Encoding]::new($true, $true)
$exitCode = 2
$successes = 0
$failures = 0
$total = 0
$systemLog = $null
$mutex = $null
$hasLock = $false
$consoleEncoding = $null
$gitTerminalPrompt = $env:GIT_TERMINAL_PROMPT
$gitCredentialInteractive = $env:GCM_INTERACTIVE
$stage = 'ログの初期化'
$helpText = 'log フォルダーのパス、書き込み権限、空き容量を確認してください。'

try {
    $logDirectory = New-RunLogDirectory
    $systemLog = Join-Path $logDirectory '_system.log'
    Write-RunLog $systemLog '[開始] 一括クローン・更新'
    Write-Host "[開始] ログ $logDirectory"

    $stage = '入力検証'
    $helpText = 'Check-Json.ps1 と repo.json をスクリプトと同じフォルダーに置き、設定を確認してください。'
    $checker = Join-Path $PSScriptRoot 'Check-Json.ps1'
    $configuration = & $checker -AsResult
    if ($null -eq $configuration) { throw 'The configuration checker returned no result.' }

    if ($configuration.Issues.Count -gt 0) {
        foreach ($issue in $configuration.Issues) {
            Write-Host "[エラー] $issue" -ForegroundColor Red
            Write-RunLog $systemLog "[エラー] $issue"
        }
        Write-RunLog $systemLog '[停止] 設定を修正し、Check-Json.ps1 で確認してから再実行してください。'
        Write-Host '[停止] 設定を修正し、Check-Json.ps1 で確認してから再実行してください。' -ForegroundColor Red
    } else {
        $total = $configuration.Repositories.Count
        $stage = '実行ロックの取得'
        $helpText = '同じフォルダーで実行中のスクリプトが終了してから再実行してください。'
        $sha = [Security.Cryptography.SHA256]::Create()
        try {
            $rootBytes = [Text.Encoding]::UTF8.GetBytes($PSScriptRoot.ToUpperInvariant())
            $rootHash = [BitConverter]::ToString($sha.ComputeHash($rootBytes)).Replace('-', '')
        } finally {
            $sha.Dispose()
        }
        $mutex = [Threading.Mutex]::new($false, "Local\AutoClone-$rootHash")
        try { $hasLock = $mutex.WaitOne(0) } catch [Threading.AbandonedMutexException] { $hasLock = $true }
        if (-not $hasLock) { throw 'Another run holds the project lock.' }

        $stage = 'Git の起動準備'
        $helpText = 'Git をインストールし、git.exe に PATH が通っていることを確認してください。'
        $git = Get-Command git.exe -CommandType Application -ErrorAction Stop | Select-Object -First 1
        $gitExecutable = $git.Source
        $consoleEncoding = [Console]::OutputEncoding
        [Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
        if ($NoPause) {
            $env:GIT_TERMINAL_PROMPT = '0'
            $env:GCM_INTERACTIVE = 'never'
        }

        foreach ($repo in $configuration.Repositories) {
            $stage = "Folder=$($repo.Folder) Branch=$($repo.Branch) の処理"
            $helpText = '書き込み権限、空き容量、Git の実行環境を確認してください。'
            $repositoryLog = Join-Path $logDirectory "$($repo.Folder).log"
            Write-RunLog $repositoryLog "[開始] Folder=$($repo.Folder) Branch=$($repo.Branch)"
            $operation = Invoke-RepositoryOperation $repo
            if ($operation.Error) {
                $failures++
                $message = "[失敗] $stage [$($operation.Action)] $($operation.Error)"
                Write-Host $message -ForegroundColor Red
                Write-RunLog $repositoryLog $message
                Write-RunLog $systemLog $message
            } else {
                $successes++
                $message = "[成功] $stage [$($operation.Action)]"
                Write-Host $message -ForegroundColor Green
                Write-RunLog $repositoryLog $message
                Write-RunLog $systemLog $message
            }
        }
        $exitCode = 0
        if ($failures -gt 0) { $exitCode = 1 }
    }
} catch {
    $exitCode = 2
    $message = "[停止] $stage に失敗しました（$($_.Exception.GetType().Name)）。$helpText"
    Write-Host $message -ForegroundColor Red
    if ($systemLog) {
        try { Write-RunLog $systemLog $message } catch {
            Write-Host '[エラー] _system.log に追記できません。' -ForegroundColor Red
        }
    }
} finally {
    if ($hasLock) { $mutex.ReleaseMutex() }
    if ($mutex) { $mutex.Dispose() }
    if ($null -ne $consoleEncoding) { [Console]::OutputEncoding = $consoleEncoding }
    if ($NoPause) {
        $env:GIT_TERMINAL_PROMPT = $gitTerminalPrompt
        $env:GCM_INTERACTIVE = $gitCredentialInteractive
    }

    $skipped = $total - $successes - $failures
    if ($systemLog) {
        try {
            Write-RunLog $systemLog "[集計] 成功=$successes エラー=$failures スキップ=$skipped 終了コード=$exitCode"
        } catch {
            $exitCode = 2
            Write-Host '[エラー] _system.log に集計を書き込めません。書き込み権限と空き容量を確認してください。' -ForegroundColor Red
        }
    }
    Write-Host "[集計] 成功=$successes エラー=$failures スキップ=$skipped 終了コード=$exitCode"
    if (-not $NoPause -and -not [Console]::IsInputRedirected) {
        Write-Host '任意のキーを押すと終了します。'
        try { [void]$Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown') } catch {
            try { [void](Read-Host 'Enter を押すと終了します') } catch {}
        }
    }
}
exit $exitCode
