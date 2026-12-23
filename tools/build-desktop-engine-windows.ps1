# Builds fotufilm-engine.dll, the engine behind fotufilm.h, for Fotufilm Desktop on Windows. It
# develops through Vogel on Vulkan alone: no Halide is linked. Everything that does not depend on
# the platform (shaders, films, generated headers) comes ready from build\windows-assets
# (tools/prepare-windows-engine-assets.sh, run on a Mac or Linux).
#   tools\build-desktop-engine-windows.ps1 [-Arch x64|arm64] [-CodecRoot <vcpkg>\installed\x64-windows]
# Needs Visual Studio's C++ tools with the Windows SDK, and Swift for Windows with the target
# architecture's SDK. -VogelOnly stops after film-cli.exe, Vogel's command line; -VogelTests builds
# and runs film-engine's suites on this machine's Vulkan driver instead (-Suite picks some by name).
param(
  [ValidateSet('x64', 'arm64')] [string] $Arch = 'x64',
  [string] $CodecRoot = $env:FOTUFILM_CODEC_ROOT,
  [switch] $VogelOnly,
  [switch] $VogelTests,
  [string] $Suite = '.'
)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path "$PSScriptRoot\..").Path
Set-Location $root
$assets = "$root\build\windows-assets"
$out = "$root\build\engine"
$obj = "$out\obj"
$triple = @{ x64 = 'x86_64-unknown-windows-msvc'; arm64 = 'aarch64-unknown-windows-msvc' }[$Arch]
if (-not (Test-Path "$assets\Resources\vogel\full_catalog.ffpack")) {
  throw 'No build\windows-assets: run tools/prepare-windows-engine-assets.sh on a Mac or Linux and copy it here'
}
New-Item -Force -ItemType Directory $obj, "$out\bin" | Out-Null

