#Requires -Version 7.0

param(
    [Parameter(Mandatory)]
    [string] $FlutterSdk
)

$ErrorActionPreference = 'Stop'

function Assert-X64Pe([string] $Path) {
    $reader = [System.IO.BinaryReader]::new(
        [System.IO.File]::OpenRead((Resolve-Path -LiteralPath $Path).Path)
    )
    try {
        $stream = $reader.BaseStream
        if ($stream.Length -lt 64 -or $reader.ReadUInt16() -ne 0x5a4d) {
            throw "Expected an x64 PE image: $Path"
        }
        $stream.Position = 0x3c
        $offset = [long]($reader.ReadUInt32())
        if ($offset -lt 64 -or $offset -gt $stream.Length - 26) {
            throw "Expected an x64 PE image: $Path"
        }
        $stream.Position = $offset
        if ($reader.ReadUInt32() -ne 0x00004550 -or $reader.ReadUInt16() -ne 0x8664) {
            throw "Expected an x64 PE image: $Path"
        }
        $stream.Position = $offset + 24
        if ($reader.ReadUInt16() -ne 0x20b) {
            throw "Expected an x64 PE image: $Path"
        }
    } finally {
        $reader.Dispose()
    }
}

function Assert-EmbeddedAppIcon([string] $Executable, [string] $Icon) {
    $ico = [IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $Icon).Path)
    $count = [BitConverter]::ToUInt16($ico, 4)
    $image = $null
    for ($entry = 0; $entry -lt $count; $entry++) {
        $index = 6 + 16 * $entry
        if ($ico[$index] -eq 0 -and $ico[$index + 1] -eq 0) {
            $size = [BitConverter]::ToUInt32($ico, $index + 8)
            $offset = [BitConverter]::ToUInt32($ico, $index + 12)
            $image = [Convert]::ToHexString($ico, $offset, $size)
            break
        }
    }
    $exe = [IO.File]::ReadAllBytes((Resolve-Path -LiteralPath $Executable).Path)
    if (!$image -or ![Convert]::ToHexString($exe).Contains($image)) {
        throw "Missing embedded 256px Tevelum icon: $Executable"
    }
}

function Assert-NonEmptyFile([string] $Path) {
    if (-not (Test-Path -LiteralPath $Path -PathType Leaf) -or
        (Get-Item -LiteralPath $Path).Length -lt 1) {
        throw "Missing or empty release file: $Path"
    }
}

$flutterRevision = 'db50e20168db8fee486b9abf32fc912de3bc5b6a'
$sdk = (Resolve-Path -LiteralPath $FlutterSdk).Path
$revision = git -C $sdk rev-parse HEAD
if ($LASTEXITCODE -ne 0 -or $revision -cne $flutterRevision) {
    throw "Unexpected Flutter revision. Use Flutter 3.41.6 at $flutterRevision."
}
$flutter = Join-Path $sdk 'bin/flutter.bat'

Push-Location (Join-Path $PSScriptRoot '../..')
try {
    $native = 'build/native/windows-x64'
    $licenses = 'tdlib.txt', 'libsodium.txt', 'zstd.txt', 'sqlite3.txt', 'openssl.txt', 'zlib.txt'
    foreach ($file in $licenses) {
        Assert-NonEmptyFile "$native/licenses/$file"
    }
    $nativeHashes = @{}
    foreach ($file in 'tdjson.dll', 'libsodium.dll', 'zstd.dll', 'sqlite3.dll') {
        $nativeHashes[$file] = (Get-FileHash -LiteralPath "$native/bin/$file" -Algorithm SHA256).Hash
    }

    $lockfile = (Get-FileHash -LiteralPath pubspec.lock -Algorithm SHA256).Hash
    & $flutter pub get --enforce-lockfile
    if ($LASTEXITCODE -ne 0) { throw 'Flutter dependency resolution failed' }
    # Flutter 3.41.6 skips regenerating the release plugin registrant with --no-pub.
    & $flutter build windows --release --dart-define=TEVELUM_WINDOWS_FILE_PATHS_APPROVED=true --dart-define=TEVELUM_TELEGRAM_LIVE_APPROVED=true
    if ($LASTEXITCODE -ne 0) { throw 'Flutter Windows release build failed' }
    if ((Get-FileHash -LiteralPath pubspec.lock -Algorithm SHA256).Hash -ne $lockfile) {
        throw 'pubspec.lock changed during Windows release packaging'
    }

    $bundle = 'build/windows/x64/runner/Release'
    foreach ($file in 'tevelum.exe', 'flutter_windows.dll', 'file_selector_windows_plugin.dll',
        'data/app.so', 'data/icudtl.dat', 'data/flutter_assets/AssetManifest.bin',
        'data/flutter_assets/NOTICES.Z') {
        Assert-NonEmptyFile "$bundle/$file"
    }
    Assert-X64Pe "$bundle/tevelum.exe"
    Assert-EmbeddedAppIcon "$bundle/tevelum.exe" 'windows/runner/resources/app_icon.ico'
    Get-ChildItem -LiteralPath $bundle -Filter '*.dll' -File -Recurse | ForEach-Object {
        Assert-X64Pe $_.FullName
    }
    foreach ($file in $nativeHashes.Keys) {
        if ((Get-FileHash -LiteralPath "$bundle/$file" -Algorithm SHA256).Hash -ne $nativeHashes[$file]) {
            throw "Native bundle hash mismatch: $file"
        }
    }
    $buildDir = (Resolve-Path -LiteralPath build).Path
    $package = 'tevelum-windows-x64.zip'
    $tempDir = New-Item -ItemType Directory -Path (Join-Path $buildDir ([guid]::NewGuid().ToString()))
    try {
        $tempZip = Join-Path $tempDir.FullName $package
        $contents = Join-Path $tempDir.FullName 'contents'
        Copy-Item -LiteralPath $bundle -Destination $contents -Recurse
        $licenseDestination = New-Item -ItemType Directory -Path (Join-Path $contents 'licenses/native') -Force
        foreach ($file in $licenses) {
            Copy-Item -LiteralPath "$native/licenses/$file" -Destination $licenseDestination.FullName
        }
        [System.IO.Compression.ZipFile]::CreateFromDirectory($contents, $tempZip)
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
