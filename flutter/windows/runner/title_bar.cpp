#include "title_bar.h"

#include <commctrl.h>
#include <windowsx.h>

namespace {

// How far inside its edge a window is resized from.
int ResizeBorder(HWND window) {
  const UINT dpi = ::GetDpiForWindow(window);
  return ::GetSystemMetricsForDpi(SM_CYSIZEFRAME, dpi) +
         ::GetSystemMetricsForDpi(SM_CXPADDEDBORDER, dpi);
}

bool OnTopEdge(HWND window, LPARAM lparam) {
  RECT frame;
  return !::IsZoomed(window) && ::GetWindowRect(window, &frame) &&
         GET_Y_LPARAM(lparam) < frame.top + ResizeBorder(window) / 2;
}

// Flutter's view reaches the window's top edge, where the frame has no border left of its own;
// there it lets the pointer through to the window, which resizes.
LRESULT CALLBACK ContentProc(HWND content, UINT message, WPARAM wparam, LPARAM lparam,
                             UINT_PTR id, DWORD_PTR) {
  if (message == WM_NCHITTEST && OnTopEdge(::GetAncestor(content, GA_ROOT), lparam)) {
    return HTTRANSPARENT;
  }
  if (message == WM_NCDESTROY) ::RemoveWindowSubclass(content, ContentProc, id);
  return ::DefSubclassProc(content, message, wparam, lparam);
}

}  // namespace

void RemoveTitleBar(HWND window, HWND content) {
  ::SetWindowSubclass(content, ContentProc, 1, 0);
  ::SetWindowPos(window, nullptr, 0, 0, 0, 0,
                 SWP_FRAMECHANGED | SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
}

std::optional<LRESULT> HandleTitleBarMessage(HWND window, UINT message, WPARAM wparam,
                                             LPARAM lparam) {
  switch (message) {
    case WM_NCCALCSIZE: {
      if (!wparam) return std::nullopt;
      // The system's frame on the left, right and bottom, and none on top. A maximised window
      // reaches past the screen by its border, so its top comes back in by as much.
      auto& client = reinterpret_cast<NCCALCSIZE_PARAMS*>(lparam)->rgrc[0];
      const LONG top = client.top;
      const LRESULT result = ::DefWindowProcW(window, message, wparam, lparam);
      if (result != 0) return result;
      client.top = top + (::IsZoomed(window) ? ResizeBorder(window) : 0);
      return 0;
    }
    case WM_NCHITTEST: {
      if (!OnTopEdge(window, lparam)) return std::nullopt;
      RECT frame;
      ::GetWindowRect(window, &frame);
      const int corner = ResizeBorder(window) * 2;
      if (GET_X_LPARAM(lparam) < frame.left + corner) return HTTOPLEFT;
      if (GET_X_LPARAM(lparam) >= frame.right - corner) return HTTOPRIGHT;
      return HTTOP;
    }
  }
  return std::nullopt;
}

void StartWindowDrag(HWND window, HWND content) {
  if (!(::GetKeyState(::GetSystemMetrics(SM_SWAPBUTTON) ? VK_RBUTTON : VK_LBUTTON) & 0x8000)) {
    return;
  }
  POINT at;
  ::GetCursorPos(&at);
  POINT inside = at;
  ::ScreenToClient(content, &inside);
  // The window's move loop takes the button's release, so Flutter is told of it first.
  ::SendMessageW(content, WM_LBUTTONUP, 0, MAKELPARAM(inside.x, inside.y));
  ::ReleaseCapture();
  ::PostMessageW(window, WM_NCLBUTTONDOWN, HTCAPTION, MAKELPARAM(at.x, at.y));
}

void ShowSystemMenu(HWND window) {
  HMENU menu = ::GetSystemMenu(window, FALSE);
  if (menu == nullptr) return;
  const bool zoomed = ::IsZoomed(window);
  const auto enable = [menu](UINT item, bool on) {
    ::EnableMenuItem(menu, item, MF_BYCOMMAND | (on ? MF_ENABLED : MF_GRAYED));
  };
  enable(SC_RESTORE, zoomed);
  enable(SC_MOVE, !zoomed);
  enable(SC_SIZE, !zoomed);
  enable(SC_MAXIMIZE, !zoomed);
  POINT at;
  ::GetCursorPos(&at);
  const int command = ::TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON, at.x, at.y, 0,
                                       window, nullptr);
  if (command != 0) ::PostMessageW(window, WM_SYSCOMMAND, command, 0);
}
