# Fotufilm editor

The shared cross-platform darkroom UI built with Flutter—powering Fotufilm Desktop on macOS and Linux, the Android app, and the WebGPU browser editor from a single codebase. For end-user workflows, see [How to use](../docs/how-to-use.html) and [Documentation](../docs/documentation.html).

- **Desktop:** the engine (`libfotufilm`, `Sources/CFotufilmHost/include/fotufilm.h`) is called
  through `dart:ffi` on its own isolate. Developed pictures are written straight into platform
  textures through the engine's presenter, so no image is encoded on the way to the screen.
- **Android:** the same engine and `dart:ffi` calls, cross-compiled for arm64. Developed pictures
  come back as pixels rather than through a presenter.
- **Browser:** the UI is compiled to WebAssembly and calls the WASM and WebGPU engine in `web/src`
  through `web/src/flutter-bridge.js`, which answers the same host calls the native engine does.

It builds with Flutter 3.50 or newer, the version CI uses. On desktop and Android, Flutter
draws through Impeller: Metal on macOS, OpenGL ES on Linux, and Vulkan or OpenGL ES on Android.

## Layout

Each feature keeps its state and actions in one model file and its UI in its own files. The
`EditorModel` attaches the features, and a few registries let them plug in without touching
each other.

| Path | What it holds |
| --- | --- |
| `lib/app/` | The window: workspace layout, commands (one list for the macOS menu bar, its native menu, and Ctrl shortcuts elsewhere), keyboard dispatch, the host window's services |
| `lib/model/editor.dart` | The open photographs and their histories, the panels, the view, and the features it attaches |
| `lib/model/renderer.dart` | What the engine develops and when: the shown picture, the magnified detail, and background thumbnails for rows on screen |
| `lib/model/<feature>.dart` | One file per feature: crop, selective, pipeline, negatives, lens, print frame, band sets, edit history, presets, kept edits, Auto Adjust, film suggestions, export, photos another app sends and takes back (`round_trip.dart`), another app's panel on a photograph (`panel_session.dart`), video, the photo library and strip, a camera tethered for scanning film (`scan_session.dart`), the phone's gallery, settings, film packs, plug-ins, updates, panel layout, the previous desktop app's profile brought over once (`cef_profile/`) |
| `lib/engine/` | The engine connection (`engine.dart`): native (`dart:ffi` isolate) and browser (JS bridge); the native presenter channel |
| `lib/ui/theme/` | Colours, every size and space (`metrics.dart`), type |
| `lib/ui/kit/` | Spectrum-style controls: buttons, fields, sliders, menus, popovers |
| `lib/ui/inspector/` | The inspector shell, `panels.dart` (which sections each panel shows) and one file per panel or section |
| `lib/ui/workspace/` | Toolbar, film library, viewer and `viewer_tools.dart` (the canvas tools' overlays), photo strip, histogram, dialogs, the photo library (`library/`) |
| `lib/ui/phone/` | The phone's layout: the editor with its docked sheet and bar of groups, the films, and the gallery the app opens on |
| `lib/debug/` | The scripted-check driver, with a file of commands per area |
| `macos/Runner/` | The presenter (IOSurface-backed textures), its Metal colour conversion, the native menu and the window's services |

Features plug in through:

- `Panel` (`model/editor.dart`) and `ui/inspector/panels.dart`: the inspector's tabs and canvas tools.
- `EditorModel.renderOptionSources`: what the shown picture's develops carry beyond the edit
  (`cropMode`, `stage`, `difference`, `showMask`, `printFrame`, video time).
- `EditorModel.editListeners`: every change to a photograph's history.
- `ui/workspace/viewer_tools.dart`: overlays over the photograph.
- `AppSettings` (`model/settings.dart`): preferences and remembered things, kept on the device.

## Building on macOS

```sh
flutter/build.sh                    # build/flutter-host/Fotufilm.app, with the engine and plug-ins
```

It builds the engine (`tools/build-desktop-engine.sh`) and the Resolve, Final Cut and Lightroom
Classic plug-ins (`--no-plugins` leaves them out), then the app; `FLUTTER` names the flutter tool. A source build
is an app of its own (`com.muastudio.fotufilm.source`, no release feed); an official build
(`FOTUFILM_SOURCE_BUILD=0`) takes the Mac app's identity and feed, so it replaces the installed
app in place. To iterate on the UI alone:

```sh
cd flutter
tool/prepare.sh                     # stages the control catalogue, glyphs and fonts
flutter build macos --release
```

The Xcode build bundles the engine from `../build/engine`; set `FOTUFILM_ENGINE_BUILD` to use
another `tools/build-desktop-engine.sh` output. `FOTUFILM_APPEARANCE=light|dark` overrides the system
appearance.

## Building for the browser

```sh
cd flutter
tool/build-web.sh                   # build/web: the UI as WebAssembly, engine/bridge.js beside it
node tool/serve-web.mjs --assets <a browser build's web/public>
```

The bridge fetches the engine's runtime assets (its WASM modules and film packs, built by
`tools/build-wasm.sh`) from `engine/`; `serve-web.mjs` serves them from `--assets` without
copying. Deploying copies them to `engine/` beside the build. `?FOTUFILM_APPEARANCE=dark` in the
page's address overrides the system appearance. The browser engine needs WebGPU. Flutter's loader
keeps the WebAssembly build to Chromium by default; `web/flutter_bootstrap.js` lets Safari and
Firefox run it too, and a browser without what it needs still gets the JavaScript build.

