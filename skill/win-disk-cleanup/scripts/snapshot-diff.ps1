param(
    [Parameter(Mandatory = $true)][string]$BasePath,
    [Parameter(Mandatory = $true)][string]$CurrentPath,
    [string]$OutFile = '',
    [int]$TopN = 30
)

# ASCII-only source: PowerShell 5.1 reads UTF-8 .ps1 as GBK and corrupts non-ASCII strings.
# Chinese report labels are decoded at runtime from \uXXXX escapes.
$ErrorActionPreference = 'Stop'

function U([string]$s) { return [System.Text.RegularExpressions.Regex]::Unescape($s) }

function Load-Snapshot([string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) { throw "Snapshot not found: $Path" }
    $j = Get-Content -LiteralPath $Path -Raw -Encoding UTF8 | ConvertFrom-Json
    if ($j.schema -ne 1) { throw "Unsupported schema in $Path" }
    return $j
}

$baseSnap = Load-Snapshot $BasePath
$currSnap = Load-Snapshot $CurrentPath

if ($baseSnap.root -ne $currSnap.root) {
    throw "Root mismatch: base=$($baseSnap.root) current=$($currSnap.root). Refusing to compare different roots."
}

$baseMap = @{}
foreach ($d in $baseSnap.dirs) { $baseMap[$d.p] = $d }
$currMap = @{}
foreach ($d in $currSnap.dirs) { $currMap[$d.p] = $d }

function GB([double]$b) { return [math]::Round($b / 1GB, 2) }

$rootBase = $baseMap['']
$rootCurr = $currMap['']
$deltaRoot = [int64]$rootCurr.b - [int64]$rootBase.b
$deltaFiles = [int64]$rootCurr.f - [int64]$rootBase.f

$incomparable = 0
$grown = New-Object System.Collections.Generic.List[object]
$shrunk = New-Object System.Collections.Generic.List[object]
$added = New-Object System.Collections.Generic.List[object]
$removed = New-Object System.Collections.Generic.List[object]

foreach ($p in $currMap.Keys) {
    $c = $currMap[$p]
    if ($c.e -gt 0) { $incomparable++; continue }
    if (-not $baseMap.ContainsKey($p)) {
        if ($c.b -gt 0) { $added.Add([pscustomobject]@{ P = $p; B = [int64]$c.b; F = [int64]$c.f }) }
        continue
    }
    $b = $baseMap[$p]
    if ($b.e -gt 0) { $incomparable++; continue }
    $d = [int64]$c.b - [int64]$b.b
    $df = [int64]$c.f - [int64]$b.f
    if ($d -gt 0) { $grown.Add([pscustomobject]@{ P = $p; D = $d; DB = [int64]$b.b; DC = [int64]$c.b; DF = $df }) }
    elseif ($d -lt 0) { $shrunk.Add([pscustomobject]@{ P = $p; D = $d; DB = [int64]$b.b; DC = [int64]$c.b; DF = $df }) }
}

foreach ($p in $baseMap.Keys) {
    if (-not $currMap.ContainsKey($p)) {
        $b = $baseMap[$p]
        if ($b.e -eq 0 -and $b.b -gt 0) {
            $removed.Add([pscustomobject]@{ P = $p; B = [int64]$b.b; F = [int64]$b.f })
        }
    }
}

$topGrown = @($grown | Sort-Object D -Descending | Select-Object -First $TopN)
$topShrunk = @($shrunk | Sort-Object D | Select-Object -First $TopN)
$topAdded = @($added | Sort-Object B -Descending | Select-Object -First $TopN)
$topRemoved = @($removed | Sort-Object B -Descending | Select-Object -First $TopN)