function Run([string] $tool, [string[]] $arguments) {
  # Through a response file: a whole module's sources pass the command line's length limit.
  $response = "$obj\$([IO.Path]::GetFileNameWithoutExtension($tool)).rsp"
  $lines = $arguments | ForEach-Object { '"' + $_.Replace('\', '\\').Replace('"', '\"') + '"' }
  [IO.File]::WriteAllLines($response, [string[]] $lines)
  # Compilers warn on stderr, which must not end the script; the exit code says whether they failed.
  $ErrorActionPreference = 'Continue'
  & $tool "@$response" 2>&1 | ForEach-Object { Write-Host "$_" }
  if ($LASTEXITCODE -ne 0) { throw "$tool failed ($LASTEXITCODE)" }
}

# The Visual C++ environment for the target: headers, import libraries and link.exe.
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$vs = & $vswhere -latest -products * -property installationPath
if (-not $vs) { throw 'Visual Studio C++ tools are missing' }
$hostArch = if ($env:PROCESSOR_ARCHITECTURE -eq 'ARM64') { 'arm64' } else { 'amd64' }
$targetArch = @{ x64 = 'amd64'; arm64 = 'arm64' }[$Arch]
$vcvars = if ($hostArch -eq $targetArch) { $hostArch } else { "${hostArch}_$targetArch" }
cmd /c "`"$vs\VC\Auxiliary\Build\vcvarsall.bat`" $vcvars >nul && set" | ForEach-Object {
  if ($_ -match '^([^=]+)=(.*)$') { Set-Item "env:$($Matches[1])" $Matches[2] }
}

$cxx = @("--target=$triple", '-std=c++20', '-O2', '-gcodeview', '-fms-runtime-lib=dll',
  "-ffile-prefix-map=$root=Fotufilm", '-DNOMINMAX', '-DWIN32_LEAN_AND_MEAN', '-D_USE_MATH_DEFINES',
  '-D_CRT_SECURE_NO_WARNINGS')

# The C runtime as DLLs, the one Flutter's runner and Swift use.
$runtime = @('-Xlinker', '/NODEFAULTLIB:libcmt', '-lmsvcrt', '-lucrt', '-lvcruntime')

# Vogel (film-engine), as its CMakeLists.txt builds it with Vulkan on.
$vogel = @("-I$root\film-engine\include", "-I$assets\include", '-DFILM_ENABLE_VULKAN=1')
$newestHeader = (Get-ChildItem film-engine\include, "$assets\include\film" -Recurse -File |
  Measure-Object LastWriteTime -Maximum).Maximum
$vogelObjects = foreach ($source in Get-ChildItem film-engine\src -Recurse -Filter *.cpp) {
  if ($source.Name -match '^(webgpu_backend|vogel_wasm)\.cpp$') { continue }
  $object = "$obj\vogel-$($source.BaseName).obj"
  $flags = @()
  if ($source.Name -eq 'stock_json_import.cpp') { $flags += '-ffp-contract=off' }
  $built = if (Test-Path $object) { (Get-Item $object).LastWriteTime } else { [datetime]::MinValue }
  if ($built -lt $source.LastWriteTime -or $built -lt $newestHeader) {
    Write-Host "  $($source.Name)"
    Run 'clang++' ($cxx + $vogel + $flags + @('-c', $source.FullName, '-o', $object))
  }
  $object
}
if ($VogelOnly) {
  Run 'clang++' ($cxx + $vogel + @("$root\film-engine\tools\film_cli.cpp") + $vogelObjects +
    $runtime + @('-o', "$out\bin\film-cli.exe"))
  Write-Host "Built $out\bin\film-cli.exe"
  return
}

if ($VogelTests) {
  # The suites film-engine/CMakeLists.txt registers for Vulkan, with the same arguments.
  $open = "$assets\test_open_pack.ffpack"
  $full = "$assets\Resources\vogel\full_catalog.ffpack"
  $spirv = "$assets\Resources\vogel\shaders\spirv"
  $core = "$root\Sources\FotufilmCore"
  $tests = "$root\film-engine\tests"
  $suites = [ordered] @{
    phase0_foundation = @($open)
    phase1a_metal_gpu = @($open, $spirv, "$obj\phase1a_test.archive")
    phase2_print_and_scanner = @($open, $spirv)
    phase3_sessions_and_capi = @($open, $spirv)
    phase4_emulsion_grain = @($open, $spirv)
    phase5_print_tonemap = @($open, $spirv)
    runtime_stocks = @($full, $spirv, "$core\Stocks", "$tests\fixtures\custom_stocks")
    reversal_sota = @($full, $spirv)
    vogel_emulsion_optics = @($full, $spirv)
    light_leak = @($open, $spirv, "$tests\light_leak_reference.txt")
    phase6_hdr_print = @($open, $spirv)
    rpr3_bayes_upsampling = @($open, $spirv, "$core\Resources\rec2020-reflectance-prior.coeff",
      "$core\CameraProfiles\Sony_ILCE-7M4_380_780_5.json")
  }
  $failed = @()
  foreach ($name in @($suites.Keys) -match $Suite) {
    $program = "$out\bin\test_$name.exe"
    $extra = @()
    if ($name -eq 'phase3_sessions_and_capi') {
      $extra = @("$obj\test_capi_pure_c.obj")
      Run 'clang' @("--target=$triple", '-std=c99', '-O2', '-fms-runtime-lib=dll', '-Werror',
        '-D_CRT_SECURE_NO_WARNINGS',
        "-I$root\film-engine\include", '-c', "$tests\test_capi_pure_c.c", '-o', $extra[0])
    }
    Run 'clang++' ($cxx + $vogel + @("$tests\test_$name.cpp") + $extra + $vogelObjects + $runtime +
      @('-o', $program))
    $arguments = $suites[$name]
    $clock = [Diagnostics.Stopwatch]::StartNew()
    $ErrorActionPreference = 'Continue'
    & $program @arguments 2>&1 | ForEach-Object { "$_" } | Set-Content "$obj\test_$name.log"
    $code = $LASTEXITCODE
    $ErrorActionPreference = 'Stop'
    $verdict = if ($code -eq 0) { 'passed' } else { $failed += $name; "FAILED ($code)" }
    Write-Host ('{0,-26} {1}  {2:n0} s' -f $name, $verdict, $clock.Elapsed.TotalSeconds)
  }
  if ($failed) { throw "Failed: $($failed -join ', '); output in $obj\test_*.log" }
  return
}

if (-not $CodecRoot -or -not (Test-Path "$CodecRoot\include\libraw\libraw.h")) {
  throw 'Name the codec libraries with -CodecRoot (flutter/README.md lists them)'
}

# Vogel alone (FOTUFILM_VOGEL_ONLY), as on Android: Halide's entry points answer "not available".
$halideObjects = foreach ($name in 'FotufilmHalide', 'FotufilmTransport', 'FotufilmNegativeScan',
    'FotufilmFilmTileBuild') {
  $object = "$obj\halide-$name.obj"
  Run 'clang++' ($cxx + @('-DFOTUFILM_VOGEL_ONLY=1', "-I$root\Sources\FotufilmHalide\include",
    "-I$root\Sources\FotufilmHalide", '-c', "$root\Sources\FotufilmHalide\$name.cpp", '-o', $object))
  $object
}

# Photographs and stills, through LibRaw, lcms2, libjpeg, libpng, libtiff, libheif and OpenEXR.
$codecObjects = foreach ($source in Get-ChildItem Sources\CFotufilmCodecs -Filter *.cpp) {
  $object = "$obj\codecs-$($source.BaseName).obj"
  Run 'clang++' ($cxx + @("-I$root\Sources\CFotufilmCodecs\include", "-I$CodecRoot\include",
    "-I$CodecRoot\include\OpenEXR", "-I$CodecRoot\include\Imath",
    '-c', $source.FullName, '-o', $object))
  $object
}
$codecLibraries = Get-ChildItem "$CodecRoot\lib" -Filter *.lib |
  Where-Object { $_.Name -match '^(raw_r|lcms2|jpeg|libpng16|tiff|heif|OpenEXR-|OpenEXRCore-|Imath-|Iex-|IlmThread-)' } |
  ForEach-Object FullName

$map = "$obj\module.modulemap"
$slashed = $root.Replace('\', '/')
[IO.File]::WriteAllText($map, @"
module CFotufilmHost {
  header "$slashed/Sources/CFotufilmHost/include/fotufilm.h"
  export *
}
module CFilmEngineVogel {
  header "$slashed/film-engine/include/film/capi/film_capi.h"
  export *
}
"@)

# One module, as on the Mac and Linux.
$swiftSources = foreach ($module in 'FotufilmCore', 'FotufilmImaging', 'FotufilmEditModel',
    'FotufilmStockMatch', 'FotufilmPlugins', 'FotufilmUpdate', 'FotufilmHost') {
  Get-ChildItem "Sources\$module" -Filter *.swift | ForEach-Object FullName
}
$flavour = if ($env:FOTUFILM_SOURCE_BUILD -eq '0') { @() } else { @('-D', 'FOTUFILM_SOURCE_BUILD') }
Run 'swiftc' (@('-target', $triple, '-swift-version', '5', '-O', '-whole-module-optimization',
  '-parse-as-library', '-module-name', 'FotufilmHost', '-emit-object',
  '-D', 'FOTUFILM_VOGEL_ENABLED', '-D', 'FOTUFILM_VOGEL_ONLY', '-file-prefix-map', "$root=Fotufilm",
  "-I$root\Sources\FotufilmHalide\include", "-I$root\film-engine\include",
  '-Xcc', "-fmodule-map-file=$map",
  '-Xcc', "-fmodule-map-file=$root\Sources\CFotufilmCodecs\include\module.modulemap") +
  $flavour + $swiftSources + @('-o', "$obj\FotufilmHost.obj"))

# The DLL exports the C interface alone.
$names = [regex]::Matches([IO.File]::ReadAllText("$root\Sources\CFotufilmHost\include\fotufilm.h"),
  '\b(fotufilm_[a-z0-9_]*)\(') | ForEach-Object { $_.Groups[1].Value } | Sort-Object -Unique
[IO.File]::WriteAllLines("$obj\fotufilm-engine.def", [string[]] (@('EXPORTS') + $names))

Run 'swiftc' (@('-target', $triple, '-emit-library', "$obj\FotufilmHost.obj") + $vogelObjects +
  $halideObjects + $codecObjects + $codecLibraries +
  @('-Xlinker', "/DEF:$obj\fotufilm-engine.def", '-Xlinker', '/OPT:REF',
    '-Xlinker', "/IMPLIB:$obj\fotufilm-engine.lib", '-o', "$out\bin\fotufilm-engine.dll"))

if (Test-Path "$out\Resources") { Remove-Item -Recurse "$out\Resources" }
Copy-Item -Recurse "$assets\Resources" "$out\Resources"
Copy-Item "$CodecRoot\bin\*.dll" "$out\bin\"

# Swift's runtime for the target, which its installer carries as a merge module: a cabinet whose
# members are named by keys of the module's File table.
$swiftc = (Get-Command swiftc).Source
$version = [regex]::Match($swiftc, 'Toolchains\\([0-9.]+)').Groups[1].Value
$module = "$($swiftc -replace '\\Toolchains\\.*', '')\Redistributables\$version\rtl.shared.$targetArch.msm"
$runtimeFiles = "$obj\swift-runtime-$targetArch-$version"
if (-not (Test-Path "$runtimeFiles\done")) {
  New-Item -Force -ItemType Directory "$runtimeFiles\cab" | Out-Null
  function Invoke-Com($object, $name, $kind, $values) {
    $object.GetType().InvokeMember($name, $kind, $null, $object, $values)
  }
  $installer = New-Object -ComObject WindowsInstaller.Installer
  $database = Invoke-Com $installer 'OpenDatabase' 'InvokeMethod' @($module, 0)
  function Read-Rows($query, $read) {
    $view = Invoke-Com $database 'OpenView' 'InvokeMethod' @($query)
    Invoke-Com $view 'Execute' 'InvokeMethod' $null | Out-Null
    while ($record = Invoke-Com $view 'Fetch' 'InvokeMethod' $null) { & $read $record }
    Invoke-Com $view 'Close' 'InvokeMethod' $null | Out-Null
  }
  Read-Rows "SELECT ``Data`` FROM ``_Streams`` WHERE ``Name``='MergeModule.CABinet'" {
    param($record)
    $size = Invoke-Com $record 'DataSize' 'GetProperty' @(1)
    # msiReadStreamAnsi: one character a byte, in the system's ANSI code page.
    $text = Invoke-Com $record 'ReadStream' 'InvokeMethod' @(1, $size, 2)
    [IO.File]::WriteAllBytes("$runtimeFiles\runtime.cab", [Text.Encoding]::Default.GetBytes($text))
  }
  expand.exe "$runtimeFiles\runtime.cab" '-F:*' "$runtimeFiles\cab" | Out-Null
  if ($LASTEXITCODE -ne 0) { throw "Could not unpack $module" }
  Read-Rows 'SELECT `File`, `FileName` FROM `File`' {
    param($record)
    $key = Invoke-Com $record 'StringData' 'GetProperty' @(1)
    $name = ((Invoke-Com $record 'StringData' 'GetProperty' @(2)) -split '\|')[-1]
    if ($name -like '*.dll') { Copy-Item "$runtimeFiles\cab\$key" "$runtimeFiles\$name" }
  }
  Set-Content "$runtimeFiles\done" $version
}
Copy-Item "$runtimeFiles\*.dll" "$out\bin\"
# The Visual C++ runtime, app-local, so nothing has to be installed first.
Copy-Item "$vs\VC\Redist\MSVC\*\$Arch\Microsoft.VC*.CRT\*.dll" "$out\bin\"
Write-Host "Built $out\bin\fotufilm-engine.dll"
