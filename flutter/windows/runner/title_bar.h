#ifndef RUNNER_TITLE_BAR_H_
#define RUNNER_TITLE_BAR_H_

#include <windows.h>

#include <optional>

// The window without the system's title bar: the editor's toolbar stands in its place and Flutter
// draws the buttons (lib/app/window_buttons.dart). The window keeps its frame, so its shadow,
// rounded corners, edge resizing, snapping and system menu stay the system's.

// Takes the title bar away. `content` is Flutter's view, which covers the whole client area.
void RemoveTitleBar(HWND window, HWND content);

// Answers the messages that would draw or size the title bar; nullopt leaves one to the window.
std::optional<LRESULT> HandleTitleBarMessage(HWND window, UINT message, WPARAM wparam,
                                             LPARAM lparam);

// Moves the window with the mouse button that is down over the toolbar.
void StartWindowDrag(HWND window, HWND content);

// The menu a right click on a title bar shows, at the pointer.
void ShowSystemMenu(HWND window);

#endif  // RUNNER_TITLE_BAR_H_
