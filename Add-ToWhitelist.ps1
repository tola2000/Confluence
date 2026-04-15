<#
.SYNOPSIS
    Adds the page title of the current file to the checkinWhitelist
    in the nearest config.json found above it in the directory tree.
#>
param(
    [Parameter(Mandatory=$true)] [string]$MarkdownFile
)

if (-not (Test-Path $MarkdownFile)) {
    Write-Error "File not found: $MarkdownFile"; exit 1
}

$workspaceRoot = Split-Path $PSScriptRoot -Parent

# Walk up to find the nearest config.json
$dir = Split-Path $MarkdownFile -Parent
$configPath = $null
while ($dir -and $dir.Length -ge $workspaceRoot.Length) {
    $candidate = Join-Path $dir "config.json"
    if (Test-Path $candidate) { $configPath = $candidate; break }
    $parent = Split-Path $dir -Parent
    if ($parent -eq $dir) { break }
    $dir = $parent
}
if (-not $configPath) {
    Write-Error "No config.json found above: $(Split-Path $MarkdownFile -Parent)"; exit 1
}

# Resolve page title: check .pages.json manifest first, then derive from filename
$checkoutRoot = Split-Path $configPath -Parent
$manifestPath = Join-Path $checkoutRoot ".pages.json"
$pageTitle = $null

if (Test-Path $manifestPath) {
    $manifest = Get-Content $manifestPath -Raw | ConvertFrom-Json
    $entries = if ($manifest -is [System.Array]) { $manifest } else { @($manifest) }
    # Normalise the file path relative to the checkout root, forward-slash
    $relFile = $MarkdownFile.Substring($checkoutRoot.Length).TrimStart('\','/') -replace '\\','/'
    $entry = $entries | Where-Object { $_.file -eq $relFile } | Select-Object -First 1
    if ($entry) { $pageTitle = $entry.title }
}

if (-not $pageTitle) {
    # Derive from filename: strip prefix up to first ---, replace - with space
    $stem = [System.IO.Path]::GetFileNameWithoutExtension($MarkdownFile)
    if ($stem -match '---(.+)$') { $stem = $matches[1] }
    $pageTitle = ($stem -replace '-', ' ').Trim()
}

# Read config and update whitelist
$cfg = Get-Content $configPath -Raw | ConvertFrom-Json
$whitelist = @()
if ($cfg.PSObject.Properties['checkinWhitelist'] -and $cfg.checkinWhitelist) {
    $whitelist = @($cfg.checkinWhitelist)
}

if ($whitelist -contains $pageTitle) {
    Write-Host "[=] '$pageTitle' is already in the whitelist." -ForegroundColor DarkGray
    exit 0
}

$whitelist += $pageTitle

# Rebuild config preserving all existing fields
$newCfg = [ordered]@{}
foreach ($prop in $cfg.PSObject.Properties) {
    if ($prop.Name -eq 'checkinWhitelist') { $newCfg['checkinWhitelist'] = $whitelist }
    else { $newCfg[$prop.Name] = $prop.Value }
}
if (-not $newCfg.Contains('checkinWhitelist')) { $newCfg['checkinWhitelist'] = $whitelist }

$newCfg | ConvertTo-Json -Depth 5 | Out-File -FilePath $configPath -Encoding UTF8 -NoNewline

Write-Host "[OK] Added '$pageTitle' to whitelist in: $configPath" -ForegroundColor Green
