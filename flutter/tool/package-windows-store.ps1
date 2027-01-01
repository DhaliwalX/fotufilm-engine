# Packs the folder flutter\tool\package-windows.ps1 made as an MSIX for the Microsoft Store. The Store
# signs it again with its own certificate, so none is needed to submit it.
#   flutter\tool\package-windows-store.ps1 [-Name ...] [-Publisher CN=...] [-PublisherName ...]
# The three names are the app's Product identity in Partner Center. Without them the package is a
# test one, which the Store refuses.
param(
  [string] $Name,
  [string] $Publisher,
  [string] $PublisherName
)
$ErrorActionPreference = 'Stop'
if (-not ($Name -and $Publisher -and $PublisherName)) {
  if ($Name -or $Publisher -or $PublisherName) { throw 'Give all three of the Store''s names, or none' }
  $Name, $Publisher, $PublisherName = 'Fotufilm.Test', 'CN=Fotufilm Test', 'Fotufilm Test'
}
$root = (Resolve-Path "$PSScriptRoot\..\..").Path
$built = Get-ChildItem "$root\build\windows-package" -Directory -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $built) { throw 'No packed app: run flutter\tool\package-windows.ps1' }
$out = "$root\build\windows-store"
$folder = "$out\package"
if (Test-Path $out) { Remove-Item -Recurse -Force $out }
New-Item -ItemType Directory "$folder\Assets" | Out-Null
Copy-Item -Recurse "$($built.FullName)\*" $folder

# The Store keeps the version's fourth part for itself. Each build raises the third.
$settings = [IO.File]::ReadAllText("$root\version.env")
$marketing = [regex]::Match($settings, 'MARKETING_VERSION=(\d+\.\d+)').Groups[1].Value
$build = [regex]::Match($settings, 'CURRENT_PROJECT_VERSION=(\d+)').Groups[1].Value
$version = "$marketing.$build.0"

# The icon's own small sizes as they are drawn, and the tiles scaled from its largest.
Add-Type -AssemblyName System.Drawing
$icon = [IO.File]::ReadAllBytes("$root\flutter\windows\runner\resources\app_icon.ico")
$frames = @{}
for ($i = 0; $i -lt [BitConverter]::ToUInt16($icon, 4); $i++) {
  $entry = 6 + 16 * $i
  $width = if ($icon[$entry]) { [int] $icon[$entry] } else { 256 }
  $png = New-Object byte[] ([BitConverter]::ToInt32($icon, $entry + 8))
  [Array]::Copy($icon, [BitConverter]::ToInt32($icon, $entry + 12), $png, 0, $png.Length)
  $frames[$width] = $png
}
foreach ($size in 16, 24, 32, 48, 256) {
  foreach ($form in '', '_altform-unplated', '_altform-lightunplated') {
    [IO.File]::WriteAllBytes("$folder\Assets\Square44x44Logo.targetsize-$size$form.png", $frames[$size])
  }
}
$largest = [Drawing.Image]::FromStream((New-Object IO.MemoryStream (, [byte[]] $frames[256])))
$scaled = @{ 'StoreLogo.scale-100' = 50; 'StoreLogo.scale-200' = 100; 'Square44x44Logo.scale-100' = 44
  'Square44x44Logo.scale-200' = 88; 'Square150x150Logo.scale-100' = 150; 'Square150x150Logo.scale-150' = 225 }
foreach ($logo in $scaled.Keys) {
  $tile = New-Object Drawing.Bitmap $scaled[$logo], $scaled[$logo]
  $canvas = [Drawing.Graphics]::FromImage($tile)
  $canvas.InterpolationMode = 'HighQualityBicubic'
  $canvas.PixelOffsetMode = 'HighQuality'
  $canvas.DrawImage($largest, 0, 0, $scaled[$logo], $scaled[$logo])
  $canvas.Dispose()
  $tile.Save("$folder\Assets\$logo.png", [Drawing.Imaging.ImageFormat]::Png)
  $tile.Dispose()
}

