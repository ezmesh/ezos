#include "../../src/util/charging_trend.h"
#include <cassert>
#include <cstdio>
int main() {
    ChargingTrend t;
    for (unsigned i=0; i<6; ++i) { t.update(i*30000, 4.15f); assert(!t.charging()); }
    t.update(180000, 4.15f); assert(t.charging());
    t.update(210000, 4.12f); assert(!t.charging());
    for (unsigned i=8; i<=13; ++i) t.update(i*30000, 4.12f);
    assert(t.charging());
    t.update(420000, 4.09f); assert(!t.charging());
    ChargingTrend falling;
    for (unsigned i=0; i<20; ++i) { falling.update(i*30000, 4.3f-i*0.004f); assert(!falling.charging()); }
    ChargingTrend wrap;
    for (unsigned i=0; i<7; ++i) wrap.update(uint32_t(0xffff0000u+i*30000), 4.2f);
    assert(wrap.charging());
    wrap.update(200000, NAN); assert(!wrap.charging());
    puts("charging trend tests passed");
}
