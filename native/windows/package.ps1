#Requires -Version 7.0

param(
    [Parameter(Mandatory)]
    [string] $FlutterSdk
)

$ErrorActionPreference = 'Stop'
$flutterRevision = 'db50e20168db8fee486b9abf32fc912de3bc5b6a'
$sdk = (Resolve-Path -LiteralPath $FlutterSdk).Path
$revision = git -C $sdk rev-parse HEAD
if ($LASTEXITCODE -ne 0 -or $revision -cne $flutterRevision) {
    throw "Unexpected Flutter revision. Use Flutter 3.41.6 at $flutterRevision."
}
$flutter = Join-Path $sdk 'bin/flutter.bat'

Push-Location (Join-Path $PSScriptRoot '../..')
try {
    $native = 'build/native/windows-x64/bin'
    $nativeHashes = @{}
    foreach ($file in 'tdjson.dll', 'libsodium.dll', 'zstd.dll', 'sqlite3.dll') {
        $nativeHashes[$file] = (Get-FileHash -LiteralPath "$native/$file" -Algorithm SHA256).Hash
    }

    $lockfile = (Get-FileHash -LiteralPath pubspec.lock -Algorithm SHA256).Hash
    & $flutter pub get --enforce-lockfile
    if ($LASTEXITCODE -ne 0) { throw 'Flutter dependency resolution failed' }
    # Flutter 3.41.6 skips regenerating the release plugin registrant with --no-pub.
    & $flutter build windows --release --dart-define=TEVELUM_WINDOWS_FILE_PATHS_APPROVED=true
    if ($LASTEXITCODE -ne 0) { throw 'Flutter Windows release build failed' }
    if ((Get-FileHash -LiteralPath pubspec.lock -Algorithm SHA256).Hash -ne $lockfile) {
        throw 'pubspec.lock changed during Windows release packaging'
    }

    $bundle = 'build/windows/x64/runner/Release'
    foreach ($file in $nativeHashes.Keys) {
        if ((Get-FileHash -LiteralPath "$bundle/$file" -Algorithm SHA256).Hash -ne $nativeHashes[$file]) {
            throw "Native bundle hash mismatch: $file"
        }
    }
    if (-not (Test-Path -LiteralPath "$bundle/tevelum.exe" -PathType Leaf)) {
        throw 'Tevelum executable missing'
    }

    $buildDir = (Resolve-Path -LiteralPath build).Path
    $package = 'tevelum-windows-x64.zip'
    $tempDir = New-Item -ItemType Directory -Path (Join-Path $buildDir ([guid]::NewGuid().ToString()))
    try {
        $tempZip = Join-Path $tempDir.FullName $package
        [System.IO.Compression.ZipFile]::CreateFromDirectory(
            (Resolve-Path -LiteralPath $bundle).Path, $tempZip
        )
        $hash = (Get-FileHash -LiteralPath $tempZip -Algorithm SHA256).Hash.ToLowerInvariant()
        Set-Content -LiteralPath "$tempZip.sha256" -Value "$hash  $package" -Encoding ascii
        Move-Item -LiteralPath $tempZip -Destination (Join-Path $buildDir $package) -Force
        Move-Item -LiteralPath "$tempZip.sha256" -Destination (Join-Path $buildDir "$package.sha256") -Force
    } finally {
        Remove-Item -LiteralPath $tempDir.FullName -Recurse -Force
    }
} finally {
    Pop-Location
}
