#include "mesh/advert_data.h"
#include <cassert>
#include <cstring>
extern "C" int LLVMFuzzerTestOneInput(const uint8_t* data, size_t size) {
    auto a = parseAdvertData(data, size);
    assert(strnlen(a.name, sizeof(a.name)) <= MAX_NODE_NAME);
    assert(a.role <= ROLE_SENSOR);
    return 0;
}
