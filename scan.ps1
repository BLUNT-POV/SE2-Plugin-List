# Finds Space Engineers 2 plugins on GitHub and writes the list (plugins.json, README.md, list.html).
# Reads public pages only. It never downloads or runs a plugin. Needs a GitHub sign-in in GITHUB_TOKEN.
# On the list = the game's plugin marker is in the code AND there is a download: on the releases page, or else a ready plugin file in the project's own folders.
# Left out: plugins whose readme gives Pulsar as the only way to install (user, 2026-12-25).
# settings.json names the few plugins whose code is not on their page (codeNotOnPage), and catalogs: one project with many plugins.
$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$here = $PSScriptRoot
if (-not $env:GITHUB_TOKEN) { Write-Output 'No GITHUB_TOKEN, stopping.'; exit 1 }
$head = @{ Authorization = "Bearer $($env:GITHUB_TOKEN)"; Accept = 'application/vnd.github+json' }
$utf8 = New-Object Text.UTF8Encoding $false
$settings = [IO.File]::ReadAllText((Join-Path $here 'settings.json')) | ConvertFrom-Json

# One request, tried up to 4 times. 404 / 409 (missing, empty project) gives $null.
function Invoke-GitHub($path, $body) {
    for ($try = 1; ; $try++) {
        try {
            if ($body) { return Invoke-RestMethod "https://api.github.com/$path" -Method Post -Headers $head -UserAgent 'se2-plugin-list' -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) }
            return Invoke-RestMethod "https://api.github.com/$path" -Headers $head -UserAgent 'se2-plugin-list'
        } catch {
            $code = 0; if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode }
            if ($code -eq 404 -or $code -eq 409) { return $null }
            if ($try -ge 4) { throw }
            if ($code -eq 403 -or $code -eq 429) { Start-Sleep -Seconds 65 } else { Start-Sleep -Seconds (3 * $try) }
        }
    }
}

$old = @{}; $oldCatalog = @{}
$catalogs = @($settings.catalogs.PSObject.Properties.Name)
$json = Join-Path $here 'plugins.json'
if (Test-Path $json) { foreach ($p in ([IO.File]::ReadAllText($json) | ConvertFrom-Json).plugins) {
    if ($catalogs -contains $p.project) { $oldCatalog[$p.project] = @($oldCatalog[$p.project] | Where-Object { $_ }) + $p } else { $old[$p.project] = $p }
} }

# 1. Search wide.
$queries = @(
    '"space engineers 2" in:name,description,readme'
    'SpaceEngineers2 in:name,description'
    'SE2 plugin in:name,description created:>2025-01-01'
    'SE2 in:name language:C# created:>2025-01-01'
    'SE2Prototypes in:name,description,readme'
    'topic:space-engineers-2'
    'topic:se2-plugin'
    'topic:se2 created:>2025-01-01'
)
# Other SE2 projects by authors who are already on the list.
$authors = @($old.Values | ForEach-Object { $_.author } | Sort-Object -Unique)
for ($at = 0; $at -lt $authors.Count; $at += 6) { $queries += 'SE2 in:name ' + (($authors[$at..([Math]::Min($at + 5, $authors.Count - 1))] | ForEach-Object { "user:$_" }) -join ' ') }
$found = @{}
foreach ($q in $queries) {
    $new = 0; $total = 0
    for ($page = 1; $page -le 10; $page++) {
        $r = Invoke-GitHub "search/repositories?per_page=100&page=$page&q=$([uri]::EscapeDataString($q))"
        $total = $r.total_count
        foreach ($i in $r.items) {
            if ($i.private -or $i.fork -or $i.archived -or $found.ContainsKey($i.full_name)) { continue }
            $found[$i.full_name] = $i; $new++
        }
        Start-Sleep -Milliseconds 2200
        if ($page * 100 -ge $total) { break }
    }
    Write-Output "search: $q -> $total found, $new new"
}
if ($found.Count -lt 50) { Write-Output "Only $($found.Count) projects found, something is wrong. Old list kept."; exit 1 }

