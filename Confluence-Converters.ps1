# Shared Confluence ↔ Markdown conversion functions.
# Dot-sourced by Publish-Confluence.ps1 and Diff-Confluence.ps1.

# -- Markdown -> Confluence Storage Format -------------------------------------
function Convert-MarkdownToConfluence {
    param([string]$Markdown)
    $lines = $Markdown -split "`n"
    $html = [System.Text.StringBuilder]::new()
    $inCode = $false; $codeLang = ""; $codeBuf = [System.Text.StringBuilder]::new()
    $inTable = $false; $thDone = $false
    $inOl = $false
    $listDepth = 0   # current nesting depth (0 = no list open)
    $inMacro = $false  # raw Confluence macro passthrough

    foreach ($rawLine in $lines) {
        $line = $rawLine.TrimEnd("`r")

        # Raw Confluence macro passthrough — lines that are already ac: storage XML
        if ($inMacro) {
            [void]$html.AppendLine($line)
            if ($line -match '</ac:structured-macro>') { $inMacro = $false }
            continue
        }
        if ($line -match '^<ac:structured-macro') {
            while ($listDepth -gt 0) { [void]$html.AppendLine("</ul>"); $listDepth-- }
            if ($inOl) { [void]$html.AppendLine("</ol>"); $inOl = $false }
            [void]$html.AppendLine($line)
            # Self-closing (ends with />) or already has closing tag → stay out of macro mode
            if (-not ($line -match '(</ac:structured-macro>|/>\s*$)')) { $inMacro = $true }
            continue
        }

        # Code fences
        if ($line -match '^```(\w*)') {
            if ($inCode) {
                $esc = [System.Security.SecurityElement]::Escape($codeBuf.ToString().TrimEnd())
                if ($codeLang) {
                    [void]$html.AppendLine("<ac:structured-macro ac:name=`"code`"><ac:parameter ac:name=`"language`">$codeLang</ac:parameter><ac:plain-text-body><![CDATA[$esc]]></ac:plain-text-body></ac:structured-macro>")
                } else {
                    [void]$html.AppendLine("<ac:structured-macro ac:name=`"code`"><ac:plain-text-body><![CDATA[$esc]]></ac:plain-text-body></ac:structured-macro>")
                }
                $inCode = $false; $codeBuf = [System.Text.StringBuilder]::new()
            } else {
                while ($listDepth -gt 0) { [void]$html.AppendLine("</ul>"); $listDepth-- }
                $inCode = $true; $codeLang = $Matches[1]
            }
            continue
        }
        if ($inCode) { [void]$codeBuf.AppendLine($line); continue }

        # Tables
        if ($line -match '^\|') {
            while ($listDepth -gt 0) { [void]$html.AppendLine("</ul>"); $listDepth-- }
            if ($line -match '^\|[\s\-\|:]+$') { $thDone = $true; continue }
            if (-not $inTable) { [void]$html.AppendLine("<table><tbody>"); $inTable = $true; $thDone = $false }
            $cells = ($line.Trim('|') -split '\|') | ForEach-Object { $_.Trim() }
            $tag = if (-not $thDone) { "th" } else { "td" }
            [void]$html.AppendLine("<tr>" + (($cells | ForEach-Object { "<$tag>$(Convert-Inline $_)</$tag>" }) -join "") + "</tr>")
            continue
        } elseif ($inTable) { [void]$html.AppendLine("</tbody></table>"); $inTable = $false; $thDone = $false }

        # HR
        if ($line -match '^-{3,}$') {
            while ($listDepth -gt 0) { [void]$html.AppendLine("</ul>"); $listDepth-- }
            [void]$html.AppendLine("<hr/>"); continue
        }

        # Headers
        if ($line -match '^(#{1,6})\s+(.+)$') {
            while ($listDepth -gt 0) { [void]$html.AppendLine("</ul>"); $listDepth-- }
            $lvl = $Matches[1].Length; [void]$html.AppendLine("<h$lvl>$(Convert-Inline $Matches[2])</h$lvl>"); continue
        }

        # Blockquote
        if ($line -match '^>\s*(.+)$') {
            while ($listDepth -gt 0) { [void]$html.AppendLine("</ul>"); $listDepth-- }
            [void]$html.AppendLine("<blockquote><p>$(Convert-Inline $Matches[1])</p></blockquote>"); continue
        }

        # UL - depth-aware nested lists based on leading spaces (2 spaces = 1 level)
        if ($line -match '^(\s*)[-*]\s+(.+)$') {
            $targetDepth = [Math]::Floor($Matches[1].Length / 2) + 1
            while ($listDepth -lt $targetDepth) { [void]$html.AppendLine("<ul>"); $listDepth++ }
            while ($listDepth -gt $targetDepth) { [void]$html.AppendLine("</ul>"); $listDepth-- }
            [void]$html.AppendLine("<li>$(Convert-Inline $Matches[2])</li>")
            continue
        }

        # OL - merge consecutive items into one <ol> (no nesting support needed)
        if ($line -match '^(\s*)\d+\.\s+(.+)$') {
            while ($listDepth -gt 0) { [void]$html.AppendLine("</ul>"); $listDepth-- }
            if (-not $inOl) { [void]$html.AppendLine("<ol>"); $inOl = $true }
            [void]$html.AppendLine("<li>$(Convert-Inline $Matches[2])</li>")
            continue
        }

        # Close open lists on non-list lines
        while ($listDepth -gt 0) { [void]$html.AppendLine("</ul>"); $listDepth-- }
        if ($inOl) { [void]$html.AppendLine("</ol>"); $inOl = $false }

        # Blank
        if ([string]::IsNullOrWhiteSpace($line)) { continue }

        # Paragraph
        [void]$html.AppendLine("<p>$(Convert-Inline $line)</p>")
    }
    while ($listDepth -gt 0) { [void]$html.AppendLine("</ul>"); $listDepth-- }
    if ($inOl) { [void]$html.AppendLine("</ol>") }
    if ($inTable) { [void]$html.AppendLine("</tbody></table>") }
    return $html.ToString()
}

function Convert-Inline {
    param([string]$t)

    # Extract images first to protect them from HTML escaping
    $imgStore = [System.Collections.ArrayList]::new()
    $t = [regex]::Replace($t, '!\[([^\]]*)\]\((https?://[^\)]+)\)', {
        param($m)
        $i = $imgStore.Add("<ac:image ac:alt=`"$($m.Groups[1].Value)`"><ri:url ri:value=`"$($m.Groups[2].Value)`"/></ac:image>")
        "##IMG${i}##"
    })
    $t = [regex]::Replace($t, '!\[([^\]]*)\]\(([^\)]+)\)', {
        param($m)
        $i = $imgStore.Add("<ac:image ac:alt=`"$($m.Groups[1].Value)`"><ri:attachment ri:filename=`"$($m.Groups[2].Value)`"/></ac:image>")
        "##IMG${i}##"
    })

    # HTML-escape special characters first (before adding HTML tags)
    $t = $t -replace '&','&amp;' -replace '<','&lt;' -replace '>','&gt;'
    # Bold, italic, code, links
    $t = [regex]::Replace($t, '\*\*(.+?)\*\*', '<strong>$1</strong>')
    $t = [regex]::Replace($t, '\*(.+?)\*', '<em>$1</em>')
    $t = [regex]::Replace($t, '`(.+?)`', '<code>$1</code>')
    $t = [regex]::Replace($t, '\[([^\]]+)\]\(([^\)]+)\)', '<a href="$2">$1</a>')

    # Restore image placeholders
    for ($i = 0; $i -lt $imgStore.Count; $i++) {
        $t = $t.Replace("##IMG${i}##", $imgStore[$i])
    }
    return $t
}

# -- Confluence Storage -> Markdown --------------------------------------------
function Convert-Lists {
    param([string]$Html)
    $result = [System.Text.StringBuilder]::new()
    $depth  = 0
    $pos    = 0
    $pattern = [regex]'<(/?)([uUoO][lL]|[lL][iI])([^>]*)>'
    foreach ($match in $pattern.Matches($Html)) {
        if ($match.Index -gt $pos) {
            [void]$result.Append($Html.Substring($pos, $match.Index - $pos))
        }
        $pos     = $match.Index + $match.Length
        $closing = $match.Groups[1].Value -eq '/'
        $tag     = $match.Groups[2].Value.ToLower()
        if ($tag -eq 'ul' -or $tag -eq 'ol') {
            if ($closing) { $depth = [Math]::Max(0, $depth - 1) } else { $depth++ }
        } elseif ($tag -eq 'li' -and -not $closing) {
            $indent = '  ' * [Math]::Max(0, $depth - 1)
            [void]$result.Append("`n$indent- ")
        }
    }
    if ($pos -lt $Html.Length) { [void]$result.Append($Html.Substring($pos)) }
    return $result.ToString()
}

function Convert-ConfluenceToMarkdown {
    param([string]$Html)
    $md = $Html

    # Normalize: remove non-breaking spaces, zero-width chars
    # Fix double-encoding: UTF-8 bytes C2 A0 misread as Latin-1 produce Â (U+00C2) + NBSP
    $md = $md -replace "\u00C2\u00A0", ' '
    $md = $md -replace [char]0x00A0, ' '
    $md = $md -replace [char]0xFEFF, ''
    $md = $md -replace '&nbsp;', ' '
    # Fix common multi-byte mojibake (em-dash, en-dash, ellipsis, quotes)
    $md = $md -replace '\u00E2\u0080\u0094', [char]0x2014   # em-dash
    $md = $md -replace '\u00E2\u0080\u0093', [char]0x2013   # en-dash
    $md = $md -replace '\u00E2\u0080\u00A6', [char]0x2026   # ellipsis
    $md = $md -replace '\u00E2\u0080\u0099', [char]0x2019   # right single quote
    $md = $md -replace '\u00E2\u0080\u009C', [char]0x201C   # left double quote
    $md = $md -replace '\u00E2\u0080\u009D', [char]0x201D   # right double quote

    # Remove <span> wrappers (Confluence adds style spans everywhere)
    $md = [regex]::Replace($md, '<span[^>]*>(.*?)</span>', '$1', [System.Text.RegularExpressions.RegexOptions]::Singleline)

    # Code blocks (before stripping other tags)
    $md = [regex]::Replace($md, '<ac:structured-macro[^>]*ac:name="code"[^>]*>.*?<ac:parameter[^>]*ac:name="language">(\w+)</ac:parameter>.*?<!\[CDATA\[(.*?)\]\]>.*?</ac:structured-macro>', "`n`````$1`n`$2`n`````n", [System.Text.RegularExpressions.RegexOptions]::Singleline)
    $md = [regex]::Replace($md, '<ac:structured-macro[^>]*ac:name="code"[^>]*>.*?<!\[CDATA\[(.*?)\]\]>.*?</ac:structured-macro>', "`n`````n`$1`n`````n", [System.Text.RegularExpressions.RegexOptions]::Singleline)

    # Images - convert before macro stripping (external URL)
    $md = [regex]::Replace($md, '<ac:image[^>]*ac:alt="([^"]*)"[^>]*>\s*<ri:url\s+ri:value="([^"]+)"\s*/>\s*</ac:image>', '![$1]($2)', [System.Text.RegularExpressions.RegexOptions]::Singleline)
    $md = [regex]::Replace($md, '<ac:image[^>]*>\s*<ri:url\s+ri:value="([^"]+)"\s*/>\s*</ac:image>', '![]($1)', [System.Text.RegularExpressions.RegexOptions]::Singleline)
    # Images - attachment
    $md = [regex]::Replace($md, '<ac:image[^>]*ac:alt="([^"]*)"[^>]*>\s*<ri:attachment\s+ri:filename="([^"]+)"\s*/>\s*</ac:image>', '![$1]($2)', [System.Text.RegularExpressions.RegexOptions]::Singleline)
    $md = [regex]::Replace($md, '<ac:image[^>]*>\s*<ri:attachment\s+ri:filename="([^"]+)"\s*/>\s*</ac:image>', '![$1]($1)', [System.Text.RegularExpressions.RegexOptions]::Singleline)

    # Preserve non-code macros as raw HTML — stash with placeholders so subsequent
    # tag-stripping steps don't destroy them, then restore at the end.
    # Handles both self-closing form (<ac:structured-macro ... />) and open/close pair.
    $macroStore = [System.Collections.Generic.List[string]]::new()
    $md = [regex]::Replace($md, '<ac:structured-macro(?:[^>]*?/>|[^>]*>.*?</ac:structured-macro>)', {
        param($m)
        $idx = $macroStore.Count
        $macroStore.Add($m.Value) | Out-Null
        "`n##MACRO${idx}##`n"
    }, [System.Text.RegularExpressions.RegexOptions]::Singleline)
    # Remove loose ac:/ri: tags that are NOT part of a macro (e.g. ac:link, ri:page)
    $md = [regex]::Replace($md, '<ac:[^>]+/?>', '')
    $md = [regex]::Replace($md, '</ac:[^>]+>', '')
    $md = [regex]::Replace($md, '<ri:[^>]+/?>', '')
    $md = [regex]::Replace($md, '</ri:[^>]+>', '')

    # Headers
    for ($i = 6; $i -ge 1; $i--) {
        $md = [regex]::Replace($md, "<h$i[^>]*>(.*?)</h$i>", "`n$('#' * $i) `$1`n")
    }

    # Bold, italic, code
    $md = [regex]::Replace($md, '<strong>(.*?)</strong>', '**$1**')
    $md = [regex]::Replace($md, '<b>(.*?)</b>', '**$1**')
    $md = [regex]::Replace($md, '<em>(.*?)</em>', '*$1*')
    $md = [regex]::Replace($md, '<i>(.*?)</i>', '*$1*')
    $md = [regex]::Replace($md, '<code>(.*?)</code>', '`$1`')

    # Links
    $md = [regex]::Replace($md, '<a[^>]+href="([^"]+)"[^>]*>(.*?)</a>', '[$2]($1)')

    # Lists - convert nested <ul>/<ol>/<li> to properly indented markdown
    $md = Convert-Lists -Html $md

    # Paragraphs and breaks - add blank line after each paragraph
    $md = [regex]::Replace($md, '<p[^>]*>(.*?)</p>', "`$1`n`n", [System.Text.RegularExpressions.RegexOptions]::Singleline)
    $md = [regex]::Replace($md, '<br\s*/?>', "`n")
    $md = [regex]::Replace($md, '<hr\s*/?>', "`n---`n")

    # Blockquotes
    $md = [regex]::Replace($md, '<blockquote[^>]*>(.*?)</blockquote>', '> $1', [System.Text.RegularExpressions.RegexOptions]::Singleline)

    # Tables
    $md = [regex]::Replace($md, '<colgroup>.*?</colgroup>', '', [System.Text.RegularExpressions.RegexOptions]::Singleline)
    $md = [regex]::Replace($md, '<table[^>]*>', "`n")
    $md = [regex]::Replace($md, '</table>', "`n")
    $md = [regex]::Replace($md, '</?tbody[^>]*>', '')
    $md = [regex]::Replace($md, '</?thead[^>]*>', '')
    $md = [regex]::Replace($md, '<tr[^>]*>\s*', '| ')
    $md = [regex]::Replace($md, '\s*</tr>', ' |')
    $md = [regex]::Replace($md, '<t[hd][^>]*>(.*?)</t[hd]>', '$1 | ')

    # Strip any remaining HTML tags
    $md = [regex]::Replace($md, '<[^>]+>', '')

    # Decode HTML entities (after all tags are gone)
    $md = $md -replace '&amp;','&' -replace '&lt;','<' -replace '&gt;','>' -replace '&quot;','"' -replace '&#39;',"'" -replace '&nbsp;',' '

    # Clean up whitespace: collapse multiple blank lines
    $md = [regex]::Replace($md, '(\r?\n){3,}', "`n`n")

    # Clean up list items: remove leading/trailing whitespace on dash lines
    $md = [regex]::Replace($md, '(?m)^-\s+\s*', '- ')

    # Restore preserved macro HTML blocks
    for ($i = 0; $i -lt $macroStore.Count; $i++) {
        $md = $md.Replace("##MACRO${i}##", $macroStore[$i])
    }

    return $md.Trim()
}
