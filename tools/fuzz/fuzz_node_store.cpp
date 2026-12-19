#include "mesh/node_store.h"
#include "mesh/node_info.h"
#include "util/font_charset.h"
#include <cassert>
#include <cstring>
extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
    std::vector<NodeInfo> nodes;
    if (!NodeStore::deserialize(data, size, nodes)) return 0;
    for (const auto& n : nodes) {
        assert(strnlen(n.name, sizeof(n.name)) <= MAX_NODE_NAME);
        assert(n.lastRssi == 0 && n.lastSnr == 0 && n.hopCount == 0);
        // Names must be valid UTF-8 made only of characters the on-device
        // fonts cover (font_charset policy), so sanitising again is a no-op.
        size_t len = strnlen(n.name, sizeof(n.name));
        for (size_t i = 0; i < len;) {
            uint32_t cp = font_charset::decodeUtf8(n.name, len, i);
            assert(cp != 0xFFFFFFFFu && font_charset::isCovered(cp));
        }
    }
    auto blob = NodeStore::serialize(nodes, NodeStore::kSdMaxNodes);
    std::vector<NodeInfo> restored;
    assert(NodeStore::deserialize(blob.data(), blob.size(), restored));
    assert(restored.size() <= NodeStore::kSdMaxNodes);
    return 0;
}
