#!/bin/sh
set -e
d=$(dirname "$0")
c++ -std=c++17 -O1 -Wall -fsanitize=address,undefined "$d/test_adpcm.cpp" -o /tmp/ez_adpcm_test
/tmp/ez_adpcm_test
