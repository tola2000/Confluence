<#
.SYNOPSIS
    Wrapper called by VS Code tasks. Reads a space config.json and runs
    Publish-Confluence.ps1 with the correct SpaceKey and PageTitle.
    Using -File avoids single-quote quoting issues in -Command mode.
#>
param(
    [Parameter(Mandatory=$true)]  [string]$ConfigFile,
    [Parameter(Mandatory=$true)]  [ValidateSet("checkout","checkin","diff")]
    [string]$Action
)

if (-not (Test-Path $ConfigFile)) {
    Write-Error "File not found: $ConfigFile"; exit 1
}

$workspaceRoot = Split-Path $PSScriptRoot -Parent

# If the supplied file is not a config.json, walk up to find the nearest one
$resolvedConfig = $ConfigFile
if ([System.IO.Path]::GetFileName($ConfigFile) -ne "config.json") {
    $dir = Split-Path $ConfigFile -Parent
    $resolvedConfig = $null
    while ($dir -and $dir.Length -ge $workspaceRoot.Length) {
        $candidate = Join-Path $dir "config.json"
        if (Test-Path $candidate) {
            $resolvedConfig = $candidate
            break
        }
        $parent = Split-Path $dir -Parent
        if ($parent -eq $dir) { break }
        $dir = $parent
    }
    if (-not $resolvedConfig) {
        Write-Error "No config.json found in or above: $(Split-Path $ConfigFile -Parent)"
        exit 1
    }
    Write-Host "Using config: $resolvedConfig" -ForegroundColor DarkGray
}

$cfg = Get-Content $resolvedConfig -Raw | ConvertFrom-Json

if (-not $cfg.spaceKey) {
    Write-Error "Not a space config (missing spaceKey): $resolvedConfig"
    exit 1
}

# Derive space folder name = first path component relative to workspace root
$rel = $resolvedConfig.Substring($workspaceRoot.Length).TrimStart('\', '/')
$sk  = $rel.Split([char]92)[0].Split([char]47)[0]

$publishScript = Join-Path $PSScriptRoot "Publish-Confluence.ps1"
$diffScript    = Join-Path $PSScriptRoot "Diff-Confluence.ps1"

if ($Action -eq "diff") {
    $pageTitle = $cfg.parentPage
    $folderName = if ($pageTitle) { ($pageTitle -replace '[\\/:*?<>|"]','-') -replace '\s+','-' } else { "" }
    $spaceDir = Join-Path $workspaceRoot $sk
    $folder   = if ($folderName) { Join-Path $spaceDir $folderName } else { $spaceDir }
    if (-not (Test-Path $folder)) {
        Write-Error "Checkout folder not found: $folder"
        exit 1
    }
    Get-ChildItem -Path $folder -Filter "*.md" -Recurse | ForEach-Object {
        & $diffScript -SpaceKey $sk -MarkdownFile $_.FullName
    }
} else {
    $pageTitle = if ($cfg.PSObject.Properties['parentPage']) { $cfg.parentPage } else { "" }
    $psArgs = @{
        SpaceKey = $sk
        Action   = $Action
    }
    if ($pageTitle) { $psArgs.PageTitle = $pageTitle }
    & $publishScript @psArgs
}
