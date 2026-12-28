#include "desktop_lyric_channel.h"

#include <flutter/standard_method_codec.h>

namespace {
using Value = flutter::EncodableValue;
using Map = flutter::EncodableMap;
template <class T>
const T* Field(const Map& m, const char* key) {
  const auto it = m.find(Value(key));
  return it == m.end() ? nullptr : std::get_if<T>(&it->second);
}
}  // namespace

DesktopLyricChannel::DesktopLyricChannel(HWND main,
                                         flutter::BinaryMessenger* messenger)
    : channel_(messenger, "motif/desktop_lyrics",
               &flutter::StandardMethodCodec::GetInstance()),
      window_(main,
              [this]() { channel_.InvokeMethod("displayChanged", nullptr); },
              [this]() { channel_.InvokeMethod("lockRequested", nullptr); }) {
  channel_.SetMethodCallHandler(
      [this](const flutter::MethodCall<Value>& call,
             std::unique_ptr<flutter::MethodResult<Value>> result) {
        const auto& method = call.method_name();
        if (method == "permission" || method == "requestPermission") {
          result->Success(Value(true));
          return;
        }
        if (method == "display") {
          const RECT a = window_.WorkArea();
          result->Success(Value(
              Map{{Value("width"), Value(static_cast<int>(a.right - a.left))},
                  {Value("height"), Value(static_cast<int>(a.bottom - a.top))},
                  {Value("scale"), Value(window_.Scale())}}));
          return;
        }
        if (method == "hide") {
          window_.Hide();
          result->Success();
          return;
        }
        if (method != "present" && method != "highlight") {
          result->NotImplemented();
          return;
        }
        const Map* args =
            call.arguments() ? std::get_if<Map>(call.arguments()) : nullptr;
        if (args) {
          const auto id = Field<int32_t>(*args, "id");
          const auto clips = Field<std::vector<int32_t>>(*args, "rects");
          if (id && clips) {
            if (method == "highlight" && window_.Highlight(*id, *clips)) {
              result->Success();
              return;
            }
            if (method == "present") {
              const auto w = Field<int32_t>(*args, "width"),
                         h = Field<int32_t>(*args, "height");
              const auto opacity = Field<int32_t>(*args, "opacity");
              const auto side = Field<bool>(*args, "vertical");
              const auto locked = Field<bool>(*args, "locked");
              const auto rgba = Field<std::vector<uint8_t>>(*args, "pixels");
              if (w && h && opacity && side && locked && rgba &&
                  window_.Present(*id, *w, *h, *rgba, *clips, *opacity,
                                  *side, *locked)) {
                result->Success();
                return;
              }
            }
          }
        }
        window_.Hide();
        result->Error("overlay", "Desktop lyrics unavailable");
      });
}
DesktopLyricChannel::~DesktopLyricChannel() {
  channel_.SetMethodCallHandler(nullptr);
}
