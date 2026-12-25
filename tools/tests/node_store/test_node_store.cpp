#include <Arduino.h>
#include "mesh/node_store.h"
#include "mesh/node_info.h"
#include <cstdio>
#include <cstring>
#include <ctime>
#include <vector>

static int failures = 0;
#define CHECK(c) do { if (!(c)) { std::printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #c); failures++; } } while (0)

static NodeInfo makeNode(uint8_t hash, const char* name) {
    NodeInfo n{};
    n.pathHash = hash;
    std::snprintf(n.name, sizeof(n.name), "%s", name);
    return n;
}

int main() {
    uint32_t now = static_cast<uint32_t>(std::time(nullptr));

    // A node restored at boot and never heard again keeps its original
    // last-seen time through every later save, so it still ages out.
    {
        host::clockMs = 5000;  // just after boot
        std::vector<NodeInfo> nodes{makeNode(0x11, "old")};
        nodes[0].lastSeen = 0;
        nodes[0].restoredSeenUnix = now - 6 * 24 * 3600;
        for (int boot = 0; boot < 3; boot++) {
            auto blob = NodeStore::serialize(nodes, NodeStore::kSdMaxNodes);
            std::vector<NodeInfo> back;
            CHECK(NodeStore::deserialize(blob.data(), blob.size(), back));
            CHECK(back.size() == 1);
            if (back.size() != 1) break;
            CHECK(back[0].restoredSeenUnix == now - 6 * 24 * 3600);
            nodes = back;
            host::clockMs += 3600 * 1000;
        }
    }

    // Older than kMaxAgeSeconds: dropped on load.
    {
        std::vector<NodeInfo> nodes{makeNode(0x22, "stale")};
        nodes[0].restoredSeenUnix = now - 8 * 24 * 3600;
        auto blob = NodeStore::serialize(nodes, NodeStore::kSdMaxNodes);
        std::vector<NodeInfo> back;
        CHECK(NodeStore::deserialize(blob.data(), blob.size(), back));
        CHECK(back.empty());
    }

    // A node heard this boot (restoredSeenUnix cleared) is stamped from millis().
    {
        host::clockMs = 100000;
        std::vector<NodeInfo> nodes{makeNode(0x33, "fresh")};
        nodes[0].lastSeen = host::clockMs;
        auto blob = NodeStore::serialize(nodes, NodeStore::kSdMaxNodes);
        std::vector<NodeInfo> back;
        CHECK(NodeStore::deserialize(blob.data(), blob.size(), back));
        CHECK(back.size() == 1);
        if (!back.empty()) CHECK(back[0].restoredSeenUnix + 5 >= now);
    }

    // Corrupt header count on a tiny blob: fails cleanly, no big reserve.
    {
        std::vector<NodeInfo> nodes{makeNode(0x44, "x")};
        auto blob = NodeStore::serialize(nodes, NodeStore::kSdMaxNodes);
        blob[6] = 0xFF; blob[7] = 0xFF;
        std::vector<NodeInfo> back;
        CHECK(!NodeStore::deserialize(blob.data(), blob.size(), back));
        CHECK(back.capacity() <= NodeStore::kSdMaxNodes);
    }

    if (failures) { std::printf("node_store: %d failure(s)\n", failures); return 1; }
    std::printf("node_store: ok\n");
    return 0;
}