## Scripted checks

With `FOTUFILM_DRIVER_DIR=<dir>` set, the app reads commands from `<dir>/commands`, one JSON object
a line, and answers in `<dir>/log`. The commands drive every feature (opening, films, panels, the
canvas tools, negatives, editing, export, the library, a scan session, the gallery, video, menus
and keys), take
snapshots, and time opening, films and slider drags; see `lib/debug/driver.dart` and the files
beside it. `FOTUFILM_EXPORT_DIR` saves exports there without asking. `FOTUFILM_PHONE=1` gives any
window the phone's layout, and `FOTUFILM_GALLERY_DIR` names a folder for its gallery, so both can
be checked on a desk.
`FOTUFILM_TETHER_SIMULATOR=1` adds a simulated camera to a scan session's cameras, with a live
view that sharpens and blurs as its focus is driven and a picture to capture, so the session can
be checked without one.
`FOTUFILM_TETHER_ADDRESS=host[:port]` names the one place a camera on the network is looked for,
instead of the cameras that announce themselves; the engine's tether tests have a camera that
answers on a port of this computer (`NetworkNikon`).

## Building on Linux

```sh
tools/build-desktop-engine-linux.sh             # build/engine/libfotufilm.so and its resources
(cd flutter && flutter build linux --release)   # build/linux/x64/release/bundle
flutter/tool/package-appimage.sh                # build/appimage/Fotufilm-<version>-x86_64.AppImage
```

Use Flutter 3.50.1 or newer: 3.50.0 draws only a quarter of the window on NVIDIA cards, and the build
stops on it.

The engine library is the Swift engine with its runtime linked in, and the desktop graph compiled
ahead of time for CUDA and for Vulkan (`tools/generate-halide-aot-linux.sh`, which needs a Halide
build with both backends and the Vulkan patches in `HALIDE_ROOT`). `tools/build-halide-linux.sh`
builds that Halide from the pinned `third_party/Halide` into `build/halide-linux-install`, patching
a copy so the submodule stays clean; it needs LLVM, Clang and LLD 21 or newer with their CMake
files and the Vulkan headers (on Fedora: `llvm-devel clang-devel lld-devel vulkan-headers
zlib-ng-compat-devel libxml2-devel libffi-devel`). When the app starts, Halide develops on
CUDA where an NVIDIA driver answers and on Vulkan on any other GPU; `FOTUFILM_GPU_DEVICE=cuda` or
`vulkan` chooses instead.

