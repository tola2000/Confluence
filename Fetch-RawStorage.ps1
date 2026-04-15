param([string]$PageTitle, [string]$SpaceKey, [string]$OutFile)
$cfg  = Get-Content "$PSScriptRoot\config.json" | ConvertFrom-Json
$spc  = Get-Content "$PSScriptRoot\..\$($SpaceKey.ToLower())\config.json" | ConvertFrom-Json
$base = $cfg.confluenceBaseUrl.TrimEnd('/')
$tok  = $cfg.personalAccessToken
$hdrs = @{ Authorization = "Bearer $tok"; Accept = "application/json" }
$enc  = [Uri]::EscapeDataString($PageTitle)
$url  = "$base/rest/api/content?title=$enc&spaceKey=$($spc.spaceKey)&expand=body.storage&limit=1"
$r    = Invoke-WebRequest -Uri $url -Headers $hdrs -UseBasicParsing
$data = ($r.Content | ConvertFrom-Json).results[0].body.storage.value
$data | Out-File -FilePath $OutFile -Encoding UTF8
Write-Host "Saved: $OutFile"
