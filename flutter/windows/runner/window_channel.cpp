#include "window_channel.h"

#include <flutter/standard_method_codec.h>
#include <shellapi.h>
#include <shlobj.h>
#include <shobjidl.h>
#include <wrl/client.h>

#include <algorithm>
#include <cstdlib>
#include <string>
#include <utility>
#include <vector>

#include "title_bar.h"
#include "utils.h"

namespace {

using flutter::EncodableList;
using flutter::EncodableValue;
using Microsoft::WRL::ComPtr;

std::wstring Wide(const std::string& utf8) {
  if (utf8.empty()) return {};
  const int length = ::MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(),
                                           static_cast<int>(utf8.size()), nullptr, 0);
  std::wstring wide(length > 0 ? length : 0, L'\0');
  if (length > 0) {
    ::MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, utf8.data(),
                          static_cast<int>(utf8.size()), wide.data(), length);
  }
  return wide;
}

// Dart writes paths with either slash; the shell's calls read only backslashes.
std::wstring ShellPath(const std::string& utf8) {
  std::wstring path = Wide(utf8);
  std::replace(path.begin(), path.end(), L'/', L'\\');
  return path;
}

std::vector<std::string> Strings(const EncodableValue* arguments) {
  std::vector<std::string> strings;
  if (arguments == nullptr) return strings;
  if (const auto* list = std::get_if<EncodableList>(arguments)) {
    for (const auto& item : *list) {
      if (const auto* string = std::get_if<std::string>(&item)) strings.push_back(*string);
    }
  }
  return strings;
}

std::string String(const EncodableValue* arguments) {
  const auto* string = arguments == nullptr ? nullptr : std::get_if<std::string>(arguments);
  return string == nullptr ? std::string() : *string;
}

double Number(const EncodableValue& value) {
  if (const auto* number = std::get_if<double>(&value)) return *number;
  if (const auto* number = std::get_if<int32_t>(&value)) return *number;
  if (const auto* number = std::get_if<int64_t>(&value)) return static_cast<double>(*number);
  return 0;
}

bool Launch(HWND window, const std::wstring& target) {
  if (target.empty()) return false;
  const auto result = reinterpret_cast<INT_PTR>(
      ::ShellExecuteW(window, L"open", target.c_str(), nullptr, nullptr, SW_SHOWNORMAL));
  return result > 32;
}

// ShellExecute runs whatever it is given, so only web addresses go through as links.
bool OpenURL(HWND window, const std::string& url) {
  if (url.rfind("https://", 0) != 0 && url.rfind("http://", 0) != 0) return false;
  return Launch(window, Wide(url));
}

// Explorer opens the first file's folder with that folder's files selected.
void Reveal(const std::vector<std::string>& paths) {
  if (paths.empty()) return;
  const std::wstring first = ShellPath(paths.front());
  const std::wstring folder = first.substr(0, first.find_last_of(L'\\') + 1);
  PIDLIST_ABSOLUTE parent = ::ILCreateFromPathW(folder.c_str());
  if (parent == nullptr) return;
  std::vector<PIDLIST_ABSOLUTE> items;
  for (const auto& path : paths) {
    const std::wstring wide = ShellPath(path);
    if (wide.substr(0, wide.find_last_of(L'\\') + 1) != folder) continue;
    if (PIDLIST_ABSOLUTE item = ::ILCreateFromPathW(wide.c_str())) items.push_back(item);
  }
  ::SHOpenFolderAndSelectItems(parent, static_cast<UINT>(items.size()),
                               const_cast<PCIDLIST_ABSOLUTE*>(items.data()), 0);
  for (auto* item : items) ::ILFree(item);
  ::ILFree(parent);
}

// To the Recycle Bin. A file that cannot go there stays where it is: nothing is deleted outright.
bool Trash(HWND window, const std::string& path) {
  ComPtr<IFileOperation> operation;
  ComPtr<IShellItem> item;
  if (FAILED(::CoCreateInstance(CLSID_FileOperation, nullptr, CLSCTX_ALL,
                                IID_PPV_ARGS(&operation))) ||
      FAILED(::SHCreateItemFromParsingName(ShellPath(path).c_str(), nullptr,
                                           IID_PPV_ARGS(&item)))) {
    return false;
  }
  operation->SetOwnerWindow(window);
  operation->SetOperationFlags(FOFX_RECYCLEONDELETE | FOF_NOCONFIRMATION | FOF_NOERRORUI |
                               FOF_SILENT | FOFX_EARLYFAILURE | FOF_WANTNUKEWARNING);
  BOOL aborted = FALSE;
  return SUCCEEDED(operation->DeleteItem(item.Get(), nullptr)) &&
         SUCCEEDED(operation->PerformOperations()) &&
         SUCCEEDED(operation->GetAnyOperationsAborted(&aborted)) && !aborted;
}