# Projects on the last list are always checked again, also when the search misses them today.
$noCode = @{}; foreach ($p in $settings.codeNotOnPage.PSObject.Properties) { $noCode[$p.Name] = $p.Value }
foreach ($repo in (@($old.Keys) + @($noCode.Keys) + $catalogs | Sort-Object -Unique)) {
    if ($found.ContainsKey($repo)) { continue }
    $i = Invoke-GitHub "repos/$repo"
    if ($i -and -not $i.private -and -not $i.archived) { $found[$i.full_name] = $i }
}

# Which projects have releases at all, 50 per request. The others need no look at their releases page.
$hasReleases = @{}
$names = @($found.Keys | Sort-Object)
for ($at = 0; $at -lt $names.Count; $at += 50) {
    $n = 0; $part = $names[$at..([Math]::Min($at + 49, $names.Count - 1))]
    $q = ($part | ForEach-Object { $o, $r = $_ -split '/', 2; "r$n`:repository(owner:""$o"",name:""$r""){releases{totalCount}}"; $n++ }) -join ' '
    $r = Invoke-GitHub 'graphql' (ConvertTo-Json @{ query = "query{$q}" } -Compress)
    # No answer for a project (moved, for example) = look at its releases page anyway.
    for ($n = 0; $n -lt $part.Count; $n++) { $c = $r.data."r$n"; $hasReleases[$part[$n]] = (-not $c) -or $c.releases.totalCount -gt 0 }
}
$trees = @{}
function Get-Tree($repo) {
    if (-not $trees.ContainsKey($repo)) { $trees[$repo] = Invoke-GitHub "repos/$repo/git/trees/HEAD?recursive=1" }
    return $trees[$repo]
}

# A ready plugin file in the project's own folders. It must carry the name of the project or of one of its code projects;
# of several, the best folder wins (dist, Deploy, Release, other, Debug), then the highest version in the path.
function Get-ProjectFiles($i) {
    $repo = $i.full_name; $tree = Get-Tree $repo
    if (-not $tree) { return @() }
    $plain = { param($x) ($x.ToLowerInvariant() -replace '[^a-z0-9]', '') }
    $own = @(@($i.name) + @($tree.tree | Where-Object { $_.path -match '\.csproj$' } | ForEach-Object { [IO.Path]::GetFileNameWithoutExtension($_.path) }) | ForEach-Object { & $plain $_ } | Where-Object { $_.Length -ge 6 } | Sort-Object -Unique)
    $ready = foreach ($b in $tree.tree) {
        if ($b.type -ne 'blob' -or $b.path -notmatch '\.(zip|dll|7z|rar)$' -or $b.path -match '(^|/)(obj|ref|refs|lib|libs|packages|third_party|node_modules|pulsar)/') { continue }
        $file = $b.path -replace '^.*/', ''
        if ($file -match '^(0Harmony|Keen\.|VRage|System\.|Microsoft\.|Avalonia)' -or ($noCode[$repo] -and $file -notmatch $noCode[$repo])) { continue }
        $stem = & $plain ($file -replace '\.\w+$', '' -replace '[-_ ]?v?\d+(\.\d+)+.*$', '')
        if ($stem.Length -lt 6 -or -not ($own | Where-Object { $_.Contains($stem) -or $stem.Contains($_) })) { continue }
        $rank = switch -Regex ($b.path) { '(^|/)dist/' { 0; break } '/deploy/' { 1; break } '(^|/)release/' { 2; break } '/debug/' { 4; break } default { 3 } }
        $number = [version]'0.0'; if ($b.path -match '\d+(\.\d+){1,3}') { $number = [version]$matches[0] }
        [pscustomobject]@{ path = $b.path; file = $file; size = $b.size; rank = $rank; zip = [int]($file -notmatch '\.dll$'); number = $number }
    }
    $best = $ready | Sort-Object rank, @{ e = 'zip'; Descending = $true }, @{ e = 'number'; Descending = $true }, path | Select-Object -First 1
    if (-not $best) { return @() }
    $enc = { param($x) (($x -split '/' | ForEach-Object { [uri]::EscapeDataString($_) }) -join '/') }
    $last = @(Invoke-GitHub "repos/$repo/commits?per_page=1&path=$([uri]::EscapeDataString($best.path))")[0]
    $folder = ''; if ($best.path -match '^(.*)/') { $folder = $matches[1] }
    $url = $i.html_url; if ($folder) { $url = "$($i.html_url)/tree/$(& $enc $i.default_branch)/$(& $enc $folder)" }
    $files = @([pscustomobject]@{ name = $best.file; url = "$($i.html_url)/raw/$(& $enc $i.default_branch)/$(& $enc $best.path)"; size = $best.size })
    return @([pscustomobject]@{ version = 'in project files'; date = ([datetime]$last.commit.committer.date).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); url = $url; files = $files })
}

