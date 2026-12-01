param(
    [string]$Root = 'C:\',
    [string]$OutDir = 'D:\DiskSnapshots',
    [string]$Label = ''
)

# ASCII-only source: PowerShell 5.1 reads UTF-8 .ps1 as GBK and corrupts non-ASCII strings.
$ErrorActionPreference = 'SilentlyContinue'
$schema = 1
$sw = [System.Diagnostics.Stopwatch]::StartNew()

if (-not (Test-Path -LiteralPath $Root)) { throw "Root not found: $Root" }
if (-not (Test-Path -LiteralPath $OutDir)) { New-Item -ItemType Directory -Path $OutDir -Force | Out-Null }

$rootNorm = $Root.TrimEnd('\') + '\'
$driveLetter = $rootNorm.Substring(0, 2)

$dirs = @{}
$denied = New-Object System.Collections.Generic.List[string]
$skippedLinks = 0

$dirs[''] = [pscustomobject]@{ P = ''; B = [int64]0; F = [int64]0; D = [int64]0; E = 0; J = 0 }

$stack = New-Object System.Collections.Stack
$stack.Push($rootNorm)

while ($stack.Count -gt 0) {
    $cur = $stack.Pop()
    $rel = ''
    if ($cur.Length -gt $rootNorm.Length) { $rel = $cur.Substring($rootNorm.Length).TrimEnd('\') }
    if (-not $dirs.ContainsKey($rel)) {
        $dirs[$rel] = [pscustomobject]@{ P = $rel; B = [int64]0; F = [int64]0; D = [int64]0; E = 0; J = 0 }
    }
    $entry = $dirs[$rel]

    try {
        $di = New-Object System.IO.DirectoryInfo $cur
        foreach ($sub in $di.EnumerateDirectories()) {
            if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
                $skippedLinks++
                $entry.J++
                continue
            }
            $entry.D++
            $stack.Push($sub.FullName)
        }
    } catch {
        $entry.E++
        $denied.Add($rel)
    }

    try {
        foreach ($f in (New-Object System.IO.DirectoryInfo $cur).EnumerateFiles()) {
            $entry.B += $f.Length
            $entry.F++
        }
    } catch {
        $entry.E++
        $denied.Add($rel)
    }
}

# Propagate child totals to parents, deepest paths first.
$keys = @($dirs.Keys | Sort-Object { $_.Length } -Descending)
foreach ($k in $keys) {
    if ($k -eq '') { continue }
    $idx = $k.LastIndexOf('\')
    $parent = ''
    if ($idx -ge 0) { $parent = $k.Substring(0, $idx) }
    if ($dirs.ContainsKey($parent)) {
        $child = $dirs[$k]
        $par = $dirs[$parent]
        $par.B += $child.B
        $par.F += $child.F
        if ($child.E -gt 0) { $par.E += $child.E }
    }
}

$vol = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$driveLetter'"
$admin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
$totalBytes = [double]$vol.Size
$freeBytes = [double]$vol.FreeSpace
$usedBytes = $totalBytes - $freeBytes

$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
if ($Label -ne '') { $Label = $Label -replace '[^A-Za-z0-9_-]', '_' }
$fileName = if ($Label -ne '') { "snap_$($driveLetter.Substring(0,1))_${stamp}_$Label.json" } else { "snap_$($driveLetter.Substring(0,1))_$stamp.json" }
$outFile = Join-Path $OutDir $fileName

function Esc([string]$s) {
    return $s.Replace('\', '\\').Replace('"', '\"').Replace("`r", '').Replace("`n", '')
}

$sb = New-Object System.Text.StringBuilder
[void]$sb.Append('{"schema":')
[void]$sb.Append($schema)
[void]$sb.Append(',"root":"')
[void]$sb.Append((Esc $rootNorm))
[void]$sb.Append('","created":"')
[void]$sb.Append((Get-Date).ToString('o'))
[void]$sb.Append('","host":"')
[void]$sb.Append((Esc $env:COMPUTERNAME))
[void]$sb.Append('","admin":')
[void]$sb.Append($(if ($admin) { 'true' } else { 'false' }))
[void]$sb.Append(',"totalBytes":')
[void]$sb.Append([int64]$totalBytes)
[void]$sb.Append(',"freeBytes":')
[void]$sb.Append([int64]$freeBytes)
[void]$sb.Append(',"usedBytes":')
[void]$sb.Append([int64]$usedBytes)
[void]$sb.Append(',"scannedBytes":')
[void]$sb.Append([int64]$dirs[''].B)
[void]$sb.Append(',"scannedFiles":')
[void]$sb.Append([int64]$dirs[''].F)
[void]$sb.Append(',"skippedLinks":')
[void]$sb.Append($skippedLinks)
[void]$sb.Append(',"seconds":')
[void]$sb.Append([int]$sw.Elapsed.TotalSeconds)
[void]$sb.Append(',"denied":[')
$first = $true
foreach ($d in $denied) {
    if (-not $first) { [void]$sb.Append(',') }
    [void]$sb.Append('"')
    [void]$sb.Append((Esc $d))
    [void]$sb.Append('"')
    $first = $false
}
[void]$sb.Append('],"dirs":[')
$first = $true
foreach ($d in $dirs.Values) {
    if (-not $first) { [void]$sb.Append(',') }
    [void]$sb.Append('{"p":"')
    [void]$sb.Append((Esc $d.P))
    [void]$sb.Append('","b":')
    [void]$sb.Append([int64]$d.B)
    [void]$sb.Append(',"f":')
    [void]$sb.Append([int64]$d.F)
    [void]$sb.Append(',"d":')
    [void]$sb.Append([int64]$d.D)
    [void]$sb.Append(',"e":')
    [void]$sb.Append([int]$d.E)
    [void]$sb.Append(',"j":')
    [void]$sb.Append([int]$d.J)
    [void]$sb.Append('}')
    $first = $false
}
[void]$sb.Append(']}')

$utf8 = New-Object System.Text.UTF8Encoding $false
[System.IO.File]::WriteAllText($outFile, $sb.ToString(), $utf8)
$sw.Stop()

'{0} => {1} | {2:N2} GB scanned | {3} dirs | {4} files | {5}s | admin={6}' -f `
    $driveLetter, $outFile, ($dirs[''].B / 1GB), $dirs.Count, $dirs[''].F, [int]$sw.Elapsed.TotalSeconds, $admin
