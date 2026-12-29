// Host test for src/home/path_return.h: PATH return packets must fit the
// 184-byte payload for every path length the network can hand us.
#include <cstdio>

#include "home/path_return.h"

int main() {
    int failures = 0;
    auto check = [&](bool ok, const char* what) {
        if (!ok) {
            fprintf(stderr, "CHECK failed: %s\n", what);
            failures++;
        }
    };
    // Every accepted combination must fit once encrypted.
    for (size_t path = 0; path <= 80; path++) {
        for (size_t extra = 0; extra <= 200; extra++) {
            if (!home_path::pathReturnFits(path, extra)) continue;
            size_t plain = 1 + path + 1 + extra;
            size_t onAir = 2 + 2 + (plain + 15) / 16 * 16;
            check(path <= MAX_PATH_SIZE, "path within MAX_PATH_SIZE");
            check(onAir <= MAX_PACKET_PAYLOAD, "encrypted reply fits the payload");
        }
    }
    check(home_path::pathReturnFits(0, 4), "ACK on an empty path");
    check(home_path::pathReturnFits(64, 4), "ACK on a full path");
    check(!home_path::pathReturnFits(64, 176), "largest response on a full path");
    check(!home_path::pathReturnFits(65, 0), "over-long path");
    if (failures) return 1;
    printf("path_return: all tests passed\n");
    return 0;
}