# 2. The game's plugin marker: a class marked IPlugin, in code that uses the Space Engineers 2 (Keen) libraries.
function Test-PluginCode($repo) {
    $tree = Get-Tree $repo
    if (-not $tree) { return $false }
    $cs = @($tree.tree | Where-Object { $_.type -eq 'blob' -and $_.path -match '\.cs$' -and $_.path -notmatch '(^|/)(bin|obj)/' } | ForEach-Object { $_.path })
    $cs = @($cs | Where-Object { $_ -match 'plugin|main|entry' }) + @($cs | Where-Object { $_ -notmatch 'plugin|main|entry' })
    $owner, $name = $repo -split '/', 2
    $marker = $false; $keen = $false
    for ($at = 0; $at -lt $cs.Count -and $at -lt 1000; $at += 40) {
        $n = 0
        $parts = foreach ($p in $cs[$at..([Math]::Min($at + 39, $cs.Count - 1))]) { "f$n`:object(expression:$(ConvertTo-Json "HEAD:$p" -Compress)){...on Blob{text}}"; $n++ }
        $gql = "query{repository(owner:""$owner"",name:""$name""){$($parts -join ' ')}}"
        $r = Invoke-GitHub 'graphql' (ConvertTo-Json @{ query = $gql } -Compress)
        if (-not $r.data.repository) { throw "code of $repo could not be read" }
        foreach ($f in $r.data.repository.PSObject.Properties) {
            $text = $f.Value.text; if (-not $text) { continue }
            $text = [regex]::Replace($text, '//[^\n]*|/\*[\s\S]*?\*/', '')
            if (-not $keen -and $text -match '\bKeen\.(VRage|Game2)\b') { $keen = $true }
            if (-not $marker -and $text -match 'class\s+\w+[^{;]*:\s*[^{;]*\bIPlugin\b') { $marker = $true }
        }
        if ($marker -and $keen) { return $true }
    }
    return $false
}

# 3. The first real paragraph of the readme. Junk (version numbers, install steps, rows of links) is passed over.
function Get-Readme($repo) {
    $r = Invoke-GitHub "repos/$repo/readme"
    if (-not $r -or -not $r.content) { return '' }
    return [Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(($r.content -replace '\s', ''))).TrimStart([char]0xFEFF) -replace "`r", ''
}
# The readme tells how to install with Pulsar and names no other way to start the plugin.
function Test-OnlyPulsar($t) {
    if ($t -match '(?i)-plugins:|launch\.cmd|without (pulsar|the plugin loader)|pulsar is optional|prototype hub') { return $false }
    return $t -match '(?im)requires?\b[^\n]{0,25}\bpulsar\b|^#+[^\n]*install[^\n]*\bpulsar\b|^\s*([-*]|\d+[.)])\s[^\n]*\b(install|enable|tick|copy|place|extract|put|launch|start|open)\b[^\n]*\bpulsar\b'
}
function Get-ReadmeText($t) {
    $t = [regex]::Replace($t, '<!--[\s\S]*?-->|```[\s\S]*?```', '')
    $headings = 0
    foreach ($b in [regex]::Split($t, '\n\s*\n')) {
        $b = $b.Trim()
        while ($b -match '^#{1,6}\s[^\n]*') { $headings++; $b = $b.Substring($matches[0].Length).Trim() }
        if ($headings -gt 3) { break }
        if (-not $b -or $b -match '^([-*+]\s|\d+[.)]\s|\||---|===|___|>\s*\[!)' -or $b -match '\n(===|---)') { continue }
        $b = [regex]::Replace($b, '!\[[^\]]*\]\([^)]*\)', '')
        $b = [regex]::Replace($b, '<[^>]+>', '')
        $noLinks = [regex]::Replace($b, '\[+[^\]]*\]+\([^)]*\)', '')
        $b = [regex]::Replace($b, '\[([^\]]*)\]\([^)]*\)', '$1') -replace '[*`>]', '' -replace '\s+', ' '
        $b = $b.Trim()
        if ($b.Length -lt 25 -or ($noLinks -replace '\W', '').Length -lt 20) { continue }
        if ($b -match '^(current\s+|latest\s+)?(v|version|release|status)?[:\s]*v?\d+\.\d+' -or $b -match '^(download|extract|install|unzip|requires|required|built (for|against)|tested|language|by |author)' -or $b -match '-plugins:|not part of the game|own risk|only run it if') { continue }
        return (Limit-Text $b) -replace ':$', '.'
    }
    return ''
}
function Limit-Text($s) {
    if ($s.Length -le 300) { return $s }
    $s = $s.Substring(0, 297)
    $end = [Math]::Max($s.LastIndexOf('. '), [Math]::Max($s.LastIndexOf('! '), $s.LastIndexOf('? ')))
    if ($end -gt 80) { return $s.Substring(0, $end + 1) }
    return $s.Substring(0, $s.LastIndexOf(' ')) + '...'
}

