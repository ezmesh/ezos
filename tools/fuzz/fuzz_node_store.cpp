#include "mesh/node_store.h"
#include "mesh/node_info.h"
#include "util/emoji_text.h"
#include <cassert>
#include <cstring>
extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
    std::vector<NodeInfo> nodes;
    if (!NodeStore::deserialize(data, size, nodes)) return 0;
    for (const auto& n : nodes) {
        assert(strnlen(n.name, sizeof(n.name)) <= MAX_NODE_NAME);
        assert(n.lastRssi == 0 && n.lastSnr == 0 && n.hopCount == 0);
        // Names hold printable ASCII plus well-formed UTF-8 emoji only.
        size_t len = strlen(n.name);
        for (size_t i = 0; i < len;) {
            uint32_t cp;
            size_t l = emoji_text::decode(n.name + i, len - i, &cp);
            if (l == 1) assert(cp >= 32 && cp <= 126);
            else assert(emoji_text::isEmojiRange(cp) || emoji_text::isModifier(cp) ||
                        emoji_text::isRegionalIndicator(cp));
            i += l;
        }
    }
    auto blob = NodeStore::serialize(nodes, NodeStore::kSdMaxNodes);
    std::vector<NodeInfo> restored;
    assert(NodeStore::deserialize(blob.data(), blob.size(), restored));
    assert(restored.size() <= NodeStore::kSdMaxNodes);
    return 0;
}
