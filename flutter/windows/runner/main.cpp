// Fotufilm on Windows: the Flutter editor (lib/) in a Win32 window, and the engine beside it.
// Everything the app reads sits in its folder:
//
//   fotufilm.exe   this program          fotufilm-engine.dll   the engine, with Swift's runtime DLLs
//   data\          Flutter's assets      resources\            films, camera profiles, Vogel's shaders
#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <windows.h>

#include <algorithm>
#include <string>

#include "flutter_window.h"
#include "utils.h"

namespace {

// Set for this process unless the environment already names one, through the C runtime so getenv
// sees it as well as the system's calls.
void SetDefault(const wchar_t* name, const std::wstring& value) {
  if (::GetEnvironmentVariableW(name, nullptr, 0) == 0) _wputenv_s(name, value.c_str());
}

// The engine finds its films and camera profiles here (FilmStockPack, BundledCameraProfiles).
void NameResources() {
  std::wstring path(32768, L'\0');
  path.resize(::GetModuleFileNameW(nullptr, path.data(), static_cast<DWORD>(path.size())));
  const std::wstring resources = path.substr(0, path.find_last_of(L'\\')) + L"\\resources";
  SetDefault(L"FOTUFILM_RESOURCES", resources);
  SetDefault(L"FOTUFILM_STOCKS", resources + L"\\Stocks");
}

}  // namespace

int APIENTRY wWinMain(_In_ HINSTANCE instance, _In_opt_ HINSTANCE prev,
                      _In_ wchar_t *command_line, _In_ int show_command) {
  // Attach to console when present (e.g., 'flutter run') or create a
  // new console when running with a debugger.
  if (!::AttachConsole(ATTACH_PARENT_PROCESS) && ::IsDebuggerPresent()) {
    CreateAndAttachConsole();
  }

  // Initialize COM, so that it is available for use in the library and/or
  // plugins.
  ::CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

  NameResources();

  flutter::DartProject project(L"data");

  std::vector<std::string> command_line_arguments =
      GetCommandLineArguments();

  project.set_dart_entrypoint_arguments(std::move(command_line_arguments));

  FlutterWindow window(project);
  Win32Window::Point origin(10, 10);
  // The usual size, or what the screen has room for beside the taskbar (in logical pixels, as
  // Create scales them).
  Win32Window::Size size(1440, 900);
  RECT work{};
  if (::SystemParametersInfoW(SPI_GETWORKAREA, 0, &work, 0)) {
    const UINT dpi = ::GetDpiForSystem();
    const auto room = [dpi](LONG pixels) {
      return static_cast<unsigned int>(::MulDiv(pixels, USER_DEFAULT_SCREEN_DPI, dpi)) - 20;
    };
    size.width = std::min(size.width, room(work.right - work.left));
    size.height = std::min(size.height, room(work.bottom - work.top));
  }
  if (!window.Create(L"Fotufilm", origin, size)) {
    return EXIT_FAILURE;
  }
  window.SetQuitOnClose(true);

  ::MSG msg;
  while (::GetMessage(&msg, nullptr, 0, 0)) {
    ::TranslateMessage(&msg);
    ::DispatchMessage(&msg);
  }

  ::CoUninitialize();
  return EXIT_SUCCESS;
}
