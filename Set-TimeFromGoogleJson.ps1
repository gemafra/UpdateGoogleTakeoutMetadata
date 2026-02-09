# ------------------------------------------------------------
# Set-TimeFromGoogleJson.ps1
#   - Durchsucht rekursiv einen Ordner nach Bildern (jpg, png, ...) und Videos (.mov)
#   - Liest das Aufnahmedatum aus der Side-car-Datei (.supplemental-metadata.json oder .suppl.json)
#     (Google Takeout-Format: creationTime/photoTakenTime mit timestamp oder formatted)
#   - Setzt EXIF-Zeitstempel (via ExifTool) und das Windows-Dateidatum
#     (Erstellungs- und Änderungsdatum wie im Explorer angezeigt)
#   - ExifTool muss im PATH liegen
# ------------------------------------------------------------

param(
    [Parameter(Mandatory=$true)]
    [string]$RootFolder,          # z.B. "D:\GoogleDriveExport\Fotos"
    
    [ValidateSet('jpg','jpeg','png','tif','tiff','mov')]
    [string[]]$Extensions = @('jpg','mov'),  # Bild- und Videoformate (z.B. jpg, mov)
    
    [switch]$WhatIf               # Nur anzeigen, keine Aenderungen
)

# Hilfsfunktion: ISO‑String → Windows‑Datum‑Format (yyyy:MM:dd HH:mm:ss)
function Convert-ToWinDate([string]$iso) {
    $dt = [datetime]::Parse($iso, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal)
    return $dt.ToString("yyyy:MM:dd HH:mm:ss")
}

# Alle Bild- und Videodateien finden (rekursiv)
$files = Get-ChildItem -Path $RootFolder -Recurse -File |
         Where-Object { $Extensions -contains $_.Extension.TrimStart('.').ToLowerInvariant() }

foreach ($img in $files) {
    # Side-car: .supplemental-metadata.json (nach Fix-GoogleTakeoutMetadata) oder .suppl.json
    $jsonPath = $null
    foreach ($suffix in @('.supplemental-metadata.json', '.suppl.json')) {
        $p = "$($img.FullName)$suffix"
        if (Test-Path -LiteralPath $p) { $jsonPath = $p; break }
    }
    if (-not $jsonPath) {
        Write-Warning "Kein Side-car (.supplemental-metadata.json / .suppl.json) fuer $($img.Name) - ueberspringe."
        continue
    }

    # JSON laden und Aufnahmedatum extrahieren (photoTakenTime, Fallback: creationTime)
    try {
        $json = Get-Content -Raw -Path $jsonPath | ConvertFrom-Json
        $timeObj = $json.photoTakenTime
        if (-not $timeObj) { $timeObj = $json.creationTime }
        if (-not $timeObj) {
            Write-Warning "Weder photoTakenTime noch creationTime in $jsonPath - ueberspringe."
            continue
        }
        # Primär Unix-Timestamp (zuverlässig); formatted ist "dd.MM.yyyy, HH:mm:ss UTC"
        $isoDate = $null
        if ($timeObj.timestamp) {
            $ts = [double]$timeObj.timestamp
            $isoDate = ([datetime]'1970-01-01').AddSeconds($ts).ToUniversalTime().ToString("o")
        }
        if (-not $isoDate -and $timeObj.formatted) {
            $parsed = $null
            if ([datetime]::TryParseExact(
                    $timeObj.formatted.TrimEnd(' UTC'),
                    'dd.MM.yyyy, HH:mm:ss',
                    [System.Globalization.CultureInfo]::InvariantCulture,
                    [System.Globalization.DateTimeStyles]::AssumeUniversal,
                    [ref]$parsed)) {
                $isoDate = $parsed.ToUniversalTime().ToString("o")
            }
        }
        if (-not $isoDate) {
            Write-Warning "Kein lesbares Datum in $jsonPath - ueberspringe."
            continue
        }
    } catch {
        Write-Warning "Fehler beim Parsen von $jsonPath - ueberspringe."
        continue
    }

    $winDate = Convert-ToWinDate $isoDate
    $dateTime = [datetime]::Parse($isoDate, [System.Globalization.CultureInfo]::InvariantCulture, [System.Globalization.DateTimeStyles]::AssumeUniversal)

    if ($WhatIf) {
        Write-Host "[WhatIf] Zeitstempel von $($img.Name) wuerde auf $isoDate gesetzt (EXIF + Windows-Datum)."
    } else {
        # Windows-Dateidatum setzen (Erstellungs- und Aenderungsdatum im Explorer)
        $file = Get-Item -LiteralPath $img.FullName
        $file.CreationTime = $dateTime
        $file.LastWriteTime = $dateTime

        # ExifTool: EXIF-Zeitstempel setzen (ohne Backup). Pfad ohne Extra-Anfuehrungszeichen,
        # damit Ordner mit Punkt (z. B. forge.seventythree.at) und Backslashes korrekt ankommen.
        $exifArgs = @(
            '-overwrite_original',
            "-FileCreateDate=$winDate",
            "-FileModifyDate=$winDate",
            $img.FullName
        )
        & exiftool @exifArgs | Out-Null

        Write-Host "Zeitstempel von $($img.Name) auf $isoDate gesetzt (EXIF + Windows-Datum)."
    }
}