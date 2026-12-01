param(
    [string]$Root = 'C:\',
    [string]$OutFile = "$env:TEMP\disk-audit.txt",
    [double]$MinGB = 0
)

$ErrorActionPreference = 'SilentlyContinue'
$nullTarget = Join-Path $env:TEMP '__robocopy_nul__'

function Get-DirStat {
    param([string]$Path)
    $out = robocopy $Path $nullTarget /L /S /BYTES /NJH /NC /NFL /NDL /XJ /R:0 /W:0
    $nums = $out | Where-Object { $_ -match '^\s*\S+\s+[0-9]' }
    $bytes = 0; $files = 0; $fail = 0
    if ($nums.Count -ge 3) {
        $dirRow  = @($nums[0] -split '\s+' | Where-Object { $_ -ne '' })
        $fileRow = @($nums[1] -split '\s+' | Where-Object { $_ -ne '' })
        $byteRow = @($nums[2] -split '\s+' | Where-Object { $_ -ne '' })
        $files = [int64]$fileRow[1]
        $bytes = [int64]$byteRow[1]
        if ($byteRow.Count -ge 6) { $fail = [int64]$byteRow[5] }
    }
    return [pscustomobject]@{ Bytes = [bytes]$bytes; Files = $files; Fail = $fail }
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
