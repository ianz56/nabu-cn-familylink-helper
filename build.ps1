# Build script for Nabu Global Auto-Switch & Display Helper module
# Run this in PowerShell from the project directory

$ErrorActionPreference = "Stop"

$PropPath = Join-Path $PWD "module.prop"
if (-not (Test-Path $PropPath)) {
    Write-Host "Build failed: missing required file module.prop" -ForegroundColor Red
    exit 1
}

$ModuleId = ""
$Version = ""
foreach ($line in Get-Content -Path $PropPath -Encoding UTF8) {
    $trimmed = $line.Trim()
    if (-not $trimmed -or $trimmed.StartsWith("#") -or -not $trimmed.Contains("=")) {
        continue
    }
    $parts = $trimmed.Split("=", 2)
    $key = $parts[0].Trim()
    $val = $parts[1].Trim()
    if ($key -eq "id") { $ModuleId = $val }
    elseif ($key -eq "version") { $Version = $val }
}

if (-not $ModuleId -or -not $Version) {
    Write-Host "Build failed: module.prop must define both 'id' and 'version'" -ForegroundColor Red
    exit 1
}

$ZipName = "$ModuleId-$Version.zip"
$ZipPath = Join-Path $PWD $ZipName

$requiredFiles = @(
    "module.prop",
    "config.conf",
    "post-fs-data.sh",
    "service.sh",
    "action.sh",
    "auto_switch.sh",
    "customize.sh",
    "META-INF\com\google\android\update-binary",
    "META-INF\com\google\android\updater-script"
)

$missingFiles = @()
foreach ($file in $requiredFiles) {
    if (-not (Test-Path (Join-Path $PWD $file) -PathType Leaf)) {
        $missingFiles += $file
    }
}

$libFiles = @()
$libDir = Join-Path $PWD "lib"
if (Test-Path $libDir -PathType Container) {
    $libFiles = Get-ChildItem -Path $libDir -Recurse -File -Filter "*.sh" | Sort-Object FullName | ForEach-Object {
        $_.FullName.Substring($PWD.Path.Length + 1)
    }
}
if (-not $libFiles -or $libFiles.Count -eq 0) {
    $missingFiles += "lib\*.sh"
}

if ($missingFiles.Count -gt 0) {
    Write-Host "Build failed: missing required source file(s):" -ForegroundColor Red
    foreach ($m in $missingFiles) {
        Write-Host "  - $m" -ForegroundColor Red
    }
    exit 1
}

$filesToInclude = @() + $requiredFiles + $libFiles

if (Test-Path (Join-Path $PWD "system") -PathType Container) {
    $systemFiles = Get-ChildItem -Path (Join-Path $PWD "system") -Recurse -File | Sort-Object FullName | ForEach-Object {
        $_.FullName.Substring($PWD.Path.Length + 1)
    }
    $filesToInclude += $systemFiles
}

if (Test-Path $ZipPath) {
    Remove-Item $ZipPath
    Write-Host "Removed old $ZipName" -ForegroundColor Yellow
}

Write-Host "Building $ZipName ..." -ForegroundColor Cyan

Add-Type -AssemblyName System.IO.Compression.FileSystem
$zip = [System.IO.Compression.ZipFile]::Open($ZipPath, 'Create')

$lfBasenames = @("update-binary", "updater-script", "module.prop", "config.conf")
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

try {
    foreach ($file in $filesToInclude) {
        $fullPath = Join-Path $PWD $file
        $entryName = $file.Replace([System.IO.Path]::DirectorySeparatorChar, [char]0x2F)
        $leaf = Split-Path $file -Leaf
        $ext = [System.IO.Path]::GetExtension($file)

        if ($ext -eq ".sh" -or $lfBasenames -contains $leaf) {
            $content = [System.IO.File]::ReadAllText($fullPath, [System.Text.Encoding]::UTF8) -replace "`r`n", "`n"
            $entry = $zip.CreateEntry($entryName, [System.IO.Compression.CompressionLevel]::Optimal)
            $stream = $entry.Open()
            try {
                $bytes = $utf8NoBom.GetBytes($content)
                $stream.Write($bytes, 0, $bytes.Length)
            } finally {
                $stream.Close()
            }
            Write-Host "  + $entryName (LF normalized)" -ForegroundColor DarkCyan
        } else {
            [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile(
                $zip, $fullPath, $entryName, [System.IO.Compression.CompressionLevel]::Optimal
            ) | Out-Null
            Write-Host "  + $entryName" -ForegroundColor DarkGray
        }
    }
} finally {
    $zip.Dispose()
}

if (Test-Path $ZipPath) {
    $size = (Get-Item $ZipPath).Length
    Write-Host ""
    Write-Host "Build successful!" -ForegroundColor Green
    Write-Host "Output: $ZipName ($size bytes)" -ForegroundColor Green
    Write-Host ""
    Write-Host "Transfer the ZIP to your device and flash via KernelSU, Magisk, or APatch." -ForegroundColor White
} else {
    Write-Host "Build failed!" -ForegroundColor Red
    exit 1
}