function TopLevel([string]$p) {
    if ($p -eq '') { return (U '\u6839\u76ee\u5f55') }
    $i = $p.IndexOf('\')
    if ($i -lt 0) { return $p }
    return $p.Substring(0, $i)
}

$byTop = @{}
foreach ($g in $grown) {
    $k = TopLevel $g.P
    if (-not $byTop.ContainsKey($k)) { $byTop[$k] = [int64]0 }
    $byTop[$k] += $g.D
}
foreach ($a in $added) {
    $k = TopLevel $a.P
    if (-not $byTop.ContainsKey($k)) { $byTop[$k] = [int64]0 }
    $byTop[$k] += $a.B
}
$topGroups = @($byTop.Keys | ForEach-Object { [pscustomobject]@{ N = $_; D = $byTop[$_] } } | Sort-Object D -Descending | Select-Object -First 15)

$L = New-Object System.Collections.Generic.List[string]
$L.Add((U '# \u78c1\u76d8\u5feb\u7167\u5bf9\u6bd4\u62a5\u544a'))
$L.Add('')
$L.Add((U '\u6839\u76ee\u5f55\uff1a') + $currSnap.root)
$L.Add('')
$L.Add((U '\u57fa\u51c6\u5feb\u7167\uff1a') + $baseSnap.created + "  (admin=$($baseSnap.admin))")
$L.Add((U '\u5f53\u524d\u5feb\u7167\uff1a') + $currSnap.created + "  (admin=$($currSnap.admin))")
$L.Add('')
$L.Add((U '## \u603b\u8d26'))
$L.Add('')
$L.Add((U '| \u6307\u6807 | \u57fa\u51c6 | \u5f53\u524d | \u53d8\u5316 |'))
$L.Add('|---|---:|---:|---:|')
$L.Add((U '| \u626b\u63cf\u5230\u7684\u6587\u4ef6\u4f53\u79ef | ') + (GB $rootBase.b) + ' GB | ' + (GB $rootCurr.b) + ' GB | ' + (GB $deltaRoot) + ' GB |')
$L.Add((U '| \u6587\u4ef6\u6570 | ') + $rootBase.f + ' | ' + $rootCurr.f + ' | ' + $deltaFiles + ' |')
$L.Add((U '| \u7cfb\u7edf\u62a5\u544a\u5df2\u7528 | ') + (GB $baseSnap.usedBytes) + ' GB | ' + (GB $currSnap.usedBytes) + ' GB | ' + (GB ([int64]$currSnap.usedBytes - [int64]$baseSnap.usedBytes)) + ' GB |')
$L.Add((U '| \u7cfb\u7edf\u62a5\u544a\u53ef\u7528 | ') + (GB $baseSnap.freeBytes) + ' GB | ' + (GB $currSnap.freeBytes) + ' GB | ' + (GB ([int64]$currSnap.freeBytes - [int64]$baseSnap.freeBytes)) + ' GB |')
$L.Add((U '| \u8df3\u8fc7\u7684\u76ee\u5f55\u94fe\u63a5 | ') + $baseSnap.skippedLinks + ' | ' + $currSnap.skippedLinks + ' | - |')
$L.Add((U '| \u4e0d\u53ef\u6bd4\u8f83\u7684\u76ee\u5f55 | \u2014 | \u2014 | ') + $incomparable + ' |')
$L.Add('')
$L.Add((U '\u6743\u9650\u4e0d\u4e00\u81f4\u7684\u76ee\u5f55\u4e0d\u8ba1\u5165\u6da8\u8dcc\uff0c\u907f\u514d\u628a\u300c\u6ca1\u8bfb\u5230\u300d\u8bef\u62a5\u6210\u66b4\u6da8\u6216\u6e05\u7a7a\u3002'))
$L.Add('')
$L.Add((U '## \u9876\u5c42\u589e\u957f\u5206\u5e03'))
$L.Add('')
$L.Add((U '| \u9876\u5c42\u76ee\u5f55 | \u51c0\u589e |'))
$L.Add('|---|---:|')
foreach ($g in $topGroups) { $L.Add('| ' + $g.N + ' | ' + (GB $g.D) + ' GB |') }
$L.Add('')
$L.Add((U '## \u589e\u957f\u6700\u591a\u7684\u76ee\u5f55'))
$L.Add('')
$L.Add((U '| \u8def\u5f84 | \u57fa\u51c6 | \u5f53\u524d | \u589e\u957f | \u6587\u4ef6\u6570\u53d8\u5316 |'))
$L.Add('|---|---:|---:|---:|---:|')
foreach ($g in $topGrown) { $L.Add('| ' + $g.P + ' | ' + (GB $g.DB) + ' GB | ' + (GB $g.DC) + ' GB | ' + (GB $g.D) + ' GB | ' + $g.DF + ' |') }
$L.Add('')
$L.Add((U '## \u7f29\u51cf\u6700\u591a\u7684\u76ee\u5f55'))
$L.Add('')
$L.Add((U '| \u8def\u5f84 | \u57fa\u51c6 | \u5f53\u524d | \u53d8\u5316 | \u6587\u4ef6\u6570\u53d8\u5316 |'))
$L.Add('|---|---:|---:|---:|---:|')
foreach ($g in $topShrunk) { $L.Add('| ' + $g.P + ' | ' + (GB $g.DB) + ' GB | ' + (GB $g.DC) + ' GB | ' + (GB $g.D) + ' GB | ' + $g.DF + ' |') }
$L.Add('')
$L.Add((U '## \u65b0\u589e\u76ee\u5f55'))
$L.Add('')
$L.Add((U '| \u8def\u5f84 | \u4f53\u79ef | \u6587\u4ef6\u6570 |'))
$L.Add('|---|---:|---:|')
foreach ($a in $topAdded) { $L.Add('| ' + $a.P + ' | ' + (GB $a.B) + ' GB | ' + $a.F + ' |') }
$L.Add('')
$L.Add((U '## \u6d88\u5931\u76ee\u5f55'))
$L.Add('')
$L.Add((U '| \u8def\u5f84 | \u539f\u4f53\u79ef | \u539f\u6587\u4ef6\u6570 |'))
$L.Add('|---|---:|---:|')
foreach ($a in $topRemoved) { $L.Add('| ' + $a.P + ' | ' + (GB $a.B) + ' GB | ' + $a.F + ' |') }

if ($OutFile -ne '') {
    $utf8 = New-Object System.Text.UTF8Encoding $false
    [System.IO.File]::WriteAllText($OutFile, ($L -join "`r`n"), $utf8)
    "diff report => $OutFile"
}

"TOTAL delta: $(GB $deltaRoot) GB ; files $deltaFiles ; incomparable $incomparable ; grown $($grown.Count) ; shrunk $($shrunk.Count) ; added $($added.Count) ; removed $($removed.Count)"
