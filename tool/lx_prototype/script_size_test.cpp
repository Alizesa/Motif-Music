#include "script_runtime.h"

#include <cstdio>
#include <string>
#include <string_view>

namespace {
constexpr size_t kExpectedLimit = 8 * 1024 * 1024;
static_assert(motif::lx_probe::kLxScriptBytes == kExpectedLimit);

std::string Fixture(size_t size) {
  std::string text = "/*! @name Size fixture */\n/*";
  constexpr std::string_view end = R"JS(*/
    lx.on('request', async () => 'https://media.fixture.invalid/large');
    lx.send('inited', {sources:{tx:{type:'music',actions:['musicUrl'],qualitys:['128k']}}});
  )JS";
  text.resize(size - end.size(), ' ');
  text += end;
  return text;
}
}  // namespace

int main() {
  constexpr std::string_view event = R"({"env":"desktop","info":{},"event":{"source":"tx","action":"musicUrl","info":{"type":"128k","musicInfo":{}}}})";
  bool contacted = false;
  auto no_request = [](void* state, std::string_view) -> std::string {
    *static_cast<bool*>(state) = true;
    return {};
  };
  for (const size_t size : {size_t{768 * 1024 + 1}, kExpectedLimit, kExpectedLimit + 1}) {
    const auto result = motif::lx_probe::RunLxScript(Fixture(size), event, no_request, &contacted);
    if (contacted || result != (size > kExpectedLimit ? R"({"error":"script"})"
                               : R"({"url":"https://media.fixture.invalid/large"})")) {
      std::fputs("FAIL large script boundary\n", stderr);
      return 1;
    }
  }
  std::puts("PASS large script boundary; zero network");
  return 0;
}
