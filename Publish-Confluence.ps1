<#
.SYNOPSIS
    Publish, download, or manage Confluence pages from VS Code.

.DESCRIPTION
    Uses the on-prem Confluence REST API with a Personal Access Token (PAT).
    Credentials live in .confluence/config.json.
    Per-space settings (spaceKey, parentPageId, checkinWhitelist) live in
    .confluence/<SpaceKey>/config.json.
    Checked-out pages are stored under .confluence/<SpaceKey>/<PageDir>/.

.EXAMPLE
    .\Publish-Confluence.ps1 -SpaceKey ENA -Action list
    .\Publish-Confluence.ps1 -SpaceKey ENA -PageTitle "My Page" -Action get
    .\Publish-Confluence.ps1 -SpaceKey ENA -PageTitle "My Page" -Action download
    .\Publish-Confluence.ps1 -SpaceKey ENA -PageTitle "My Page" -Action checkout
    .\Publish-Confluence.ps1 -SpaceKey ENA -PageTitle "My Page" -Action checkin
    .\Publish-Confluence.ps1 -SpaceKey ENA -MarkdownFile ".\strategy.md" -Action publish
#>

param(
    [string]$MarkdownFile,
    [string]$PageTitle,
    [Parameter(Mandatory=$false)]
    [string]$SpaceKey,
    [ValidateSet("publish", "get", "list", "download", "checkout", "checkin")]
    [string]$Action = "publish",
    [string]$ConfigPath
)

# Resolve script root reliably (PSScriptRoot can be empty in PS 5.1 via cmd -File)
if ([string]::IsNullOrWhiteSpace($PSScriptRoot)) {
    $ScriptRoot = Split-Path -Parent (Resolve-Path $MyInvocation.MyCommand.Path)
} else {
    $ScriptRoot = $PSScriptRoot
}
if ([string]::IsNullOrWhiteSpace($ConfigPath)) {
    $ConfigPath = Join-Path $ScriptRoot "config.json"
}

# -- Load Global Configuration (credentials only) -----------------------------
if (-not (Test-Path $ConfigPath)) {
    Write-Error "Global config not found: $ConfigPath"
    exit 1
}

$config  = Get-Content $ConfigPath -Raw | ConvertFrom-Json
$baseUrl = $config.confluenceBaseUrl.TrimEnd('/')
$token   = $config.personalAccessToken

if ([string]::IsNullOrWhiteSpace($token)) { Write-Error "Set personalAccessToken in config.json"; exit 1 }

# -- Load Per-Space Configuration ----------------------------------------------
if ([string]::IsNullOrWhiteSpace($SpaceKey)) {
    Write-Error "Provide -SpaceKey (e.g. ENA). Each space has its own config under .confluence/<SpaceKey>/."
    exit 1
}
$workspaceRoot = Split-Path $ScriptRoot -Parent
$spaceDir      = Join-Path $workspaceRoot $SpaceKey.ToLower()
$spaceCfgPath  = Join-Path $spaceDir "config.json"
if (-not (Test-Path $spaceCfgPath)) {
    $found = Get-ChildItem -Path $spaceDir -Filter "config.json" -Recurse -Depth 2 -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($found) { $spaceCfgPath = $found.FullName }
}
if (-not (Test-Path $spaceCfgPath)) {
    Write-Error "Space config not found under: $spaceDir  -- create <spaceDir>/config.json or <spaceDir>/<checkout>/config.json"
    exit 1
}
$spaceCfg  = Get-Content $spaceCfgPath -Raw | ConvertFrom-Json
$spaceKey  = $spaceCfg.spaceKey
$parentId  = $spaceCfg.parentPageId
$whitelist = @()
if ($spaceCfg.PSObject.Properties['checkinWhitelist'] -and $spaceCfg.checkinWhitelist) {
    $whitelist = @($spaceCfg.checkinWhitelist)
}
if ([string]::IsNullOrWhiteSpace($spaceKey)) { Write-Error "Set spaceKey in $spaceCfgPath"; exit 1 }

