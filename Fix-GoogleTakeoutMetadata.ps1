# ------------------------------------------------------------
# Fix-GoogleTakeoutMetadata.ps1
#   Normalisiert die inkonsistenten Metadaten-Dateinamen von Google Takeout
#   und kann fehlende Metadaten aus dem Dateinamen ableiten.
#
#   Erwartetes Format: Datei.jpg bzw. Datei.mov + .supplemental-metadata.json
#   Gefundene Varianten: .suppl.json, .sup-meta.json, .supplemental-m.json,
#     .supplemental-metadata(1).json usw.
#
#   Referenz: https://blog.rpanachi.com/how-to-takeout-from-google-photos-and-fix-metadata-exif-info
# ------------------------------------------------------------

param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$RootFolder,

    [switch]$CreateMetadataFromFilename,  # Fehlende Metadaten aus Dateinamen ableiten (z.B. IMG_20240515.jpg)
    [switch]$WhatIf                        # Nur anzeigen, keine Änderungen
)

$ErrorActionPreference = 'Stop'
$SupportedExtensions = @('jpg', 'jpeg', 'png', 'tif', 'tiff', 'heic', 'mov')
$CanonicalSuffix = '.supplemental-metadata.json'

# Bekannte abweichende Suffixe (Regex, um Basis-Dateiname zu erhalten)
# Reihenfolge wichtig: (n)-Varianten vor der kanonischen Form prüfen
$MetadataSuffixPatterns = @(
    '\.supplemental-metadata\(\d+\)\.json$',   # .supplemental-metadata(1).json
    '\.supplemental-metadata\.json$',          # bereits korrekt
    '\.suppl\.json$',
    '\.sup-meta\.json$',
    '\.supplemental-metad\.json$',
    '\.supplemental-m\.json$',
    '\.supplemental-me\.json$'
)

function Get-ImageBaseNameFromMetadataFile {
    param([string]$MetadataFileName)
    foreach ($pattern in $MetadataSuffixPatterns) {
        if ($MetadataFileName -match $pattern) {
            $base = $MetadataFileName -replace $pattern, ''
            # (n) aus dem Muster extrahieren für .supplemental-metadata(n).json
            if ($MetadataFileName -match '\.supplemental-metadata\((\d+)\)\.json$') {
                $n = $Matches[1]
                # Einfügen von (n) vor der Dateiendung: "IMG_1182.JPG" -> "IMG_1182(1).JPG"
                if ($base -match '^(.+)(\.[^.]+)$') {
                    $base = $Matches[1] + "($n)" + $Matches[2]
                }
            }
            return $base
        }
    }
    return $null
}

function Test-IsMetadataFileName {
    param([string]$Name)
    foreach ($pattern in $MetadataSuffixPatterns) {
        if ($Name -match $pattern) { return $true }
    }
    return $false
}

function Get-InferredTimestampFromFileName {
    param([string]$FileName)
    $base = [System.IO.Path]::GetFileNameWithoutExtension($FileName)
    # IMG_20240515_123456 oder IMG_20240515
    if ($base -match '(\d{4})(\d{2})(\d{2})_?(\d{2})?(\d{2})?(\d{2})?') {
        $y, $mo, $d = [int]$Matches[1], [int]$Matches[2], [int]$Matches[3]
        $h = [int](if ($Matches[4]) { $Matches[4] } else { 0 })
        $min = [int](if ($Matches[5]) { $Matches[5] } else { 0 })
        $s = [int](if ($Matches[6]) { $Matches[6] } else { 0 })
        try {
            $dt = Get-Date -Year $y -Month $mo -Day $d -Hour $h -Minute $min -Second $s
            return [long][double]::Parse(([datetime]$dt - [datetime]'1970-01-01').TotalSeconds.ToString('F0'))
        } catch { }
    }
    # Nur 8 Ziffern yyyyMMdd irgendwo im Namen
    if ($base -match '(\d{8})') {
        $dstr = $Matches[1]
        $y, $mo, $d = [int]$dstr.Substring(0,4), [int]$dstr.Substring(4,2), [int]$dstr.Substring(6,2)
        try {
            $dt = Get-Date -Year $y -Month $mo -Day $d -Hour 12 -Minute 0 -Second 0
            return [long][double]::Parse(([datetime]$dt - [datetime]'1970-01-01').TotalSeconds.ToString('F0'))
        } catch { }
    }
    return $null
}

$root = (Resolve-Path -LiteralPath $RootFolder).Path
$allFiles = Get-ChildItem -LiteralPath $root -Recurse -File
$imageFiles = $allFiles | Where-Object { $SupportedExtensions -contains $_.Extension.TrimStart('.').ToLowerInvariant() }
$metadataFiles = $allFiles | Where-Object { $_.Extension -eq '.json' -and (Test-IsMetadataFileName $_.Name) }

$totalFiles = ($allFiles | Measure-Object).Count
$totalImages = ($imageFiles | Measure-Object).Count
$totalMetadata = ($metadataFiles | Measure-Object).Count

