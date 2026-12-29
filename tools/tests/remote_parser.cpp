// Host test for the remote-control request framing (src/remote/request_parser.h):
// an oversized request is answered with one error and its body is skipped,
// so a valid request right after it parses as exactly one command (#451).
#include "../../src/remote/request_parser.h"
#include <cstdio>
#include <cstdlib>
#include <vector>

int main() {
    RequestParser parser;
    uint8_t* payload = static_cast<uint8_t*>(malloc(RequestParser::PAYLOAD_CAP));
    std::vector<uint8_t> wire;
    // Oversized: cmd 0x09, length cap+1, body of command-like bytes.
    uint16_t big = RequestParser::PAYLOAD_CAP + 1;
    wire.push_back(0x09); wire.push_back(big & 0xFF); wire.push_back(big >> 8);
    for (uint16_t i = 0; i < big; i++) wire.push_back(i % 2 ? 0x00 : 0x01);
    // Valid: cmd 0x07 with a 3-byte payload, then a framed PING.
    for (int b : {0x07, 0x03, 0x00, 0x61, 0x62, 0x63, 0x81, 0x00, 0x00}) wire.push_back(b);

    int errors = 0;
    std::vector<uint8_t> cmds;
    uint32_t now = 0;
    for (uint8_t b : wire) {
        parser.feed(b, now++, payload, [] { return true; },
            [&](uint8_t cmd, const uint8_t* p, uint16_t n) {
                cmds.push_back(cmd);
                if (cmd == 0x07 && (n != 3 || p[0] != 0x61)) errors += 100;
            },
            [&](const char*, uint16_t) { errors++; });
    }
    free(payload);
    if (errors != 1 || cmds.size() != 2 || cmds[0] != 0x07 || cmds[1] != 0x81) {
        std::printf("FAIL remote_parser: errors=%d cmds=%zu\n", errors, cmds.size());
        return 1;
    }
    std::printf("remote_parser: ok\n");
    return 0;
}