# -- TLS & Headers -------------------------------------------------------------
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$headers = @{
    "Authorization"     = "Bearer $token"
    "Content-Type"      = "application/json"
    "Accept"            = "application/json"
    "X-Atlassian-Token" = "no-check"
}

# -- API wrapper ---------------------------------------------------------------
function Invoke-ConfluenceApi {
    param([string]$Uri, [string]$Method = "Get", [string]$Body)
    $p = @{ Uri = $Uri; Headers = $headers; Method = $Method; ContentType = "application/json; charset=utf-8"; UseBasicParsing = $true }
    if ($Body) { $p.Body = [System.Text.Encoding]::UTF8.GetBytes($Body) }
    # Use Invoke-WebRequest + explicit UTF-8 decoding to avoid
    # PowerShell 5.1 Invoke-RestMethod encoding bug (produces Â artifacts)
    $response = Invoke-WebRequest @p
    $rawBytes = $response.RawContentStream.ToArray()
    $text = [System.Text.Encoding]::UTF8.GetString($rawBytes)
    return $text | ConvertFrom-Json
}

. "$PSScriptRoot\Confluence-Converters.ps1"

# -- API Functions -------------------------------------------------------------
function Find-Page {
    param([string]$Title)
    $enc = [System.Uri]::EscapeDataString($Title)
    try {
        $r = Invoke-ConfluenceApi -Uri "$baseUrl/rest/api/content?title=$enc&spaceKey=$spaceKey&expand=version"
        if ($r.results -and $r.results.Count -gt 0) { return $r.results[0] }
    } catch { Write-Warning "Search error: $($_.Exception.Message)" }
    return $null
}

function Get-PageContent {
    param([string]$PageId)
    try { return Invoke-ConfluenceApi -Uri "$baseUrl/rest/api/content/${PageId}?expand=body.storage,version,space" }
    catch { Write-Error "Download failed: $($_.Exception.Message)"; return $null }
}

function New-Page {
    param([string]$Title, [string]$Content, [string]$AncestorId = "")
    $body = @{ type = "page"; title = $Title; space = @{ key = $spaceKey }; body = @{ storage = @{ value = $Content; representation = "storage" } } }
    $effectiveParent = if ($AncestorId) { $AncestorId } else { $parentId }
    if ($effectiveParent) { $body.ancestors = @(@{ id = $effectiveParent }) }
    $json = $body | ConvertTo-Json -Depth 10
    try {
        $r = Invoke-ConfluenceApi -Uri "$baseUrl/rest/api/content" -Method Post -Body $json
        Write-Host "[OK] Created: $($r.title) (ID $($r.id))" -ForegroundColor Green
        Write-Host "   URL: $baseUrl$($r._links.webui)"
        return $r
    } catch {
        Write-Error "Create failed: $($_.Exception.Message)"
        if ($_.ErrorDetails.Message) { Write-Error $_.ErrorDetails.Message }
        return $null
    }
}

function Update-Page {
    param([string]$PageId, [string]$Title, [string]$Content, [int]$Ver)
    $body = @{ id = $PageId; type = "page"; title = $Title; space = @{ key = $spaceKey }; version = @{ number = $Ver + 1 }; body = @{ storage = @{ value = $Content; representation = "storage" } } }
    $json = $body | ConvertTo-Json -Depth 10
    try {
        $r = Invoke-ConfluenceApi -Uri "$baseUrl/rest/api/content/$PageId" -Method Put -Body $json
        Write-Host "[OK] Updated: $($r.title) v$($r.version.number)" -ForegroundColor Green
        Write-Host "   URL: $baseUrl$($r._links.webui)"
        return $r
    } catch {
        Write-Error "Update failed: $($_.Exception.Message)"
        if ($_.ErrorDetails.Message) { Write-Error $_.ErrorDetails.Message }
        return $null
    }
}

