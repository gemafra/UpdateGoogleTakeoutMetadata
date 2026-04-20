<#
.SYNOPSIS
  Applies Google Takeout sidecar JSON metadata to image files (EXIF/XMP).

.DESCRIPTION
  Recursively walks a folder tree, pairs each image with its Google export JSON
  (photo.jpg.json or photo.jpg.supplemental-metadata.json), and writes embedded
  metadata using ExifTool. Images without a usable sidecar are skipped with no
  message. Every successful update is reported to the host.

  Prerequisite: ExifTool for Windows (exiftool.exe) on PATH or pass -ExifToolPath.
  Download: https://exiftool.org/

.PARAMETER RootPath
  Root folder to scan (default: C:\Temp)

.PARAMETER ExifToolPath
  Full path to exiftool.exe if not on PATH

.PARAMETER DryRun
  If set, only reports what would be updated (ExifTool -simulate; no writes).

.EXAMPLE
  .\Update-GoogleTakeoutPhotoMetadata.ps1 -RootPath 'C:\Temp'
#>
[CmdletBinding()]
param(
    [Parameter()]
    [string] $RootPath = 'C:\Temp',

    [Parameter()]
    [string] $ExifToolPath,

    [Parameter()]
    [switch] $DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$ImageExtensions = @(
    '.jpg', '.jpeg', '.jpe', '.jfif',
    '.png', '.tif', '.tiff',
    '.heic', '.heif',
    '.webp', '.gif',
    '.dng', '.cr2', '.nef', '.arw', '.orf', '.rw2'
)

function Resolve-ExifToolPath {
    param([string] $ExplicitPath)
    if ($ExplicitPath) {
        if (Test-Path -LiteralPath $ExplicitPath) { return (Resolve-Path -LiteralPath $ExplicitPath).Path }
        throw "ExifToolPath not found: $ExplicitPath"
    }
    $cmd = Get-Command exiftool.exe -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Source) { return $cmd.Source }
    foreach ($p in @(
            (Join-Path $PSScriptRoot 'exiftool.exe'),
            'C:\exiftool\exiftool.exe',
            (Join-Path ${env:ProgramFiles} 'exiftool\exiftool.exe')
        )) {
        if ($p -and (Test-Path -LiteralPath $p)) { return (Resolve-Path -LiteralPath $p).Path }
    }
    throw @"
exiftool.exe was not found. Install ExifTool and ensure it is on PATH, or pass -ExifToolPath.

  https://exiftool.org/

After extracting the Windows package, either add the folder to PATH or copy exiftool.exe next to this script.
"@
}

function Read-GoogleTakeoutJson {
    param([string] $LiteralPath)
    try {
        $raw = Get-Content -LiteralPath $LiteralPath -Raw -Encoding Utf8
        if ([string]::IsNullOrWhiteSpace($raw)) { return $null }
        return ($raw | ConvertFrom-Json)
    }
    catch {
        return $null
    }
}

function Get-SidecarVariantPathsForImage {
    param([string] $ImageLiteralPath)
    # Google Takeout variants observed in the wild:
    #   photo.jpg.json
    #   photo.jpg.supplemental-metadata.json
    #   photo.jpg.suppl.json
    return @(
        "$ImageLiteralPath.supplemental-metadata.json",
        "$ImageLiteralPath.suppl.json",
        "$ImageLiteralPath.json"
    )
}