$escaped = @($Name, $Publisher, $PublisherName) | ForEach-Object { [Security.SecurityElement]::Escape($_) }
[IO.File]::WriteAllText("$folder\AppxManifest.xml", @"
<?xml version="1.0" encoding="utf-8"?>
<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10"
  xmlns:uap="http://schemas.microsoft.com/appx/manifest/uap/windows10"
  xmlns:uap3="http://schemas.microsoft.com/appx/manifest/uap/windows10/3"
  xmlns:desktop="http://schemas.microsoft.com/appx/manifest/desktop/windows10"
  xmlns:rescap="http://schemas.microsoft.com/appx/manifest/foundation/windows10/restrictedcapabilities"
  IgnorableNamespaces="uap uap3 desktop rescap">
  <Identity Name="$($escaped[0])" Publisher="$($escaped[1])" Version="$version" ProcessorArchitecture="x64" />
  <Properties>
    <DisplayName>Fotufilm</DisplayName>
    <PublisherDisplayName>$($escaped[2])</PublisherDisplayName>
    <Logo>Assets\StoreLogo.png</Logo>
  </Properties>
  <Dependencies>
    <TargetDeviceFamily Name="Windows.Desktop" MinVersion="10.0.17763.0" MaxVersionTested="10.0.26100.0" />
  </Dependencies>
  <Resources>
    <Resource Language="en-us" />
  </Resources>
  <Applications>
    <Application Id="Fotufilm" Executable="fotufilm.exe" EntryPoint="Windows.FullTrustApplication">
      <uap:VisualElements DisplayName="Fotufilm" Description="Develop photographs through real film"
        BackgroundColor="transparent" Square150x150Logo="Assets\Square150x150Logo.png"
        Square44x44Logo="Assets\Square44x44Logo.png" />
      <Extensions>
        <uap3:Extension Category="windows.appExecutionAlias" Executable="fotufilm.exe"
          EntryPoint="Windows.FullTrustApplication">
          <uap3:AppExecutionAlias>
            <desktop:ExecutionAlias Alias="fotufilm.exe" />
          </uap3:AppExecutionAlias>
        </uap3:Extension>
      </Extensions>
    </Application>
  </Applications>
  <Capabilities>
    <rescap:Capability Name="runFullTrust" />
  </Capabilities>
</Package>
"@)

$sdk = Get-ChildItem "${env:ProgramFiles(x86)}\Windows Kits\10\bin\10.*\x64\makeappx.exe" |
  Sort-Object { [version] $_.Directory.Parent.Name } | Select-Object -Last 1
if (-not $sdk) { throw "The Windows SDK's packaging tools are missing" }
function Run([string] $tool) {
  $ErrorActionPreference = 'Continue'
  $said = & "$($sdk.DirectoryName)\$tool" @args 2>&1 | ForEach-Object { "$_" }
  if ($LASTEXITCODE -ne 0) { throw "$tool failed ($LASTEXITCODE)`n$($said -join "`n")" }
}
# The index through which Windows picks the logo for a size.
Run makepri.exe createconfig /cf "$out\priconfig.xml" /dq en-US /o
# One index, not one a scale for bundles to split.
$config = [xml] (Get-Content -Raw "$out\priconfig.xml")
$packaging = $config.SelectSingleNode('//packaging')
if ($packaging) { $packaging.ParentNode.RemoveChild($packaging) | Out-Null }
$config.Save("$out\priconfig.xml")
Run makepri.exe new /pr $folder /cf "$out\priconfig.xml" /mn "$folder\AppxManifest.xml" /of "$folder\resources.pri" /o
$package = "$out\Fotufilm-Store-x86_64.msix"
Run makeappx.exe pack /d $folder /p $package /o
Write-Host "Packed $package ($version, $Name)"
