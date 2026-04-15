<#
.SYNOPSIS
    Dispatcher for config-file-driven Confluence actions (checkout / checkin / diff).
    Called from VS Code tasks with -File so that paths with special characters
    (apostrophes, parentheses, etc.) are passed as clean arguments without quoting issues.
#>
param(
    [Parameter(Mandatory=$true)]  [string]$ConfigFile,
    [Parameter(Mandatory=$true)]  [ValidateSet("checkout","checkin","diff")] [string]$Action,
    [Parameter(Mandatory=$true)]  [string]$WorkspaceFolder
)

if (-not (Test-Path $ConfigFile)) { Write-Error "Config file not found: $ConfigFile"; exit 1 }
$cfg = Get-Content $ConfigFile -Raw | ConvertFrom-Json
if (-not $cfg.spaceKey) {
    Write-Error "Not a space config (missing spaceKey). Open a space config.json, not the global credentials file."
    exit 1
}

# Derive space folder: first path component relative to workspace root
$rel = $ConfigFile.Substring($WorkspaceFolder.Length).TrimStart('\','/')
$sk  = $rel.Split([char]92)[0].Split([char]47)[0]

$scriptDir = Join-Path $WorkspaceFolder '.confluence'

if ($Action -eq 'diff') {
    $pageSlug = if ($cfg.parentPage) { $cfg.parentPage -replace ' ','-' } else { '' }
    $folder   = Join-Path (Join-Path $WorkspaceFolder $sk) $pageSlug
    if (-not (Test-Path $folder)) { Write-Error "Checkout folder not found: $folder"; exit 1 }
    Get-ChildItem -Path $folder -Filter '*.md' -Recurse | ForEach-Object {
        & (Join-Path $scriptDir 'Diff-Confluence.ps1') -SpaceKey $sk -MarkdownFile $_.FullName
    }
} else {
    $pageTitle = if ($cfg.parentPage) { $cfg.parentPage } else { '' }
    & (Join-Path $scriptDir 'Publish-Confluence.ps1') -SpaceKey $sk -PageTitle $pageTitle -Action $Action
}