function Resolve-ImagePathFromSidecarPath {
    param([string] $SidecarLiteralPath)
    $p = $SidecarLiteralPath
    foreach ($suffix in @('.supplemental-metadata.json', '.suppl.json', '.json')) {
        if ($p.EndsWith($suffix, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $p.Substring(0, $p.Length - $suffix.Length)
        }
    }
    return $null
}

function Get-JsonProp {
    param(
        [Parameter(Mandatory)] $Obj,
        [Parameter(Mandatory)] [string] $Name
    )
    $p = $Obj.PSObject.Properties[$Name]
    if (-not $p) { return $null }
    return $p.Value
}

function Merge-TakeoutJson {
    param(
        [Parameter(Mandatory)] $Primary,
        $Secondary
    )
    if (-not $Secondary) { return $Primary }

    $pPhotoTakenTime = Get-JsonProp -Obj $Primary -Name 'photoTakenTime'
    $sPhotoTakenTime = Get-JsonProp -Obj $Secondary -Name 'photoTakenTime'
    if (-not (ConvertTo-ExifDateTime -TimeBlock $pPhotoTakenTime) -and $sPhotoTakenTime) {
        $Primary | Add-Member -NotePropertyName 'photoTakenTime' -NotePropertyValue $sPhotoTakenTime -Force
    }

    $pCreationTime = Get-JsonProp -Obj $Primary -Name 'creationTime'
    $sCreationTime = Get-JsonProp -Obj $Secondary -Name 'creationTime'
    if (-not (ConvertTo-ExifDateTime -TimeBlock $pCreationTime) -and $sCreationTime) {
        $Primary | Add-Member -NotePropertyName 'creationTime' -NotePropertyValue $sCreationTime -Force
    }

    $pGeoData = Get-JsonProp -Obj $Primary -Name 'geoData'
    $pGeoDataExif = Get-JsonProp -Obj $Primary -Name 'geoDataExif'
    $sGeoData = Get-JsonProp -Obj $Secondary -Name 'geoData'
    $sGeoDataExif = Get-JsonProp -Obj $Secondary -Name 'geoDataExif'
    if (-not (Test-GeoUsable -Geo $pGeoData) -and -not (Test-GeoUsable -Geo $pGeoDataExif)) {
        if (Test-GeoUsable -Geo $sGeoData) {
            $Primary | Add-Member -NotePropertyName 'geoData' -NotePropertyValue $sGeoData -Force
        }
        elseif (Test-GeoUsable -Geo $sGeoDataExif) {
            $Primary | Add-Member -NotePropertyName 'geoDataExif' -NotePropertyValue $sGeoDataExif -Force
        }
    }

    $pDesc = [string](Get-JsonProp -Obj $Primary -Name 'description')
    $sDesc = [string](Get-JsonProp -Obj $Secondary -Name 'description')
    if ([string]::IsNullOrWhiteSpace($pDesc) -and -not [string]::IsNullOrWhiteSpace($sDesc)) {
        $Primary | Add-Member -NotePropertyName 'description' -NotePropertyValue $sDesc -Force
    }

    $pTitle = [string](Get-JsonProp -Obj $Primary -Name 'title')
    $sTitle = [string](Get-JsonProp -Obj $Secondary -Name 'title')
    if ([string]::IsNullOrWhiteSpace($pTitle) -and -not [string]::IsNullOrWhiteSpace($sTitle)) {
        $Primary | Add-Member -NotePropertyName 'title' -NotePropertyValue $sTitle -Force
    }

    return $Primary
}

function Get-GoogleTakeoutSidecarDataForImage {
    param([string] $ImageLiteralPath)
    $variants = Get-SidecarVariantPathsForImage -ImageLiteralPath $ImageLiteralPath
    $existing = $variants | Where-Object { Test-Path -LiteralPath $_ }
    if (-not $existing) { return $null }

    $primaryPath = $existing[0]
    $primary = Read-GoogleTakeoutJson -LiteralPath $primaryPath
    if (-not $primary) { return $null }

    # If we chose a supplemental variant and the plain .json also exists, merge missing fields from plain.
    $plain = "$ImageLiteralPath.json"
    if ($primaryPath -ne $plain -and (Test-Path -LiteralPath $plain)) {
        $secondary = Read-GoogleTakeoutJson -LiteralPath $plain
        if ($secondary) { $primary = Merge-TakeoutJson -Primary $primary -Secondary $secondary }
    }

    return [pscustomobject]@{
        Json     = $primary
        JsonPath = $primaryPath
    }
}

function Test-GeoUsable {
    param($Geo)
    if (-not $Geo) { return $false }
    $lat = $Geo.latitude
    $lon = $Geo.longitude
    if ($null -eq $lat -or $null -eq $lon) { return $false }
    try {
        $la = [double]$lat
        $lo = [double]$lon
    }
    catch { return $false }
    if ([math]::Abs($la) -lt 0.0000001 -and [math]::Abs($lo) -lt 0.0000001) { return $false }
    return $true
}

function Get-BestGeo {
    param($Json)
    foreach ($key in @('geoData', 'geoDataExif')) {
        $g = Get-JsonProp -Obj $Json -Name $key
        if (Test-GeoUsable -Geo $g) { return $g }
    }
    return $null
}

function ConvertTo-ExifDateTime {
    param([object] $TimeBlock)
    if (-not $TimeBlock) { return $null }
    $ts = $TimeBlock.timestamp
    if ($null -eq $ts -or $ts -eq '') { return $null }
    try {
        $sec = [int64][double]$ts
        $dto = [DateTimeOffset]::FromUnixTimeSeconds($sec).ToUniversalTime()
        return $dto.ToString('yyyy:MM:dd HH:mm:ss')
    }
    catch {
        return $null
    }
}

function New-TempUtf8File {
    param([string] $Content)
    $p = [System.IO.Path]::GetTempFileName()
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($p, $Content, $utf8NoBom)
    return $p
}

function Invoke-ExifToolUpdate {
    param(
        [string] $ExifToolExe,
        [string] $ImagePath,
        [string[]] $OrderedArgs,
        [switch] $Simulate
    )
    $argv = New-Object 'System.Collections.Generic.List[string]'
    # Avoid AddRange() here: Windows PowerShell 5.1 may pass object[] and fail generic conversion.
    [void]$argv.Add('-charset')
    [void]$argv.Add('UTF8')
    [void]$argv.Add('-codedcharacterset=utf8')
    if ($Simulate) {
        [void]$argv.Add('-simulate')
    }
    else {
        # Prevent creation of *_original backup files
        [void]$argv.Add('-overwrite_original_in_place')
    }
    foreach ($a in $OrderedArgs) {
        if ($null -ne $a -and $a -ne '') { [void]$argv.Add($a) }
    }
    [void]$argv.Add('--')
    [void]$argv.Add($ImagePath)

    $argvArray = $argv.ToArray()
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $combined = & $ExifToolExe @argvArray 2>&1
    }
    finally {
        $ErrorActionPreference = $prevEap
    }

    $text = ($combined | ForEach-Object {
            if ($_ -is [System.Management.Automation.ErrorRecord]) { $_.ToString() }
            else { "$_" }
        }) -join "`n"

    return [pscustomobject]@{
        ExitCode = $LASTEXITCODE
        StdOut   = $text
        StdErr   = ''
    }
}

