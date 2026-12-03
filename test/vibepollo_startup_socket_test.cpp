// Reproduce partial broadcast startup with real Windows UDP sockets and the
// bundled host's shared_t. Run with the Windows UCRT64 compiler.
#include <winsock2.h>
#include "src/thread_safe.h"
#include <iostream>
#include <stdexcept>

struct socket_t {
  SOCKET value = INVALID_SOCKET;
  ~socket_t() { if (value != INVALID_SOCKET) closesocket(value); }
  bool bind_port(unsigned short port) {
    value = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (value == INVALID_SOCKET) throw std::runtime_error("socket failed");
    BOOL exclusive = TRUE;
    if (setsockopt(value, SOL_SOCKET, SO_EXCLUSIVEADDRUSE,
                   reinterpret_cast<const char *>(&exclusive), sizeof(exclusive)))
      throw std::runtime_error("exclusive option failed");
    sockaddr_in addr {};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = htons(port);
    return bind(value, reinterpret_cast<sockaddr *>(&addr), sizeof(addr)) == 0;
  }
  unsigned short port() const {
    sockaddr_in addr {};
    int size = sizeof(addr);
    if (getsockname(value, reinterpret_cast<sockaddr *>(&addr), &size))
      throw std::runtime_error("getsockname failed");
    return ntohs(addr.sin_port);
  }
};
void require(bool ok, const char *why) { if (!ok) throw std::runtime_error(why); }
int main() {
  WSADATA data {};
  if (WSAStartup(MAKEWORD(2, 2), &data)) return 2;
  try {
    socket_t blocked;
    require(blocked.bind_port(0), "cannot allocate blocked port");
    unsigned short control_port;
    { socket_t probe; require(probe.bind_port(0), "cannot allocate control port"); control_port = probe.port(); }
    struct context_t { socket_t control, video; };
    int shutdowns = 0;
    bool fail = true;
    auto shared = safe::make_shared<context_t>(
      [&](context_t &ctx) {
        require(ctx.control.bind_port(control_port), "control port leaked by previous attempt");
        return ctx.video.bind_port(fail ? blocked.port() : 0) ? 0 : -1;
      },
      [&](context_t &) { ++shutdowns; }
    );
    for (int attempt = 0; attempt < 4; ++attempt) {
      require(!shared.ref(), "startup unexpectedly succeeded");
      require(!shared.try_ref(), "failed context became active");
      socket_t probe;
      require(probe.bind_port(control_port), "failed startup retained control socket");
    }
    require(shutdowns == 0, "full shutdown called for incomplete startup");
    fail = false;
    { auto active = shared.ref(); require(bool(active), "retry failed"); }
    require(shutdowns == 1, "normal shutdown did not run once");
    { socket_t probe; require(probe.bind_port(control_port), "successful shutdown retained socket"); }
    std::cout << "PASS: four partial bind failures, successful retry, normal shutdown\n";
  } catch (const std::exception &error) {
    std::cerr << "FAIL: " << error.what() << '\n'; WSACleanup(); return 1;
  }
  WSACleanup();
}