# -- Recursive Checkout --------------------------------------------------------
function Save-PageAndChildren {
    param([string]$PageId, [string]$Dir, [string]$RelPath = "", [string]$ParentPageId = "", [int]$Depth = 0, [hashtable]$ExistingManifest = @{})
    $indent = "  " * $Depth

    # Fetch metadata only first (no body) to check version
    $safe = $null
    try {
        $meta = Invoke-ConfluenceApi -Uri "$baseUrl/rest/api/content/$PageId`?expand=version,ancestors"
    } catch {
        Write-Warning "${indent}  Could not fetch metadata for $PageId"
        return
    }
    $safe = ($meta.title -replace '[\\/:*?<>|"]','-') -replace '\s+','-'
    $relFile = if ($RelPath) { "$RelPath/$safe.md" } else { "$safe.md" }

    # Check if we already have this version locally
    $existing = $ExistingManifest[$relFile]
    if ($existing -and $existing.version -eq $meta.version.number -and (Test-Path (Join-Path $Dir "$safe.md"))) {
        Write-Host "$indent  [SKIP] $($meta.title) (v$($meta.version.number) unchanged)" -ForegroundColor DarkGray
        # Re-emit existing manifest entry as-is
        [PSCustomObject]@{
            file     = $existing.file
            title    = $existing.title
            id       = $existing.id
            version  = $existing.version
            hash     = $existing.hash
            parentId = $existing.parentId
        }
    } else {
        # Download full content
        $page = Get-PageContent -PageId $PageId
        if (-not $page) { return }

        if (-not (Test-Path $Dir)) { New-Item -ItemType Directory -Path $Dir -Force | Out-Null }
        $outFile = Join-Path $Dir "$safe.md"
        $md = Convert-ConfluenceToMarkdown -Html $page.body.storage.value
        $md | Out-File -FilePath $outFile -Encoding UTF8
        Write-Host "$indent  [OK] $($page.title) (v$($page.version.number))" -ForegroundColor Green

        $fileHash = (Get-FileHash -Path $outFile -Algorithm SHA256).Hash

        [PSCustomObject]@{
            file     = $relFile
            title    = $page.title
            id       = $page.id
            version  = $page.version.number
            hash     = $fileHash
            parentId = $ParentPageId
        }
    }

    # Get children
    try {
        $children = Invoke-ConfluenceApi -Uri "$baseUrl/rest/api/content/$PageId/child/page?limit=100&expand=version"
        if ($children.results -and $children.results.Count -gt 0) {
            # Depth 0: checkout dir is already named after the root page,
            #          so children stay in the same directory.
            # Depth 1+: create a subfolder named after this page for its children.
            if ($Depth -eq 0) {
                $childDir = $Dir
                $childRel = $RelPath
            } else {
                $childDir = Join-Path $Dir $safe
                $childRel = if ($RelPath) { "$RelPath/$safe" } else { $safe }
            }
            foreach ($child in $children.results) {
                Save-PageAndChildren -PageId $child.id -Dir $childDir -RelPath $childRel -ParentPageId $meta.id -Depth ($Depth + 1) -ExistingManifest $ExistingManifest
            }
        }
    } catch {
        Write-Warning "${indent}  Could not get children: $($_.Exception.Message)"
    }
}

