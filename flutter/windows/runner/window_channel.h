#ifndef RUNNER_WINDOW_CHANNEL_H_
#define RUNNER_WINDOW_CHANNEL_H_

#include <flutter/binary_messenger.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>
#include <windows.h>

#include <memory>

// Answers the editor's "fotufilm/window" calls (lib/): the title, recent files, Explorer, the
// Recycle Bin, and what the system's title bar would do. `content` is Flutter's view. The channel must live as long as the window.
std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> RegisterWindowChannel(
    flutter::BinaryMessenger* messenger, HWND window, HWND content);

#endif  // RUNNER_WINDOW_CHANNEL_H_
