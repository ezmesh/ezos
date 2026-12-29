// LiPo battery monitor of the Heltec V3 home node.
//
// VBAT reaches GPIO1 (ADC1_CH0) through a 390k/100k divider (x4.9) that is
// switched by GPIO37 (ADC_CTRL). The divider is switched on only for a
// reading, at most once a minute, and off again in between so it does not
// drain the cell. ADC_CTRL's active level differs between board revisions
// (V3.0: LOW, V3.1/V3.2: HIGH); see battery.cpp for how it is found.
//
// Commands (UART `batt ...`, admin `batt ...`, readable by every admin):
//   batt                  reading, charge state, slope and ADC_CTRL mode
//   batt ctrl auto|high|low  ADC_CTRL polarity (owner; NVS "ezhome"
//                         key "batt_ctrl", default auto)
#pragma once

#include <Arduino.h>

#include "battery_proto.h"

namespace battery {

void begin();
// Takes a reading when one is due. Call from loop().
void loop();

bool valid();                 // last reading was plausible
uint32_t millivolts();
int percent();
homebatt::Charge charge();
// Slope of the recent readings in mV/h; false without enough data.
bool slope(float& mvPerH);
// External power losses since boot: charge state fell from charging/full
// to discharging (homebatt::PowerLoss). Shown as `pwrloss=` in status.
uint32_t powerLossCount();

// "batt=3987mV bpct=76 bchg=discharging" or "batt=none".
String statusFragment();
// Longer text for `batt`.
String detailText();

// UART and admin `batt` command. Changing the polarity needs owner.
bool handleCommand(const String& args, bool owner, String& reply);

}  // namespace battery
