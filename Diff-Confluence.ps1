<#
.SYNOPSIS
    Diff a local Markdown file against the latest version on Confluence.

.DESCRIPTION
    Downloads the current Confluence version of the page matching the local file,
    writes it to a temp file, and opens a VS Code side-by-side diff.

    Page title lookup order:
      1. The .pages.json manifest in the nearest checkout folder above the file.
      2. The filename stem (hyphens → spaces, drop prefix up to first ---).

.EXAMPLE
    .\Diff-Confluence.ps1 -SpaceKey ENA -MarkdownFile ".\ENA\Rev-2026\TAR26---Development-platforms\TAR26---IAM-Platform.md"
#>

param(
    [Parameter(Mandatory = $true)]
    [string]$MarkdownFile,

    [Parameter(Mandatory = $true)]
    [string]$SpaceKey,

    [string]$ConfigPath
)

# ── Resolve paths ─────────────────────────────────────────────────────────────
if ([string]::IsNullOrWhiteSpace($PSScriptRoot)) {
    $ScriptRoot = Split-Path -Parent (Resolve-Path $MyInvocation.MyCommand.Path)
} else {
    $ScriptRoot = $PSScriptRoot
}
if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path $ScriptRoot "config.json"
}

$localFile = Resolve-Path $MarkdownFile -ErrorAction Stop | Select-Object -ExpandProperty Path
$workspaceRoot = Split-Path $ScriptRoot -Parent

# ── Load credentials ──────────────────────────────────────────────────────────
if (-not (Test-Path $ConfigPath)) { Write-Error "Global config not found: $ConfigPath"; exit 1 }
$config  = Get-Content $ConfigPath -Raw | ConvertFrom-Json
$baseUrl = $config.confluenceBaseUrl.TrimEnd('/')
$token   = $config.personalAccessToken
if ([string]::IsNullOrWhiteSpace($token)) { Write-Error "Set personalAccessToken in config.json"; exit 1 }

# ── Load space config ─────────────────────────────────────────────────────────
$spaceDir     = Join-Path $workspaceRoot $SpaceKey.ToLower()
$spaceCfgPath = Join-Path $spaceDir "config.json"
if (-not (Test-Path $spaceCfgPath)) {
    $found = Get-ChildItem -Path $spaceDir -Filter "config.json" -Recurse -Depth 2 -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($found) { $spaceCfgPath = $found.FullName }
}
if (-not (Test-Path $spaceCfgPath)) { Write-Error "Space config not found under: $spaceDir"; exit 1 }
$spaceCfg = Get-Content $spaceCfgPath -Raw | ConvertFrom-Json
$spaceKey = $spaceCfg.spaceKey

# ── TLS & headers ─────────────────────────────────────────────────────────────
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
$headers = @{
    "Authorization"     = "Bearer $token"
    "Content-Type"      = "application/json"
    "Accept"            = "application/json"
    "X-Atlassian-Token" = "no-check"
}

function Invoke-ConfluenceApi {
    param([string]$Uri, [string]$Method = "Get", [string]$Body)
    $p = @{ Uri = $Uri; Headers = $headers; Method = $Method; ContentType = "application/json; charset=utf-8"; UseBasicParsing = $true }
    if ($Body) { $p.Body = [System.Text.Encoding]::UTF8.GetBytes($Body) }
    $response = Invoke-WebRequest @p
    $rawBytes = $response.RawContentStream.ToArray()
    return [System.Text.Encoding]::UTF8.GetString($rawBytes) | ConvertFrom-Json
}

# ── Resolve page title ────────────────────────────────────────────────────────
# Walk up from the file's directory looking for a .pages.json manifest
$pageTitle = $null
$dir = Split-Path $localFile -Parent
while ($dir -and $dir -ne (Split-Path $dir -Parent)) {
    $manifest = Join-Path $dir ".pages.json"
    if (Test-Path $manifest) {
        $entries = Get-Content $manifest -Raw | ConvertFrom-Json
        if ($entries -isnot [System.Array]) { $entries = @($entries) }
        $stem = [System.IO.Path]::GetFileNameWithoutExtension($localFile)
        $match = $entries | Where-Object { $_.file -like "*$stem*" } | Select-Object -First 1
        if ($match) {
            $pageTitle = $match.title
            Write-Host "   Matched title from manifest: '$pageTitle'" -ForegroundColor DarkGray
            break
        }
    }
    $dir = Split-Path $dir -Parent
}

