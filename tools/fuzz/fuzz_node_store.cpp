#include "mesh/node_store.h"
#include "mesh/node_info.h"
#include <cassert>
#include <cstring>
extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
    std::vector<NodeInfo> nodes;
    if (!NodeStore::deserialize(data, size, nodes)) return 0;
    for (const auto& n : nodes) {
        assert(strnlen(n.name, sizeof(n.name)) <= MAX_NODE_NAME);
        assert(n.lastRssi == 0 && n.lastSnr == 0 && n.hopCount == 0);
        for (const char* p = n.name; *p; ++p) assert(*p >= 32 && *p <= 126);
    }
    auto blob = NodeStore::serialize(nodes, NodeStore::kSdMaxNodes);
    std::vector<NodeInfo> restored;
    assert(NodeStore::deserialize(blob.data(), blob.size(), restored));
    assert(restored.size() <= NodeStore::kSdMaxNodes);
    return 0;
}
