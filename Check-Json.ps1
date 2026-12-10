#requires -Version 5.1
[CmdletBinding()]
param([switch]$AsResult, [switch]$NoPause)

function Test-RepositoryUrl {
    param([string]$Value)

    if ($Value -match '[\s\x00-\x1f\x7f"?#\\]' -or $Value -match '^[a-zA-Z]:[/\\]') {
        return $false
    }
    if ($Value -match '^[a-zA-Z][a-zA-Z0-9+.-]*://') {
        $uri = $null
        if (-not [Uri]::TryCreate($Value, [UriKind]::Absolute, [ref]$uri)) {
            return $false
        }
        switch ($uri.Scheme) {
            'file'  { return $Value.StartsWith('file://', [StringComparison]::OrdinalIgnoreCase) -and -not $uri.UserInfo }
            'ssh'   { return $uri.Host -and $uri.UserInfo -notmatch '[:%]' }
            'http'  { return $uri.Host -and -not $uri.UserInfo }
            'https' { return $uri.Host -and -not $uri.UserInfo }
            'git'   { return $uri.Host -and -not $uri.UserInfo }
            default { return $false }
        }
    }
    return $Value -cmatch '^(?:[a-zA-Z0-9._-]+@)?(?:[a-zA-Z0-9][a-zA-Z0-9.-]*|\[[0-9a-fA-F:]+\]):[^:][^\\]*$'
}

function Test-BranchName {
    param([string]$Value)

    if ($Value -eq '@' -or $Value.StartsWith('-') -or $Value.EndsWith('.') -or
        $Value.Contains('..') -or $Value.Contains('@{') -or $Value -match '[\x00-\x20\x7f~^:?*\[\]\\"]') {
        return $false
    }
    foreach ($part in $Value.Split('/')) {
        if (-not $part -or $part.StartsWith('.') -or $part.EndsWith('.lock', [StringComparison]::Ordinal)) {
            return $false
        }
    }
    return $true
}

