#include "script_runtime.h"

#include <chrono>
#include <cstdio>
#include <string>
#include <string_view>

namespace {
using Clock = std::chrono::steady_clock;
using namespace std::chrono_literals;

struct Exchange {
  int requests = 0;
  bool pending = false;
  bool invalid = false;
  Clock::time_point due;
};

std::string Reply(void* opaque, std::string_view message) {
  auto& exchange = *static_cast<Exchange*>(opaque);
  if (!exchange.pending && message.starts_with("Q") &&
      message.find("https://api.fixture.invalid/lookup") != std::string_view::npos &&
      ++exchange.requests <= 3) {
    exchange.pending = true;
    exchange.due = Clock::now() + (exchange.requests < 3 ? 3100ms : 10ms);
    return R"({"pending":true})";
  }
  if (exchange.pending && message == "P") {
    if (Clock::now() < exchange.due) return R"({"pending":true})";
    exchange.pending = false;
    const auto payload = exchange.requests < 3 ? R"(,"error":"transport"})"
        : R"(,"response":{"statusCode":200,"headers":{},"body":"https://media.fixture.invalid/track.mp3"}})";
    return "{\"id\":" + std::to_string(exchange.requests) + payload;
  }
  exchange.invalid = true;
  return {};
}
// The fourteenth candidate wins while the other thirteen are still pending.
// Each loser must receive its own cancellation, including IDs beyond X12.
bool ParallelContract() {
  int stage = 0;
  auto exchange = [](void* opaque, std::string_view m) -> std::string {
    auto& n = *static_cast<int*>(opaque);
    if (n < 14 && m.starts_with("Q") && m.find("\"id\":" + std::to_string(n + 1) + ",") != m.npos) {
      ++n;
      return R"({"pending":true})";
    }
    if (n == 14 && m == "P") {
      ++n;
      return R"({"id":14,"response":{"statusCode":200,"headers":{},"body":"https://media.fixture.invalid/fast"}})";
    }
    if (n >= 15 && n < 28 && m == "X" + std::to_string(n - 14)) { ++n; return R"({"pending":true})"; }
    return {};
  };
  const std::string script = R"JS(
    lx.on('request', () => {
      const ask = path => new Promise((resolve,reject) => lx.request(
        'https://api.fixture.invalid/' + path, {}, (err,resp,body) => err ? reject(err) : resolve(body)));
      return Promise.race(Array.from({length: 14}, (_, n) => ask(n)));
    });
    lx.send('inited', {sources:{tx:{type:'music',actions:['musicUrl'],qualitys:['128k']}}});
  )JS";
  constexpr std::string_view parameters = R"({"env":"desktop","info":{},"event":{"source":"tx","action":"musicUrl","info":{"type":"128k","musicInfo":{}}}})";
  const auto result = motif::lx_probe::RunLxScript(script, parameters, exchange, &stage);
  return stage == 28 && result == R"({"url":"https://media.fixture.invalid/fast"})";
}

// All 64 completions are already available at the first poll. Even though
// the protocol delivers one response per poll, no timer tick is needed.
bool ReadyContract() {
  int stage = 0;
  auto exchange = [](void* opaque, std::string_view m) -> std::string {
    auto& n = *static_cast<int*>(opaque);
    if (n < 64 && m.starts_with("Q")) {
      ++n;
      return R"({"pending":true})";
    }
    if (n >= 64 && n < 128 && m == "P") {
      const auto id = std::to_string(128 - n++);
      return "{\"id\":" + id + ",\"response\":{\"statusCode\":200,\"headers\":{},\"body\":" + id + "}}";
    }
    return {};
  };
  const std::string script = R"JS(
    lx.on('request', async () => {
      const replies = await Promise.all(Array.from({length:64}, (_, i) =>
        new Promise((resolve, reject) => lx.request('https://api.fixture.invalid/' + i, {},
          (err, resp, value) => err ? reject(err) : resolve(value)))));
      if (!replies.every((v, i) => v === i + 1)) throw Error();
      return 'https://media.fixture.invalid/batch';
    });
    lx.send('inited', {sources:{tx:{type:'music',actions:['musicUrl'],qualitys:['128k']}}});
  )JS";
  constexpr std::string_view parameters = R"({"env":"mobile","info":{},"event":{"source":"tx","action":"musicUrl","info":{"type":"128k","musicInfo":{}}}})";
  const auto begin = Clock::now();
  const auto result = motif::lx_probe::RunLxScript(script, parameters, exchange, &stage);
  const auto elapsed = Clock::now() - begin;
  std::printf("64 ready replies in %lld us\n",
              static_cast<long long>(std::chrono::duration_cast<std::chrono::microseconds>(elapsed).count()));
  return stage == 128 && result == R"({"url":"https://media.fixture.invalid/batch"})" && elapsed < 800ms;
}
}  // namespace

int main() {
  if (!ReadyContract()) {
    std::fputs("FAIL draining ready script requests\n", stderr);
    return 1;
  }
  if (!ParallelContract()) {
    std::fputs("FAIL multiplexed script requests\n", stderr);
    return 1;
  }
  const std::string script = R"JS(
    lx.on(lx.EVENT_NAMES.request, async () => {
      for (let attempt = 0; attempt < 3; attempt++) {
        try {
          return await new Promise((resolve, reject) => {
            lx.request('https://api.fixture.invalid/lookup', {}, (error, response, body) => {
              if (error) reject(error); else resolve(body);
            });
          });
        } catch (_) {}
      }
      throw new Error('All fixture candidates failed');
    });
    lx.send(lx.EVENT_NAMES.inited, {sources:{tx:{type:'music',actions:['musicUrl'],qualitys:['128k']}}});
  )JS";
  constexpr std::string_view parameters = R"({"env":"mobile","info":{"name":"fixture"},"event":{"source":"tx","action":"musicUrl","info":{"type":"128k","musicInfo":{"songmid":"fixture"}}}})";
  Exchange exchange;
  const auto begin = Clock::now();
  const auto reply = motif::lx_probe::RunLxScript(script, parameters, Reply, &exchange);
  const auto elapsed = Clock::now() - begin;
  if (exchange.invalid || exchange.requests != 3 || elapsed < 6s || elapsed >= 12s ||
      reply != R"({"url":"https://media.fixture.invalid/track.mp3"})") {
    std::fputs("FAIL delayed script candidate contract\n", stderr);
    return 1;
  }
  std::puts("PASS native script candidate recovery beyond the former six-second limit; zero network");
  return 0;
}