# The versions that have a download, newest first.
function Get-Versions($repo) {
    $list = foreach ($x in (Invoke-GitHub "repos/$repo/releases?per_page=100")) {
        if (-not $x -or $x.draft -or $x.body -match $optOutWord) { continue }
        $files = @($x.assets | Where-Object { $_.name -match '\.(zip|dll|7z|rar)$' -and (-not $noCode[$repo] -or $_.name -match $noCode[$repo]) } | ForEach-Object { [pscustomobject]@{ name = $_.name; url = $_.browser_download_url; size = $_.size } })
        if ($files.Count) { [pscustomobject]@{ version = $x.tag_name; date = ([datetime]$x.published_at).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); url = $x.html_url; files = $files } }
    }
    return @($list | Sort-Object date -Descending)
}

# A catalog: one release with many plugins and a catalog.json that names them. One entry per plugin that has its file there.
function Get-CatalogPlugins($i) {
    foreach ($x in (Invoke-GitHub "repos/$($i.full_name)/releases?per_page=100")) {
        if (-not $x -or $x.draft -or $x.body -match $optOutWord) { continue }
        $index = $x.assets | Where-Object { $_.name -eq 'catalog.json' } | Select-Object -First 1
        if (-not $index) { continue }
        for ($try = 1; ; $try++) {
            try { $raw = (Invoke-WebRequest $index.browser_download_url -UserAgent 'se2-plugin-list' -UseBasicParsing).Content; break } catch { if ($try -ge 4) { throw }; Start-Sleep -Seconds (3 * $try) }
        }
        if ($raw -is [byte[]]) { $raw = [Text.Encoding]::UTF8.GetString($raw) }
        foreach ($c in ($raw.TrimStart([char]0xFEFF) | ConvertFrom-Json).plugins) {
            $m = $c.manifest
            $file = $x.assets | Where-Object { $_.name -eq $c.package.asset } | Select-Object -First 1
            if (-not $file -or -not $m.name -or -not $c.scan.entryType -or $m.description -match $dead) { continue }
            $files = @([pscustomobject]@{ name = $file.name; url = $file.browser_download_url; size = $file.size })
            $version = [pscustomobject]@{ version = $m.version; date = ([datetime]$c.updated).ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ'); url = $x.html_url; files = $files }
            [pscustomobject]@{ name = $m.name; author = $m.author; project = $i.full_name; page = $i.html_url; tags = @($m.tags | ForEach-Object { $_.ToLowerInvariant() }); text = Limit-Text ($m.description -replace '\s+', ' ').Trim(); textFrom = 'catalog'; versions = @($version) }
        }
    }
}

# An author takes a plugin off with this topic, or one version with this word in the release's notes (authors.md).
$optOut = 'no-se2-plugin-list'
$optOutWord = "(?<![\w-])$optOut(?![\w-])"
# With this topic only the newest version is shown.
$newestOnly = 'se2-latest-only'
$skip = @($settings.skip.PSObject.Properties.Name)
$same = @{}; foreach ($p in $settings.samePlugin.PSObject.Properties) { $same[$p.Name] = $p.Value }
$dead = '\bdeprecated\b|\bdiscontinued\b|\bunmaintained\b|no longer (being )?(developed|maintained|supported|updated)' # the author's own description says so
$list = @(); $noDownload = 0; $notPlugin = 0; $failed = 0; $isDead = 0; $removed = 0; $onlyPulsar = 0; $inFiles = 0
foreach ($repo in ($found.Keys | Sort-Object)) {
    if ($skip -contains $repo -or $same.ContainsKey($repo)) { continue }
    if (@($found[$repo].topics) -contains $optOut) { $removed++; continue }
    if ($found[$repo].description -match $dead) { $isDead++; continue }
    try {
        if ($catalogs -contains $repo) {
            $many = @(Get-CatalogPlugins $found[$repo]); Write-Output "catalog $repo : $($many.Count) plugins"
            $list += $many; continue
        }
        $versions = @(if ($hasReleases[$repo]) { Get-Versions $repo })
        foreach ($s in $same.Keys) { if ($same[$s] -eq $repo -and @($found[$s].topics) -notcontains $optOut) { $versions = @(@($versions) + @(Get-Versions $s) | Sort-Object date -Descending) } }
        if (@($found[$repo].topics) -contains $newestOnly) { $versions = @($versions | Select-Object -First 1) }
        if (-not $versions.Count) { $versions = @(Get-ProjectFiles $found[$repo]) }
        if (-not $versions.Count) { $noDownload++; continue }
        if (-not $noCode[$repo] -and -not (Test-PluginCode $repo)) { $notPlugin++; continue }
        $i = $found[$repo]
        $readme = Get-Readme $repo
        if (Test-OnlyPulsar $readme) { $onlyPulsar++; Write-Output "only through Pulsar: $repo"; continue }
        if ($versions[0].version -eq 'in project files') { $inFiles++; Write-Output "in project files: $repo -> $($versions[0].files[0].url)" }
        $text = Get-ReadmeText $readme; $from = 'readme'
        if (-not $text) { $from = 'description'; $text = ''; if ($i.description) { $text = Limit-Text ($i.description -replace '\s+', ' ').Trim() } }
        $list += [pscustomobject]@{ name = $i.name; author = $i.owner.login; project = $repo; page = $i.html_url; tags = @($i.topics); text = $text; textFrom = $from; versions = $versions }
    } catch {
        $failed++; Write-Output "could not check $repo : $($_.Exception.Message)"
        foreach ($p in (@($old[$repo]) + @($oldCatalog[$repo]) | Where-Object { $_ })) {
            foreach ($v in $p.versions) { if ($v.date -is [datetime]) { $v.date = $v.date.ToUniversalTime().ToString('yyyy-MM-ddTHH:mm:ssZ') } }
            $list += $p
        }
    }
}
Write-Output "projects $($found.Count), called dead by the author $isDead, taken off by the author $removed, no download $noDownload, download but no plugin marker $notPlugin, only through Pulsar $onlyPulsar, could not check $failed, in project files $inFiles, on the list $($list.Count)"
if ($old.Count -and $list.Count -lt $old.Count / 2) { Write-Output 'Less than half of the last list, something is wrong. Old list kept.'; exit 1 }
$list = @($list | Sort-Object name, author)

# 4. Write the list.
$note = 'Found automatically. Not checked, not tested, not endorsed. Plugins run with full access to your PC: use at your own risk.'
$day = [datetime]::UtcNow.ToString('yyyy-MM-dd')
[IO.File]::WriteAllText($json, (ConvertTo-Json ([pscustomobject]@{ updated = $day; note = $note; plugins = $list }) -Depth 8), $utf8)

function ConvertTo-Cell($s) { ($s -replace '\\', '\\' -replace '\|', '\|' -replace '<', '&lt;' -replace '\[', '\[' -replace '\]', '\]') }
# A yellow dot marks a plugin whose newest version is more than 6 months old.
$oldBefore = [datetime]::UtcNow.AddMonths(-6).ToString('yyyy-MM-dd'); $dot = [char]::ConvertFromUtf32(0x1F7E1)
$oldNote = '= older file, may not work with the current game version.'
$md = @('# Space Engineers 2 plugin list', '', [IO.File]::ReadAllText((Join-Path $here 'disclaimer.md')).Trim(), '', 'Plugin author? See [For plugin authors](#for-plugin-authors): how to remove or improve your listing.', '', "$($list.Count) plugins, updated $day.", '', "$dot $oldNote", '', '| Plugin | Author | Tags | Version | Date | About |', '|---|---|---|---|---|---|')
$html = @()
foreach ($p in $list) {
    $v = @($p.versions); $date = $v[0].date.Substring(0, 10); $isOld = $date -lt $oldBefore
    $mdDate = $date; $class = 'd'; if ($isOld) { $mdDate = "$dot $date"; $class = '"d old"' }
    $tags = ($p.tags | ForEach-Object { "\[$_\]" }) -join ''
    $older = ''; if ($v.Count -gt 1) { $older = "<br>[$($v.Count - 1) older]($($p.page)/releases)" }
    $md += "| [$($p.name)]($($p.page)) | $($p.author) | $tags | [$(ConvertTo-Cell $v[0].version)]($($v[0].url))$older | $mdDate | $(ConvertTo-Cell $p.text) |"
    $e = { param($x) [Net.WebUtility]::HtmlEncode($x) }
    $ht = ($p.tags | ForEach-Object { "<span>[$(& $e $_)]</span>" }) -join '<wbr>'
    $ho = ''; if ($v.Count -gt 1) { $ho = "<details><summary>$($v.Count - 1) older</summary>" + (($v[1..($v.Count - 1)] | ForEach-Object { "<div><a href=""$(& $e $_.url)"" target=""_blank"">$(& $e $_.version)</a> $($_.date.Substring(0, 10))</div>" }) -join '') + '</details>' }
    $html += "<tr><td><a href=""$(& $e $p.page)"" target=""_blank"">$(& $e $p.name)</a><td>$(& $e $p.author)<td>$ht<td><a href=""$(& $e $v[0].url)"" target=""_blank"">$(& $e $v[0].version)</a>$ho<td class=$class>$date<td>$(& $e $p.text)</tr>"
}
$md += '', [IO.File]::ReadAllText((Join-Path $here 'authors.md')).Trim(), '', '[MIT](LICENSE) covers the scan. Plugin names and descriptions belong to their authors.'
[IO.File]::WriteAllText((Join-Path $here 'README.md'), (($md -join "`n") + "`n"), $utf8)
$style = '.old{color:#ffd23f}body{font:15px/1.4 Segoe UI,sans-serif;margin:24px;background:#16191d;color:#e4e7ea}a{color:#7db8f0}table{border-collapse:collapse;width:100%;min-width:1000px}th,td{text-align:left;vertical-align:top;padding:7px 10px;border-bottom:1px solid #333a42;overflow-wrap:anywhere}th{position:sticky;top:0;background:#222830}td:nth-child(1){width:18%}td:nth-child(2){width:11%}td:nth-child(3){width:190px;font-size:12px;line-height:1.35;color:#aab4be}td:nth-child(3) span{white-space:nowrap}td:nth-child(4){width:12%}details{font-size:13px}summary{cursor:pointer;color:#aab4be}details div,.d{white-space:nowrap}'
[IO.File]::WriteAllText((Join-Path $here 'list.html'), "<!DOCTYPE html><html lang=en><meta charset=utf-8><title>SE2 plugin list</title><style>$style</style><h1>Space Engineers 2 plugin list</h1><p>$($list.Count) plugins, updated $day. $note Yellow date $oldNote</p><table><thead><tr><th>Plugin<th>Author<th>Tags<th>Version<th>Date<th>About</thead><tbody>`n$($html -join "`n")`n</tbody></table></html>", $utf8)
Write-Output 'List written.'
