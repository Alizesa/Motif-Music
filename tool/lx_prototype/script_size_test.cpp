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

bool BinaryReply(std::string_view event) {
  const std::string script = R"JS(
    const request = () => new Promise((resolve, reject) => {
      lx.request('https://api.fixture.invalid/bytes', {binary:true}, (error, response, body) => {
        if (error || body !== response.body) return reject();
        if (lx.env === 'mobile' ? body.type !== 'Buffer'
                                : response.raw !== body || response.bytes !== 524288) return reject();
        resolve(body);
      });
    });
    lx.on('request', async () => {
      const replies = await Promise.all([request(), request(), request()]);
      for (const body of replies) {
        const bytes = lx.utils.buffer.from(body);
        if (bytes.length !== 524288 || bytes[0] !== 0 || bytes[524287] !== 255) throw Error();
      }
      if (lx.env === 'mobile' && !Array.isArray(replies[0].data)) throw Error();
      return 'https://media.fixture.invalid/bytes.mp3';
    });
    lx.send('inited', {sources:{tx:{type:'music',actions:['musicUrl'],qualitys:['128k']}}});
  )JS";
  int delivered = 0;
  auto reply = [](void* state, std::string_view message) -> std::string {
    if (message.starts_with("Q")) return R"({"pending":true})";
    if (message != "P") return {};
    const int id = ++*static_cast<int*>(state);
    if (id > 3) return {};
    // 512 KiB of zeros except the final byte, encoded in a single IPC frame.
    return R"({"id":)" + std::to_string(id) +
        R"(,"response":{"statusCode":200,"headers":{},"body":null,"_binary":true,"_rawBase64":")" +
        std::string(512 * 1024 / 3 * 4, 'A') + R"(AP8="}})";
  };
  return motif::lx_probe::RunLxScript(script, event, reply, &delivered) ==
      R"({"url":"https://media.fixture.invalid/bytes.mp3"})";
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
  std::string mobile(event);
  mobile.replace(mobile.find("desktop"), 7, "mobile");
  if (!BinaryReply(event) || !BinaryReply(mobile)) {
    std::fputs("FAIL three concurrent 512 KiB binary responses\n", stderr);
    return 1;
  }
  std::puts("PASS large script and binary response boundaries; zero network");
  return 0;
}
