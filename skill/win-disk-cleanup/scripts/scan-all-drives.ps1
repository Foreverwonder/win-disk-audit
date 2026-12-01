param(
    [string]$Root = 'C:\',
    [string]$OutFile = "$env:TEMP\disk-scan.txt",
    [double]$MinGB = 0
)

$ErrorActionPreference = 'SilentlyContinue'

function Measure-Tree {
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
    return [pscustomobject]@{ Bytes = $bytes; Files = $files; Denied = $denied }
}

$lines = New-Object System.Collections.Generic.List[string]
$lines.Add("# disk audit $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
$lines.Add("# root: $Root")
$lines.Add("")
$lines.Add("NAME|GB|FILES|DENIED")

$rows = New-Object System.Collections.Generic.List[object]

foreach ($d in (Get-ChildItem -LiteralPath $Root -Force -Directory)) {
    $s = Measure-Tree -Path $d.FullName
    if (($s.Bytes / 1GB) -lt $MinGB) { continue }
    $rows.Add([pscustomobject]@{ Name = $d.Name; Bytes = $s.Bytes; Files = $s.Files; Denied = $s.Denied })
}

foreach ($f in (Get-ChildItem -LiteralPath $Root -Force -File)) {
    if ($f.Length -gt 100MB) {
        $rows.Add([pscustomobject]@{ Name = $f.Name + ' (file)'; Bytes = [int64]$f.Length; Files = 1; Denied = 0 })
    }
}

$sorted = $rows | Sort-Object Bytes -Descending
foreach ($r in $sorted) {
    $lines.Add(('{0}|{1:N2}|{2}|{3}' -f $r.Name, ($r.Bytes / 1GB), $r.Files, $r.Denied))
}

$scanned = ($sorted | Measure-Object Bytes -Sum).Sum
$letter = $Root.Substring(0,2)
$drive = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$letter'"
$used = [double]$drive.Size - [double]$drive.FreeSpace

$lines.Add("")
$lines.Add("--- reconcile ---")
$lines.Add(('SCANNED  {0:N2} GB' -f ($scanned / 1GB)))
$lines.Add(('USED     {0:N2} GB' -f ($used / 1GB)))
$lines.Add(('GAP      {0:N2} GB' -f (($used - $scanned) / 1GB)))
$lines.Add(('FREE     {0:N2} GB' -f ($drive.FreeSpace / 1GB)))
$lines.Add(('TOTAL    {0:N2} GB' -f ($drive.Size / 1GB)))

$lines -join "`r`n" | Out-File $OutFile -Encoding utf8
