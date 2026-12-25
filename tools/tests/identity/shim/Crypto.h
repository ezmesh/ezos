#pragma once
#include <cstddef>
#include <cstring>
inline void clean(void* p, size_t n) { volatile unsigned char* q = (volatile unsigned char*)p; while (n--) *q++ = 0; }