function Read-RepositoryConfiguration {
    param([string]$Path)

    $issues = [Collections.Generic.List[string]]::new()
    $repositories = [Collections.Generic.List[object]]::new()
    $result = [pscustomobject]@{ Issues = $issues; Repositories = $repositories }

    try {
        $bytes = [IO.File]::ReadAllBytes($Path)
        $offset = 0
        if ($bytes.Length -ge 3 -and $bytes[0] -eq 239 -and $bytes[1] -eq 187 -and $bytes[2] -eq 191) {
            $offset = 3
        }
        $utf8 = [Text.UTF8Encoding]::new($false, $true)
        $json = $utf8.GetString($bytes, $offset, $bytes.Length - $offset)
    } catch [IO.FileNotFoundException] {
        $issues.Add('repo.json がありません。スクリプトと同じフォルダーに置いてください。')
        return $result
    } catch {
        $issues.Add('repo.json を UTF-8 として読み込めません。ファイルの文字コードと読み取り権限を確認してください。')
        return $result
    }

    # The JSON reader accepts trailing commas. Check the JSON tokens before reading the structure.
    $stringToken = '"(?:[^"\\\x00-\x1f]|\\(?:["\\/bfnrt]|u[0-9a-fA-F]{4}))*"'
    $tokenPattern = '\G[ \t\r\n]*(?<Token>' + $stringToken +
        '|[\[\]{},:]|(?:true|false|null|-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?)(?![0-9A-Za-z_.+-]))'
    $previous = ''
    $position = 0
    $syntaxError = $false
    foreach ($match in [regex]::Matches($json, $tokenPattern)) {
        $token = $match.Groups['Token']
        if ($previous -eq ',' -and $token.Value -in @('}', ']')) {
            $position = $token.Index
            $syntaxError = $true
            break
        }
        $position = $match.Index + $match.Length
        $previous = $token.Value
    }
    if ($syntaxError -or $json.Substring($position) -notmatch '\A[ \t\r\n]*\z') {
        $line = 1 + [regex]::Matches($json.Substring(0, $position), '\r\n|\n|\r').Count
        $issues.Add("repo.json の JSON 構文が無効です（$($line)行目付近）。")
        return $result
    }

    $reader = $null
    try {
        Add-Type -AssemblyName System.Runtime.Serialization -ErrorAction Stop
        $reader = [Runtime.Serialization.Json.JsonReaderWriterFactory]::CreateJsonReader(
            $utf8.GetBytes($json), [Xml.XmlDictionaryReaderQuotas]::new()
        )
        $document = [Xml.XmlDocument]::new()
        $document.PreserveWhitespace = $true
        $document.Load($reader)
    } catch {
        $issues.Add('repo.json の JSON 構文が無効か、読み込める構造の上限を超えています。')
        return $result
    } finally {
        if ($reader) { $reader.Dispose() }
    }

    $root = $document.DocumentElement
    if ($root.GetAttribute('type') -ne 'array' -or -not $root.HasChildNodes) {
        $issues.Add('repo.json の最上位には1件以上の設定を含む配列を指定してください。')
        return $result
    }

    $urls = [Collections.Generic.Dictionary[string,int]]::new([StringComparer]::Ordinal)
    $folders = [Collections.Generic.Dictionary[string,int]]::new([StringComparer]::OrdinalIgnoreCase)
    $required = @('Url', 'Branch', 'Folder')
    $row = 0
    foreach ($item in $root.ChildNodes) {
        $row++
        if ($item.GetAttribute('type') -ne 'object') {
            $issues.Add("[$row] 設定は JSON オブジェクトで指定してください。")
            continue
        }

        # The JSON-to-XML reader can map a leading __type property to an attribute.
        if ($item.HasAttribute('__type')) {
            $issues.Add("[$row] __type は無効な項目名です。Url / Branch / Folder を指定してください。")
        }

        $fields = @{}
        foreach ($property in $item.ChildNodes) {
            $name = $property.LocalName
            if ($property.NamespaceURI -or $name -cnotin $required) {
                $issues.Add("[$row] 項目名が無効です。Url / Branch / Folder を指定してください。")
                continue
            }
            if ($fields.ContainsKey($name)) {
                $issues.Add("[$row] $name が同じ設定に複数回指定されています。")
                continue
            }
            $fields[$name] = $null
            if ($property.GetAttribute('type') -eq 'string' -and
                -not [string]::IsNullOrWhiteSpace($property.InnerText)) {
                $fields[$name] = $property.InnerText
            }
        }
        foreach ($name in $required) {
            if (-not $fields[$name]) {
                $issues.Add("[$row] $name には空でない文字列を指定してください。")
            }
        }

        $url = $fields.Url
        if ($url) {
            if (-not (Test-RepositoryUrl $url)) {
                $issues.Add("[$row] Url には認証情報やクエリを含まない Git URL を指定してください。")
            } elseif ($urls.ContainsKey($url)) {
                $issues.Add("[$row] Url は [$($urls[$url])] の Url と重複しています。")
            } else {
                $urls.Add($url, $row)
            }
        }
        if ($fields.Branch -and -not (Test-BranchName $fields.Branch)) {
            $issues.Add("[$row] Branch に有効な Git ブランチ名を指定してください。")
        }
        $folder = $fields.Folder
        if ($folder) {
            if ($folder -match '[<>:"/\\|?*\x00-\x1f]|[ .]$|^\s' -or $folder.Length -gt 251 -or
                $folder -match '^(?:CON|PRN|AUX|NUL|COM[1-9¹²³]|LPT[1-9¹²³]|CONIN\$|CONOUT\$) *(?:\.|$)' -or
                $folder -in @('log', '_system', '.git')) {
                $issues.Add("[$row] Folder が無効か、このプロジェクトの予約名です。Windows で有効な単一フォルダー名を指定してください。")
            } elseif ($folders.ContainsKey($folder)) {
                $issues.Add("[$row] Folder は [$($folders[$folder])] の Folder と重複しています。大文字・小文字は区別しません。")
            } else {
                $folders.Add($folder, $row)
            }
        }

        $repositories.Add([pscustomobject]@{ Url = $fields.Url; Branch = $fields.Branch; Folder = $fields.Folder })
    }
    return $result
}

$result = Read-RepositoryConfiguration (Join-Path $PSScriptRoot 'repo.json')
if ($AsResult) {
    return $result
}
$exitCode = 0
if ($result.Issues.Count -gt 0) {
    foreach ($issue in $result.Issues) {
        Write-Host "[エラー] $issue" -ForegroundColor Red
    }
    $exitCode = 2
} else {
    Write-Host "[成功] repo.json を検証しました。設定 $($result.Repositories.Count) 件。" -ForegroundColor Green
}

if (-not $NoPause -and -not [Console]::IsInputRedirected) {
    Write-Host '任意のキーを押すと終了します。'
    try { [void]$Host.UI.RawUI.ReadKey('NoEcho,IncludeKeyDown') } catch {
        try { [void](Read-Host 'Enter を押すと終了します') } catch {}
    }
}
exit $exitCode