Vogel, the engine the app opens with, is linked into the same library and runs on Vulkan 1.1 on any
GPU, through the driver's own loader (`libvulkan.so.1`). The script configures it in
`film-engine/build` the first time and stops if it cannot build it; `FOTUFILM_DISABLE_VOGEL=1`
leaves it out. It needs `slangc` ([Slang](https://github.com/shader-slang/slang/releases), on the
`PATH` or under `SLANG_ROOT`) and, on Ubuntu, `apt install cmake flatbuffers-compiler
libflatbuffers-dev libvulkan-dev python3-numpy`. On a machine where Vogel cannot start, the app goes
back to Halide.

A Swift toolchain without a static runtime (no `lib/swift_static`, as with Fedora's `swift-lang`)
links the system's Swift libraries instead. That engine runs on the machine that built it, but not
elsewhere, so `package-appimage.sh` refuses it: install the build in place, or pack the AppImage
with a toolchain from swift.org. `FOTUFILM_SWIFT_STDLIB=static` or `dynamic` chooses explicitly.

The engine opens, scans and exports stills through the system's codec libraries
(`Sources/CFotufilmCodecs`). On Ubuntu: `apt install libjpeg-turbo8-dev libpng-dev libtiff-dev
libraw-dev liblcms2-dev libopenexr-dev libheif-dev`, with `libheif-plugin-libde265` and
`libheif-plugin-x265` for HEIC at run time. Packing the AppImage needs the first of them, which the
image carries so that HEIC photographs open whatever libheif the system has. The AppImage carries libjpeg-turbo 3 rather than the
build host's libjpeg, because the system's libtiff binds to the carried copy and newer
distributions build libtiff against libjpeg-turbo 3; `tools/build-libjpeg-turbo-linux.sh` builds it
from the pinned release when the image is packed, which needs `cmake` and `nasm`. Packing also
needs `patchelf`, which points each carried library at the others in the image. Movies go
through the system's FFmpeg (`Sources/CFotufilmVideo`), opened at run time rather than linked or
bundled. The engine works with FFmpeg 6, 7 and 8, whose headers `tools/fetch-ffmpeg-headers.sh`
downloads from FFmpeg's releases, and a machine with none of them runs with video off.

The OFX plugin (`resolve/build-linux.sh`) rides along in the AppImage when it has been built, and
`Fotufilm-<version>-x86_64.AppImage --install-ofx-plugin` installs it for DaVinci Resolve.

## Building for Android

```sh
flutter/build-android.sh              # build/flutter-host/Fotufilm.apk
flutter/build-android.sh --appbundle  # build/flutter-host/Fotufilm.aab, for Google Play
```

The engine is the Linux desktop engine cross-compiled for 64-bit ARM phones on Android 9 and later
(`tools/build-android-engine.sh`), with Vogel alone: no Halide is built or linked, and Settings
has no engine to choose. The Swift engine is built by a swift.org toolchain and its matching Swift SDK for
Android (`SWIFT_TOOLCHAIN`, `SWIFT_SDK`, set up against the NDK by the SDK's own
`scripts/setup-android-sdk.sh`, which the build runs when the SDK points at another NDK). The NDK is
`ANDROID_NDK_HOME`, or the newest under `ANDROID_HOME/ndk`.

Vogel is linked into the same library and runs on Vulkan 1.1; its shaders go in with the films. It
needs CMake, `flatc` with its headers and `slangc` on the build machine, as on Linux. On a phone
whose GPU cannot run Vogel, the app says so when it opens.

The codecs have no system copy to call on Android: `tools/build-android-codecs.sh` builds LibRaw,
lcms2, libjpeg-turbo, libpng, libtiff, libheif with libde265 and OpenEXR as static libraries linked
into the engine, and FFmpeg (LGPL, with Android's MediaCodec) as shared libraries the app carries,
into `FOTUFILM_ANDROID_DEPS` (default `build/android-deps`). `build-android.sh` runs it once.

LibRaw develops camera RAW files. A build can carry a decoder of its own: a library that exports the
interface in [`fotufilm_raw.h`](../Sources/CFotufilmHost/include/fotufilm_raw.h), named by
`FOTUFILM_RAW_DECODER`. It is given LibRaw's white balance, colour matrix, brightness and frame, so the
pictures match, and LibRaw develops the files it leaves.

The Swift runtime and FFmpeg go into the APK beside `libfotufilm.so`, and the films and camera
profiles as assets, which the app unpacks before the engine opens its library
(`android/app/src/main/kotlin/.../EngineResources.kt`). A bare `flutter build apk` is a source
build, `com.muastudio.fotufilm.flutter`; an official one (`FOTUFILM_SOURCE_BUILD=0`) takes the
Android app's identity. `FOTUFILM_ANDROID_KEYSTORE`, with `FOTUFILM_ANDROID_KEYSTORE_PASSWORD`,
`FOTUFILM_ANDROID_KEY_ALIAS` and `FOTUFILM_ANDROID_KEY_PASSWORD`, signs a release; without it the app
is signed with the debug keys.

On a phone the app opens on its gallery (`lib/model/gallery.dart`): a photograph joins once it is
edited and a scanned negative as it opens, each copied into the app's own files with its developed
picture, and negatives can be filed in rolls. Its editor shows one photograph at a time, without
the photo strip. The app comes back to the photograph it was closed on, and Back leaves the editor
for the gallery. A tablet has the desktop's layout and no gallery. Movies export as H.264 and 10-bit
HEVC where the phone has the encoder, and as ProRes. Exporting HEIC and the desktop's photo library
are not there yet on Android.

## Windows (in progress)

The app builds for Windows 10 and 11 on x64 and develops through Vogel on Vulkan alone; there is no
Halide engine in it. Photographs, scans, stills, thumbnails and print frames work. Movies, the clipboard, tethered
cameras, film packs, plug-ins and updates are not wired up yet.

1. On a Mac or Linux, with slangc, flatc, Python and Node:
   `VULKAN_HEADERS=…/include tools/prepare-windows-engine-assets.sh`, then copy the checkout to the
   Windows machine with `build/windows-assets` and `flutter/assets/generated`.
2. On Windows, install Visual Studio's C++ tools with the Windows 11 SDK, Swift 6.4 or later, Flutter
   3.50 or later, and the codec libraries through vcpkg:
   `vcpkg install --triplet x64-windows-release libraw lcms libjpeg-turbo libpng tiff "libheif[core,libde265]" openexr`
3. `tools\build-desktop-engine-windows.ps1 -CodecRoot <vcpkg>\installed\x64-windows-release`
4. In `flutter`: `flutter build windows --release`

`tools\build-desktop-engine-windows.ps1 -VogelTests` builds and runs the engine's own test suites on the
machine's Vulkan driver. It needs no codecs.

5. `flutter\tool\package-windows.ps1 -CodecRoot <vcpkg>\installed\x64-windows-release -Label alpha.1`
   packs it as one zip with the licences of what it carries, and a SHA-256. It is not signed.

The app is the folder `build\windows\x64\runner\Release`. It needs a Vulkan 1.1 driver. Vogel refuses
software drivers unless `FILM_VULKAN_ALLOW_SOFTWARE=1`; Mesa's lavapipe also needs
`GALLIUM_OVERRIDE_CPU_CAPS=sse4.1` when Windows on ARM emulates x64.

## Windows and Linux releases

[Windows and Linux packages](../.github/workflows/desktop-release.yml) builds both packages on
GitHub's runners, then starts each on a machine that built nothing and develops a photograph with it
(`tool/try-package.py`). On GitHub, open Actions → Windows and Linux packages → Run workflow on
`main`, with the release's tag (`v2.0-beta.7`, or `v2.0`) and a build number higher than every
earlier release's. Or:

```sh
gh workflow run desktop-release.yml -f tag=v2.0-beta.7 -f build=1062
```

The packages and their checksums go to the draft release of that tag, made if it isn't there, for
the Mac's files and the notes to join. Publishing stays a step of its own, and a release that is
already published is left alone. The runners have no graphics card: try the packages on real ones
before publishing.

It runs only when started by hand. Without a tag, on any branch, it builds and tries the packages
without making a release, such as before merging a change to packaging. The Linux kernels are cached
until their sources change or go a week unused, and a branch can use the ones built on `main`. A run
takes about 15 minutes with them and an hour and a half without.

Each run also keeps a `store-package`, the same Windows app as an MSIX
(`tool/package-windows-store.ps1`) for the Microsoft Store, which signs it. Its names come from the
repository variables `STORE_IDENTITY_NAME`, `STORE_IDENTITY_PUBLISHER` and
`STORE_PUBLISHER_DISPLAY_NAME`, as Partner Center's Product identity page gives them; without them
it is a test package. Upload it in Partner Center. It isn't added to the GitHub release.
