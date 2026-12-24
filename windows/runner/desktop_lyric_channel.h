#ifndef RUNNER_DESKTOP_LYRIC_CHANNEL_H_
#define RUNNER_DESKTOP_LYRIC_CHANNEL_H_

#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>

#include "desktop_lyric_window.h"

class DesktopLyricChannel {
 public:
  DesktopLyricChannel(HWND main, flutter::BinaryMessenger* messenger);
  ~DesktopLyricChannel();

 private:
  flutter::MethodChannel<flutter::EncodableValue> channel_;
  DesktopLyricWindow window_;
};
#endif