# Packs the built Windows app (`flutter build windows --release` over
# tools\build-desktop-engine-windows.ps1's engine) into one unsigned zip that runs from any folder,
# with the licences of what it carries, and writes its SHA-256 beside it.
#   flutter\tool\package-windows.ps1 -CodecRoot <vcpkg>\installed\x64-windows-release [-Label alpha.1]
param(
  [Parameter(Mandatory)] [string] $CodecRoot,
  [string] $Label = ''
)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path "$PSScriptRoot\..\..").Path
$built = "$root\flutter\build\windows\x64\runner\Release"
if (-not (Test-Path "$built\fotufilm.exe")) { throw 'No built app: run flutter build windows --release' }
$version = [regex]::Match([IO.File]::ReadAllText("$root\version.env"), 'MARKETING_VERSION=(\S+)').Groups[1].Value
$name = "Fotufilm-Windows-x86_64-$version" + $(if ($Label) { "-$Label" })
$out = "$root\build\windows-package"
$folder = "$out\$name"
if (Test-Path $out) { Remove-Item -Recurse -Force $out }
New-Item -ItemType Directory $folder | Out-Null
Copy-Item -Recurse "$built\*" $folder
Get-ChildItem $folder -Recurse -Include *.pdb, *.lib, *.exp, *.ilk | Remove-Item

# Each carried library's own licence, and the exact version its source is found under.
$licences = "$folder\Licenses"
New-Item -ItemType Directory $licences | Out-Null
$versions = foreach ($list in Get-ChildItem "$CodecRoot\..\vcpkg\info" -Filter "*_$(Split-Path $CodecRoot -Leaf).list") {
  $package, $packageVersion = $list.BaseName -split '_'
  $licence = "$CodecRoot\share\$package\copyright"
  if (-not (Test-Path $licence)) { throw "$package has no licence file" }
  Copy-Item $licence "$licences\$package.txt"
  "$package $packageVersion"
}
Copy-Item "$root\licenses\SWIFT-APACHE-2.0-RUNTIME.txt" "$licences\swift.txt"
Copy-Item "$root\licenses\FRAME-LETTERING.txt" "$licences\frame-lettering.txt"
[IO.File]::WriteAllLines("$licences\VERSIONS.txt", [string[]] $versions)

# Every DLL a carried file needs is carried too, or is Windows' own (Vulkan comes with the driver).
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$dumpbin = Get-ChildItem "$(& $vswhere -latest -products * -property installationPath)\VC\Tools\MSVC\*\bin\Host*\x64\dumpbin.exe" |
  Select-Object -Last 1
foreach ($file in Get-ChildItem $folder -Recurse -Include *.exe, *.dll) {
  foreach ($line in (& $dumpbin.FullName /nologo /dependents $file.FullName)) {
    if ($line -notmatch '^\s+(\S+\.dll)\s*$') { continue }
    $needed = $Matches[1]
    if ($needed -match '^(api-ms-|ext-ms-)' -or (Test-Path "$folder\$needed")) { continue }
    if ($needed -match '^(msvcp|vcruntime|concrt|vcomp|swift|Foundation|_Foundation)' -or
        -not (Test-Path "$env:SystemRoot\System32\$needed")) {
      throw "$($file.Name) needs $needed, which the package does not carry"
    }
  }
}

$zip = "$out\$name.zip"
# Windows' own bsdtar: Compress-Archive and .NET Framework write folders with backslashes, which
# other systems' unzippers take for part of the name.
& "$env:SystemRoot\System32\tar.exe" -a -c -f $zip -C $out $name
if ($LASTEXITCODE -ne 0) { throw "tar failed ($LASTEXITCODE)" }
$hash = (Get-FileHash $zip -Algorithm SHA256).Hash.ToLower()
[IO.File]::WriteAllText("$zip.sha256", "$hash  $name.zip`n")
Write-Host "Packed $zip ($([int]((Get-Item $zip).Length / 1MB)) MB) $hash"
