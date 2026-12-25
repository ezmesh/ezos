// Simulator stand-in for the ESP32 ROM miniz header. The tinfl inflater is
// the real miniz code, taken from the copy LovyanGFX ships (lgfx_miniz.c,
// where every symbol carries an lgfx_ prefix).
#pragma once
#include <lgfx/utility/lgfx_miniz.h>
typedef lgfx_mz_uint8 mz_uint8;
typedef lgfx_mz_uint32 mz_uint32;
typedef lgfx_tinfl_decompressor tinfl_decompressor;
typedef lgfx_tinfl_status tinfl_status;
#define tinfl_init lgfx_tinfl_init
#define tinfl_decompress lgfx_tinfl_decompress
#define tinfl_decompress_mem_to_mem lgfx_tinfl_decompress_mem_to_mem
#define tinfl_decompress_mem_to_heap lgfx_tinfl_decompress_mem_to_heap
#define tinfl_get_adler32 lgfx_tinfl_get_adler32
#ifndef TINFL_STATUS_FAILED_CANNOT_MAKE_PROGRESS
#define TINFL_STATUS_FAILED_CANNOT_MAKE_PROGRESS ((tinfl_status)-4)
#endif