# -- Main ----------------------------------------------------------------------
switch ($Action) {
    "list" {
        try {
            $r = Invoke-ConfluenceApi -Uri "$baseUrl/rest/api/content?spaceKey=$spaceKey&limit=50&expand=version"
            Write-Host "`nPages in space '$spaceKey':" -ForegroundColor Cyan
            Write-Host ("=" * 70)
            foreach ($p in $r.results) {
                Write-Host "  [$($p.id)] $($p.title)  (v$($p.version.number))" -ForegroundColor White
            }
            Write-Host ("=" * 70)
            Write-Host "  Total: $($r.size) pages`n"
        } catch { Write-Error "List failed: $($_.Exception.Message)" }
    }
    "get" {
        if (-not $PageTitle) { Write-Error "Provide -PageTitle"; exit 1 }
        $p = Find-Page -Title $PageTitle
        if ($p) {
            Write-Host "`nPage found:" -ForegroundColor Cyan
            Write-Host "   ID:      $($p.id)"
            Write-Host "   Title:   $($p.title)"
            Write-Host "   Version: $($p.version.number)`n"
        } else { Write-Host "Not found: '$PageTitle' in space '$spaceKey'" -ForegroundColor Yellow }
    }
    "download" {
        if (-not $PageTitle) { Write-Error "Provide -PageTitle"; exit 1 }
        Write-Host "`nSearching '$PageTitle' in '$spaceKey'..." -ForegroundColor Cyan
        $p = Find-Page -Title $PageTitle
        if (-not $p) { Write-Host "Not found." -ForegroundColor Yellow; exit 1 }
        Write-Host "   Found ID $($p.id) v$($p.version.number)" -ForegroundColor White
        $full = Get-PageContent -PageId $p.id
        if (-not $full) { exit 1 }
        $md = Convert-ConfluenceToMarkdown -Html $full.body.storage.value
        $safe = ($PageTitle -replace '[\\/:*?<>|"]','-') -replace '\s+','-'
        if (-not (Test-Path $spaceDir)) { New-Item -ItemType Directory -Path $spaceDir -Force | Out-Null }
        $out = Join-Path $spaceDir "$safe.md"
        $md | Out-File -FilePath $out -Encoding UTF8
        Write-Host "[OK] Downloaded to: $out`n" -ForegroundColor Green
    }
    "checkout" {
        if (-not $PageTitle) {
            # No title supplied  -  fall back to the space homepage (root checkout)
            Write-Host "`nNo page title specified  -  fetching space homepage for '$spaceKey'..." -ForegroundColor Cyan
            try {
                $spaceInfo = Invoke-ConfluenceApi -Uri "$baseUrl/rest/api/space/${spaceKey}?expand=homepage"
                $p = $spaceInfo.homepage
                if (-not $p) { Write-Error "Could not resolve homepage for space '$spaceKey'"; exit 1 }
                $PageTitle = $p.title
                Write-Host "   Using homepage: '$PageTitle' (ID $($p.id))" -ForegroundColor White
            } catch { Write-Error "Space lookup failed: $($_.Exception.Message)"; exit 1 }
        } else {
            Write-Host "`nSearching '$PageTitle' in '$spaceKey'..." -ForegroundColor Cyan
            $p = Find-Page -Title $PageTitle
            if (-not $p) { Write-Host "Not found." -ForegroundColor Yellow; exit 1 }
        }

        # Create output directory: <spaceDir>/<page>/
        $dirName = ($PageTitle -replace '[\\/:*?<>|"]','-') -replace '\s+','-'
        $targetDir = Join-Path $spaceDir $dirName
        Write-Host "Checking out '$PageTitle' + children into: $targetDir" -ForegroundColor Cyan
        Write-Host ""

        # Load existing manifest for version comparison (skip unchanged pages)
        $existingManifestLookup = @{}
        $existingManifestPath = Join-Path $targetDir ".pages.json"
        if (Test-Path $existingManifestPath) {
            $existingJson = Get-Content $existingManifestPath -Raw | ConvertFrom-Json
            $existingEntries = if ($existingJson -is [System.Array]) { $existingJson } else { @($existingJson) }
            foreach ($e in $existingEntries) { $existingManifestLookup[$e.file] = $e }
            Write-Host "   Existing manifest found: $($existingEntries.Count) entries - skipping unchanged pages" -ForegroundColor DarkGray
        }

        $manifest = @(Save-PageAndChildren -PageId $p.id -Dir $targetDir -Depth 0 -ExistingManifest $existingManifestLookup)
        # Save manifest so checkin knows the original titles and IDs
        $manifestPath = Join-Path $targetDir ".pages.json"
        $manifest | ConvertTo-Json -Depth 5 | Out-File -FilePath $manifestPath -Encoding UTF8
        Write-Host "   Manifest saved: .pages.json ($($manifest.Count) entries)" -ForegroundColor DarkGray

        $count = (Get-ChildItem -Path $targetDir -Filter *.md -Recurse).Count
        Write-Host "`n[OK] Checked out $count page(s) into: $targetDir`n" -ForegroundColor Green
    }
    "checkin" {
        # For root-level checkins (no parent page), use the space directory directly
        if ($PageTitle) {
            $dirName = ($PageTitle -replace '[\\/:*?<>|"]','-') -replace '\s+','-'
            $checkoutDir = Join-Path $spaceDir $dirName
        } else {
            $checkoutDir = $spaceDir
        }
        if (-not (Test-Path $checkoutDir)) {
            Write-Error "Checkout folder not found: $checkoutDir"
            exit 1
        }
        # Load manifest for original titles and IDs
        $manifestPath = Join-Path $checkoutDir ".pages.json"
        $manifest = @()
        if (Test-Path $manifestPath) {
            $json = Get-Content $manifestPath -Raw
            $parsed = $json | ConvertFrom-Json
            if ($parsed -is [System.Array]) { $manifest = $parsed } else { $manifest = @($parsed) }
        }
        # Build lookup: relative path -> manifest entry
        $lookup = @{}
        foreach ($m in $manifest) { $lookup[$m.file] = $m }

        # Build folder-to-pageId lookup for parent resolution during checkin.
        # A page at "X.md" (or "dir/X.md") owns children in subfolder "X/" (or "dir/X/").
        $folderToPageId = @{}
        foreach ($m in $manifest) {
            $base = [System.IO.Path]::GetFileNameWithoutExtension($m.file)
            $dir  = [System.IO.Path]::GetDirectoryName($m.file) -replace '\\','/'
            $folderPath = if ($dir) { "$dir/$base" } else { $base }
            $folderToPageId[$folderPath] = $m.id
        }

        # Whitelist already loaded from per-space config
        if ($whitelist.Count -gt 0) {
            Write-Host "   Whitelist loaded: $($whitelist.Count) page(s) allowed" -ForegroundColor DarkGray
        } else {
            Write-Host "   No checkinWhitelist in space config -- all pages will be checked in" -ForegroundColor DarkGray
        }

        $checkoutBase = (Resolve-Path $checkoutDir).Path.TrimEnd('\', '/')
        $files = Get-ChildItem -Path $checkoutDir -Filter *.md -Recurse
        if ($files.Count -eq 0) {
            Write-Warning "No .md files found in $checkoutDir"
            exit 0
        }
        Write-Host "`nChecking in $($files.Count) page(s) from: $checkoutDir" -ForegroundColor Cyan
        Write-Host ("-" * 70)
        $ok = 0; $fail = 0
        $skip = 0
        foreach ($f in $files) {
            # Compute relative path from checkout root (forward-slash normalised)
            $relPath = $f.FullName.Substring($checkoutBase.Length + 1) -replace '\\','/'
            $entry = $lookup[$relPath]
            if ($entry) {
                $title = $entry.title
                $pageId = $entry.id
                # Skip unchanged pages by comparing file hash
                if ($entry.hash) {
                    $currentHash = (Get-FileHash -Path $f.FullName -Algorithm SHA256).Hash
                    if ($currentHash -eq $entry.hash) {
                        Write-Host "   Skipping  '$title' (unchanged)" -ForegroundColor DarkGray
                        $skip++
                        continue
                    }
                }
            } else {
                # Fallback: derive title from filename
                $title = [System.IO.Path]::GetFileNameWithoutExtension($f.Name)
                $title = $title -replace '-', ' '
                $title = ($title -replace '\s+', ' ').Trim()
                $pageId = $null
            }

            # Whitelist applies to ALL files, not just manifest entries
            if ($whitelist.Count -gt 0 -and $title -notin $whitelist) {
                Write-Host "   Skipping  '$title' (not in whitelist)" -ForegroundColor DarkGray
                $skip++
                continue
            }

            # Determine ancestor page ID (preserves Confluence parent-child hierarchy)
            $ancestorId = ""
            if ($entry -and $entry.PSObject.Properties['parentId'] -and $entry.parentId) {
                $ancestorId = $entry.parentId
            } else {
                # Derive parent from subfolder structure
                $parentFolder = [System.IO.Path]::GetDirectoryName($relPath) -replace '\\','/'
                if ($parentFolder -and $folderToPageId.ContainsKey($parentFolder)) {
                    $ancestorId = $folderToPageId[$parentFolder]
                }
            }

            Write-Host "   Publishing '$title' ..." -ForegroundColor White -NoNewline
            try {
                $md = Get-Content $f.FullName -Raw -Encoding UTF8
                $html = Convert-MarkdownToConfluence -Markdown $md
                $newHash = (Get-FileHash -Path $f.FullName -Algorithm SHA256).Hash
                $updatedPage = $null
                if ($pageId) {
                    # We know the page ID -- fetch current version and update
                    $current = Get-PageContent -PageId $pageId
                    if ($current) {
                        $updatedPage = Update-Page -PageId $pageId -Title $title -Content $html -Ver $current.version.number
                    } else {
                        Write-Warning " Page ID $pageId no longer exists, searching by title..."
                        $existing = Find-Page -Title $title
                        if ($existing) {
                            $updatedPage = Update-Page -PageId $existing.id -Title $title -Content $html -Ver $existing.version.number
                        } else {
                            $updatedPage = New-Page -Title $title -Content $html -AncestorId $ancestorId
                        }
                    }
                } else {
                    $existing = Find-Page -Title $title
                    if ($existing) {
                        $updatedPage = Update-Page -PageId $existing.id -Title $title -Content $html -Ver $existing.version.number
                    } else {
                        $updatedPage = New-Page -Title $title -Content $html -AncestorId $ancestorId
                    }
                }
                # Update manifest entry with new hash and version
                if ($entry) {
                    $entry.hash = $newHash
                    if ($updatedPage) {
                        $entry.version = $updatedPage.version.number
                    }
                }
                $ok++
            } catch {
                Write-Host " FAILED: $($_.Exception.Message)" -ForegroundColor Red
                $fail++
            }
        }
        Write-Host ("-" * 70)
        Write-Host "[OK] Checked in $ok page(s), $skip skipped (not whitelisted/unchanged), $fail failure(s)`n" -ForegroundColor Green
        
        # Save updated manifest with new hashes and versions
        if ($ok -gt 0) {
            $manifest | ConvertTo-Json -Depth 5 | Out-File -FilePath $manifestPath -Encoding UTF8
            Write-Host "   Manifest updated: .pages.json" -ForegroundColor DarkGray
        }
    }
    "publish" {
        if (-not $MarkdownFile) { Write-Error "Provide -MarkdownFile"; exit 1 }
        if (-not (Test-Path $MarkdownFile)) { Write-Error "Not found: $MarkdownFile"; exit 1 }
        if (-not $PageTitle) {
            $PageTitle = [System.IO.Path]::GetFileNameWithoutExtension($MarkdownFile)
            $PageTitle = $PageTitle -replace '[-_]', ' '
            $PageTitle = (Get-Culture).TextInfo.ToTitleCase($PageTitle.ToLower())
        }
        Write-Host "`nPublishing '$PageTitle' to $spaceKey..." -ForegroundColor Cyan
        $md = Get-Content $MarkdownFile -Raw -Encoding UTF8
        $html = Convert-MarkdownToConfluence -Markdown $md
        $existing = Find-Page -Title $PageTitle
        if ($existing) {
            Write-Host "   Exists (ID $($existing.id) v$($existing.version.number)), updating..." -ForegroundColor Yellow
            Update-Page -PageId $existing.id -Title $PageTitle -Content $html -Ver $existing.version.number
        } else {
            Write-Host "   Creating new page..." -ForegroundColor Yellow
            New-Page -Title $PageTitle -Content $html
        }
    }
}