Write-Host "Ordner: $root"
Write-Host "Dateien gesamt: $totalFiles | Bilder (unterstuetzt): $totalImages | Metadaten-Dateien: $totalMetadata"
Write-Host ""

$fixes = [System.Collections.Generic.List[object]]::new()
$errors = [System.Collections.Generic.List[string]]::new()
$renamedTargets = @{}  # Zielpfad -> Quellpfad (für Kollisionsprüfung)

foreach ($meta in $metadataFiles) {
    $imageBase = Get-ImageBaseNameFromMetadataFile $meta.Name
    if (-not $imageBase) {
        $errors.Add("Metadaten-Dateiname nicht erkannt: $($meta.FullName)")
        continue
    }
    $targetName = $imageBase + $CanonicalSuffix
    if ($meta.Name -ceq $targetName) {
        continue  # bereits korrekt
    }
    $targetPath = Join-Path $meta.DirectoryName $targetName
    if ($targetPath -ceq $meta.FullName) {
        continue
    }
    if (Test-Path -LiteralPath $targetPath) {
        $existing = $renamedTargets[$targetPath]
        if ($existing) {
            $errors.Add("Ziel bereits durch Umbenennung belegt: $targetName (von $($meta.Name) und $([System.IO.Path]::GetFileName($existing)))")
        } else {
            $errors.Add("Ziel existiert bereits: $targetPath (Quelle: $($meta.Name))")
        }
        continue
    }
    $fixes.Add([PSCustomObject]@{ From = $meta.FullName; To = $targetPath; FromName = $meta.Name; ToName = $targetName })
    $renamedTargets[$targetPath] = $meta.FullName
}

# Umbenennungen ausführen
$fixCount = 0
foreach ($f in $fixes) {
    $fixCount++
    if ($WhatIf) {
        Write-Host "[WhatIf] [$fixCount/$($fixes.Count)] $($f.FromName) -> $($f.ToName)"
    } else {
        Rename-Item -LiteralPath $f.From -NewName $f.ToName -ErrorAction Stop
        Write-Host "[$fixCount/$($fixes.Count)] $($f.FromName) -> $($f.ToName)"
    }
}

if ($errors.Count -gt 0) {
    Write-Host ""
    Write-Host "Fehler: $($errors.Count)"
    $i = 0
    foreach ($e in $errors) {
        $i++
        Write-Host "[$i/$($errors.Count)] $e"
    }
}

# Bilder ohne Metadaten
$canonicalMetaName = $CanonicalSuffix.TrimStart('.')
$imagesWithoutMeta = $imageFiles | Where-Object {
    $expectedMeta = $_.FullName + $CanonicalSuffix
    -not (Test-Path -LiteralPath $expectedMeta)
}
$missingList = [System.Collections.Generic.List[object]]::new()
foreach ($img in $imagesWithoutMeta) {
    $ts = Get-InferredTimestampFromFileName $img.Name
    $missingList.Add([PSCustomObject]@{ Image = $img; InferredTimestamp = $ts })
}

if ($missingList.Count -gt 0) {
    Write-Host ""
    Write-Host "Bilder ohne Metadaten: $($missingList.Count)"
    $idx = 0
    foreach ($m in $missingList) {
        $idx++
        Write-Host "[$idx/$($missingList.Count)] $($m.Image.FullName)"
    }

    if ($CreateMetadataFromFilename) {
        $created = 0
        foreach ($m in $missingList) {
            if (-not $m.InferredTimestamp) {
                Write-Warning "Datum nicht aus Dateinamen ableitbar: $($m.Image.Name)"
                continue
            }
            $metaPath = $m.Image.FullName + $CanonicalSuffix
            $ts = $m.InferredTimestamp
            $dt = [datetime]'1970-01-01'.AddSeconds($ts).ToUniversalTime()
            $formatted = $dt.ToString("dd.MM.yyyy, HH:mm:ss") + " UTC"
            $minimalJson = @{
                title            = $m.Image.Name
                description      = ""
                creationTime     = @{ timestamp = "$ts"; formatted = $formatted }
                photoTakenTime   = @{ timestamp = "$ts"; formatted = $formatted }
                geoData          = @{ latitude = 0; longitude = 0; altitude = 0; latitudeSpan = 0; longitudeSpan = 0 }
            } | ConvertTo-Json -Depth 5 -Compress
            if (-not $WhatIf) {
                $minimalJson | Set-Content -LiteralPath $metaPath -Encoding UTF8
                $created++
                Write-Host "Erstellt: $($m.Image.Name).supplemental-metadata.json (Datum: $formatted)"
            } else {
                Write-Host "[WhatIf] Wuerde erstellen: $($m.Image.Name).supplemental-metadata.json (Datum: $formatted)"
                $created++
            }
        }
        if ($created -gt 0) {
            Write-Host "Erstellte Metadaten-Dateien: $created"
        }
    }
}

Write-Host ""
Write-Host "Umbenennungen: $fixCount | Fehler: $($errors.Count) | Ohne Metadaten: $($missingList.Count)"
