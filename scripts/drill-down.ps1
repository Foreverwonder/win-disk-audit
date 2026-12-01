param(
    [Parameter(Mandatory = $true)]
    [string]$Target,
    [double]$MinGB = 0
)

$ErrorActionPreference = 'SilentlyContinue'
$nullTarget = Join-Path $env:TEMP '__robocopy_nul__'

if (-not (Test-Path -LiteralPath $Target)) {
    Write-Error "path not found: $Target"
    exit 1
}

$rows = @()

foreach ($d in (Get-ChildItem -LiteralPath $Target -Force -Directory)) {
    $out = robocopy $d.FullName $nullTarget /L /S /BYTES /NJH /NC /NFL /NDL /XJ /R:0 /W:0
    $nums = $out | Where-Object { $_ -match '^\s*\S+\s+[0-9]' }
    $bytes = 0; $files = 0
    if ($nums.Count -ge 3) {
        $fileRow = @($nums[1] -split '\s+' | Where-Object { $_ -ne '' })
        $byteRow = @($nums[2] -split '\s+' | Where-Object { $_ -ne '' })
        $files = [int64]$fileRow[1]
        $bytes = [int64]$byteRow[1]
    }
    if (($bytes / 1GB) -ge $MinGB) {
        $rows += [pscustomobject]@{ Name = $d.Name; Bytes = [bytes]$bytes; Files = $files }
    }
}

$rows | Sort-Object Bytes -Descending | ForEach-Object {
    '{0,8:N2} GB  {1,9} files  {2}' -f ($_.Bytes / 1GB), $_.Files, $_.Name
}

'---'
'{0:N2} GB total under {1}' -f ((($rows | Measure-Object Bytes -Sum).Sum) / 1GB), $Target

'--- files over 300MB ---'
Get-ChildItem -LiteralPath $Target -Recurse -Force -File -ErrorAction SilentlyContinue |
    Where-Object { $_.Length -gt 300MB } |
    Sort-Object Length -Descending |
    Select-Object -First 20 |
    ForEach-Object { '{0,7:N0} MB  {1}  [{2}]' -f ($_.Length / 1MB), $_.FullName, $_.LastWriteTime.ToString('yyyy-MM-dd') }