# --- main ---
if (-not (Test-Path -LiteralPath $RootPath -PathType Container)) {
    throw "RootPath is not a folder: $RootPath"
}

$exifExe = Resolve-ExifToolPath -ExplicitPath $ExifToolPath

$changed = 0

$sidecars = Get-ChildItem -LiteralPath $RootPath -Recurse -File -ErrorAction SilentlyContinue |
    Where-Object {
        $_.Name -match '\.(json|suppl\.json|supplemental-metadata\.json)$'
    }

foreach ($sc in $sidecars) {
    $jsonPath = $sc.FullName
    $imgPath = Resolve-ImagePathFromSidecarPath -SidecarLiteralPath $jsonPath
    if (-not $imgPath) { continue }
    if (-not (Test-Path -LiteralPath $imgPath -PathType Leaf)) { continue }
    if (-not ($ImageExtensions -contains ([System.IO.Path]::GetExtension($imgPath)).ToLowerInvariant())) { continue }

    $j = Read-GoogleTakeoutJson -LiteralPath $jsonPath
    if (-not $j) { continue }

    # If this is a supplemental variant and a plain .json exists, merge missing fields.
    if ($jsonPath.EndsWith('.supplemental-metadata.json', [System.StringComparison]::OrdinalIgnoreCase) -or
        $jsonPath.EndsWith('.suppl.json', [System.StringComparison]::OrdinalIgnoreCase)) {
        $plain = "$imgPath.json"
        if (Test-Path -LiteralPath $plain) {
            $secondary = Read-GoogleTakeoutJson -LiteralPath $plain
            if ($secondary) { $j = Merge-TakeoutJson -Primary $j -Secondary $secondary }
        }
    }

    $dtOriginal = ConvertTo-ExifDateTime -TimeBlock $j.photoTakenTime
    if (-not $dtOriginal) {
        $dtOriginal = ConvertTo-ExifDateTime -TimeBlock $j.creationTime
    }

    $geo = Get-BestGeo -Json $j
    $desc = $j.description
    if ($null -ne $desc) { $desc = [string]$desc }

    $title = $j.title
    if ($null -ne $title) { $title = [string]$title }

    if (-not $dtOriginal -and -not $geo -and [string]::IsNullOrWhiteSpace($desc) -and [string]::IsNullOrWhiteSpace($title)) {
        continue
    }

    $ordered = [System.Collections.Generic.List[string]]::new()
    $planned = [System.Collections.Generic.List[string]]::new()

    if ($dtOriginal) {
        [void]$ordered.Add("-DateTimeOriginal=$dtOriginal")
        [void]$ordered.Add("-CreateDate=$dtOriginal")
        [void]$ordered.Add("-ModifyDate=$dtOriginal")
        [void]$planned.Add("DateTimeOriginal, CreateDate, ModifyDate -> $dtOriginal (UTC)")
        [void]$ordered.Add('-FileModifyDate<DateTimeOriginal')
    }

    if ($geo) {
        $la = [double]$geo.latitude
        $lo = [double]$geo.longitude
        [void]$ordered.Add('-GPSLatitude=' + $la.ToString('G', [System.Globalization.CultureInfo]::InvariantCulture))
        [void]$ordered.Add('-GPSLongitude=' + $lo.ToString('G', [System.Globalization.CultureInfo]::InvariantCulture))
        [void]$planned.Add("GPS -> $la, $lo")
        if ($null -ne $geo.altitude -and $geo.altitude -ne '') {
            try {
                $alt = [double]$geo.altitude
                [void]$ordered.Add('-GPSAltitude=' + $alt.ToString('G', [System.Globalization.CultureInfo]::InvariantCulture))
                [void]$planned.Add("GPSAltitude -> $alt")
            }
            catch { }
        }
    }

    $tempFiles = [System.Collections.Generic.List[string]]::new()
    try {
        if (-not [string]::IsNullOrWhiteSpace($desc)) {
            $df = New-TempUtf8File -Content $desc
            [void]$tempFiles.Add($df)
            [void]$ordered.Add("-ImageDescription<=$df")
            [void]$ordered.Add("-XPComment<=$df")
            [void]$ordered.Add("-Description<=$df")
            $preview = ($desc -replace '[\r\n]+', ' ')
            if ($preview.Length -gt 120) { $preview = $preview.Substring(0, 120) + '...' }
            [void]$planned.Add("Description -> $preview")
        }

        if (-not [string]::IsNullOrWhiteSpace($title)) {
            $tf = New-TempUtf8File -Content $title
            [void]$tempFiles.Add($tf)
            [void]$ordered.Add("-DocumentName<=$tf")
            [void]$ordered.Add("-XPTitle<=$tf")
            [void]$ordered.Add("-Title<=$tf")
            [void]$planned.Add("Title -> $title")
        }

        $result = Invoke-ExifToolUpdate -ExifToolExe $exifExe -ImagePath $imgPath -OrderedArgs ($ordered.ToArray()) -Simulate:$DryRun

        if ($result.ExitCode -ne 0) {
            Write-Warning "ExifTool exit $($result.ExitCode) for: $imgPath"
            if ($result.StdOut) { Write-Warning $result.StdOut.TrimEnd() }
            continue
        }

        $out = $result.StdOut.Trim()
        $changed++

        Write-Output ""
        Write-Output "----"
        Write-Output "Image: $imgPath"
        Write-Output "JSON:  $jsonPath"
        foreach ($line in $planned) {
            Write-Output "  + $line"
        }
        if ($DryRun) {
            Write-Output "  (simulate; no files modified)"
        }
        if ($out) {
            Write-Output "ExifTool:"
            foreach ($line in ($out -split "`r?`n")) {
                if ([string]::IsNullOrWhiteSpace($line)) { continue }
                Write-Output "  $line"
            }
        }
    }
    finally {
        foreach ($tf in $tempFiles) {
            if ($tf -and (Test-Path -LiteralPath $tf)) {
                Remove-Item -LiteralPath $tf -Force -ErrorAction SilentlyContinue
            }
        }
    }
}

Write-Output ""
Write-Output "Summary: $changed image(s) $(if ($DryRun) { 'would be ' })updated under: $RootPath"