# Fallback: derive title from filename stem
if (-not $pageTitle) {
    $stem = [System.IO.Path]::GetFileNameWithoutExtension($localFile)
    # Drop prefix up to and including first --- (e.g. TAR26---IAM-Platform → IAM-Platform)
    if ($stem -match '^[^-]+-{3}(.+)$') { $stem = $Matches[1] }
    $pageTitle = $stem -replace '-', ' '
    Write-Host "   Derived title from filename: '$pageTitle'" -ForegroundColor DarkGray
}

# ── Fetch Confluence page ─────────────────────────────────────────────────────
Write-Host "`nFetching '$pageTitle' from Confluence space '$spaceKey'..." -ForegroundColor Cyan

$searchUrl = "$baseUrl/rest/api/content?title=$([Uri]::EscapeDataString($pageTitle))&spaceKey=$spaceKey&expand=body.storage,version&limit=1"
$result    = Invoke-ConfluenceApi -Uri $searchUrl
$page      = if ($result.results) { $result.results[0] } else { $null }

if (-not $page) {
    Write-Error "Page not found in Confluence: '$pageTitle' (space: $spaceKey)"
    exit 1
}

Write-Host "   Found: '$($page.title)'  v$($page.version.number)" -ForegroundColor White

# ── Convert storage format → Markdown ────────────────────────────────────────
# Use the same converter as checkout/download so the diff only shows real changes.
. "$ScriptRoot\Confluence-Converters.ps1"
$md = Convert-ConfluenceToMarkdown -Html $page.body.storage.value

# ── Compare with local file ───────────────────────────────────────────────────
$localContent = (Get-Content $localFile -Raw -Encoding UTF8).Trim() -replace '\r\n',"`n"
$confluenceContent = $md.Trim() -replace '\r\n',"`n"

if ($localContent -eq $confluenceContent) {
    Write-Host "   [=] No changes: $($page.title) is identical to Confluence v$($page.version.number)" -ForegroundColor Green
    exit 0
}

# ── Write to temp file ────────────────────────────────────────────────────────
$tmpDir  = Join-Path ([System.IO.Path]::GetTempPath()) "confluence-diff"
if (-not (Test-Path $tmpDir)) { New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null }
$safeName = ($page.title -replace '[\\/:*?<>|"&]', '-') -replace '\s+', '-'
$tmpFile  = Join-Path $tmpDir "$safeName--confluence-v$($page.version.number).md"
$md | Out-File -FilePath $tmpFile -Encoding UTF8

Write-Host "   Confluence version written to: $tmpFile" -ForegroundColor DarkGray

# ── Resolve 'code' CLI ────────────────────────────────────────────────────────
# When running inside a VS Code task the shell may not have 'code' on PATH.
# Look for code.cmd in the standard installation locations.
$codeCli = Get-Command code -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source
if (-not $codeCli) {
    $candidates = @(
        "$env:LOCALAPPDATA\Programs\Microsoft VS Code\bin\code.cmd",
        "$env:ProgramFiles\Microsoft VS Code\bin\code.cmd",
        "${env:ProgramFiles(x86)}\Microsoft VS Code\bin\code.cmd"
    )
    $codeCli = $candidates | Where-Object { Test-Path $_ } | Select-Object -First 1
}
if (-not $codeCli) { Write-Error "code CLI not found. Ensure VS Code is installed."; exit 1 }

# ── Open VS Code diff ─────────────────────────────────────────────────────────
Write-Host "`n   [!] Changes detected — opening diff: Confluence (left) vs Local (right)..." -ForegroundColor Yellow
& $codeCli --diff `"$tmpFile`" `"$localFile`"

Write-Host "[OK] Diff opened.`n" -ForegroundColor Green
