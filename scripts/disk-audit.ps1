param(
    [string]$Root = 'C:\',
    [string]$OutFile = "$env:TEMP\disk-audit.txt",
    [double]$MinGB = 0
)

$ErrorActionPreference = 'SilentlyContinue'

# .NET directory-stack walk.
# Do NOT parse robocopy summary rows: their column headers are localized
# ("Dirs :" / "目录:" / "Verzeichnisse:"), and a regex tuned to one locale
# silently returns 0 for every directory instead of failing loudly.
function Get-DirStat {
    param([string]$Path)
    $bytes = [int64]0
    $files = [int64]0
    $denied = 0
    $stack = New-Object System.Collections.Stack
    $stack.Push($Path)
    while ($stack.Count -gt 0) {
        $cur = $stack.Pop()
        try {
            $di = New-Object System.IO.DirectoryInfo $cur
            foreach ($sub in $di.EnumerateDirectories()) {
                if (($sub.Attributes -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) { continue }
                $stack.Push($sub.FullName)
            }
        } catch { $denied++ }
        try {
            foreach ($f in (New-Object System.IO.DirectoryInfo $cur).EnumerateFiles()) {
                $bytes += $f.Length
                $files++
            }
        } catch { $denied++ }
    }
    return [pscustomobject]@{ Bytes = $bytes; Files = $files; Fail = $denied }
}

"# disk audit $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" | Out-File $OutFile -Encoding utf8
"# root: $Root" | Out-File $OutFile -Append -Encoding utf8
"" | Out-File $OutFile -Append -Encoding utf8

$rows = @()

foreach ($d in (Get-ChildItem -LiteralPath $Root -Force -Directory)) {
    $s = Get-DirStat -Path $d.FullName
    if (($s.Bytes / 1GB) -lt $MinGB) { continue }
    $rows += [pscustomobject]@{ Name = $d.Name; Bytes = $s.Bytes; Files = $s.Files; Fail = $s.Fail }
}

foreach ($f in (Get-ChildItem -LiteralPath $Root -Force -File)) {
    if ($f.Length -gt 100MB) {
        $rows += [pscustomobject]@{ Name = $f.Name + ' (file)'; Bytes = [bytes]$f.Length; Files = 1; Fail = 0 }
    }
}

$rows = $rows | Sort-Object Bytes -Descending

"NAME|GB|FILES|FAIL" | Out-File $OutFile -Append -Encoding utf8
foreach ($r in $rows) {
    '{0}|{1:N2}|{2}|{3}' -f $r.Name, ($r.Bytes / 1GB), $r.Files, $r.Fail | Out-File $OutFile -Append -Encoding utf8
}

$scanned = ($rows | Measure-Object Bytes -Sum).Sum
$drive = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$($Root.Substring(0,2))'"
$used = $drive.Size - $drive.FreeSpace

'' | Out-File $OutFile -Append -Encoding utf8
'--- reconcile ---' | Out-File $OutFile -Append -Encoding utf8
'SCANNED  {0:N2} GB' -f ($scanned / 1GB) | Out-File $OutFile -Append -Encoding utf8
'USED     {0:N2} GB' -f ($used / 1GB) | Out-File $OutFile -Append -Encoding utf8
'GAP      {0:N2} GB' -f (($used - $scanned) / 1GB) | Out-File $OutFile -Append -Encoding utf8
'FREE     {0:N2} GB' -f ($drive.FreeSpace / 1GB) | Out-File $OutFile -Append -Encoding utf8
'' | Out-File $OutFile -Append -Encoding utf8
'# gap is usually WindowsApps + System Volume Information + NTFS metadata' | Out-File $OutFile -Append -Encoding utf8
'# negative gap means hardlink double-counting (System32 / WinSxS)' | Out-File $OutFile -Append -Encoding utf8

Get-Content $OutFile