// The sample photo sits in the engine's resources (main.cpp names the directory).
EncodableValue SamplePhoto() {
  wchar_t resources[MAX_PATH * 4];
  const DWORD capacity = static_cast<DWORD>(std::size(resources));
  const DWORD length = ::GetEnvironmentVariableW(L"FOTUFILM_RESOURCES", resources, capacity);
  if (length == 0 || length >= capacity) return EncodableValue();
  const std::wstring path = std::wstring(resources, length) + L"\\sample.png";
  if (::GetFileAttributesW(path.c_str()) == INVALID_FILE_ATTRIBUTES) return EncodableValue();
  return EncodableValue(Utf8FromUtf16(path.c_str()));
}

// `width` and `height` are Flutter's logical pixels, of the client area.
void SetContentSize(HWND window, double width, double height) {
  const UINT dpi = ::GetDpiForWindow(window);
  // What the frame adds is measured: this window has no title bar (title_bar.cpp).
  RECT frame, client;
  if (!::GetWindowRect(window, &frame) || !::GetClientRect(window, &client)) return;
  ::SetWindowPos(window, nullptr, 0, 0,
                 static_cast<int>(width * dpi / USER_DEFAULT_SCREEN_DPI) +
                     (frame.right - frame.left) - client.right,
                 static_cast<int>(height * dpi / USER_DEFAULT_SCREEN_DPI) +
                     (frame.bottom - frame.top) - client.bottom,
                 SWP_NOMOVE | SWP_NOZORDER | SWP_NOACTIVATE);
}

}  // namespace

std::unique_ptr<flutter::MethodChannel<EncodableValue>> RegisterWindowChannel(
    flutter::BinaryMessenger* messenger, HWND window, HWND content) {
  auto channel = std::make_unique<flutter::MethodChannel<EncodableValue>>(
      messenger, "fotufilm/window", &flutter::StandardMethodCodec::GetInstance());
  channel->SetMethodCallHandler(
      [window, content](const flutter::MethodCall<EncodableValue>& call,
               std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
        const std::string& method = call.method_name();
        const EncodableValue* arguments = call.arguments();
        if (method == "setTitle") {
          const std::string title = String(arguments);
          ::SetWindowTextW(window, title.empty() ? L"Fotufilm" : Wide(title).c_str());
          result->Success();
        } else if (method == "setContentSize") {
          const auto* size = arguments == nullptr ? nullptr : std::get_if<EncodableList>(arguments);
          if (size != nullptr && size->size() == 2) {
            SetContentSize(window, Number((*size)[0]), Number((*size)[1]));
          }
          result->Success();
        } else if (method == "startDrag") {
          StartWindowDrag(window, content);
          result->Success();
        } else if (method == "zoom") {
          ::PostMessageW(window, WM_SYSCOMMAND, ::IsZoomed(window) ? SC_RESTORE : SC_MAXIMIZE, 0);
          result->Success();
        } else if (method == "minimize") {
          ::PostMessageW(window, WM_SYSCOMMAND, SC_MINIMIZE, 0);
          result->Success();
        } else if (method == "close") {
          ::PostMessageW(window, WM_SYSCOMMAND, SC_CLOSE, 0);
          result->Success();
        } else if (method == "systemMenu") {
          result->Success();
          ShowSystemMenu(window);
        } else if (method == "takeOpenedFiles") {
          // Photographs given on the command line reach Dart as main's arguments.
          result->Success(EncodableValue(EncodableList()));
        } else if (method == "samplePhoto") {
          result->Success(SamplePhoto());
        } else if (method == "noteRecent") {
          for (const auto& path : Strings(arguments)) {
            ::SHAddToRecentDocs(SHARD_PATHW, ShellPath(path).c_str());
          }
          result->Success();
        } else if (method == "reveal") {
          Reveal(Strings(arguments));
          result->Success();
        } else if (method == "openFile") {
          result->Success(EncodableValue(Launch(window, ShellPath(String(arguments)))));
        } else if (method == "openURL") {
          result->Success(EncodableValue(OpenURL(window, String(arguments))));
        } else if (method == "trash") {
          EncodableList gone;
          for (const auto& path : Strings(arguments)) {
            if (Trash(window, path)) gone.emplace_back(path);
          }
          result->Success(EncodableValue(std::move(gone)));
        } else {
          result->NotImplemented();
        }
      });
  return channel;
}
