#pragma once
#include <cstdint>
#define GPIO_IN_REG 0
#define GPIO_IN1_REG 1
inline uint32_t sim_reg_read(int) { return 0xffffffffu; }
#define REG_READ(r) sim_reg_read(r)
#define GPIO_NUM_42 42
inline int gpio_input_enable(int) { return 0; }
