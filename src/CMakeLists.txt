# Firmware sources for the T-Deck envs. src/home/ is the Heltec home-node
# main (env:heltec_v3_home, plain Arduino) and stays out of this image,
# mirroring `build_src_filter = +<*> -<home/>` in platformio.ini.
file(GLOB_RECURSE app_sources
    ${CMAKE_SOURCE_DIR}/src/*.c
    ${CMAKE_SOURCE_DIR}/src/*.cpp)
list(FILTER app_sources EXCLUDE REGEX "/src/home/")
idf_component_register(SRCS ${app_sources})
# ESP-IDF builds components with -Werror=all; the plain Arduino build did
# not, and the firmware relies on that (printf %d with uint32_t etc.).
target_compile_options(${COMPONENT_LIB} PRIVATE -Wno-error=all -Wno-error=format -Wno-error=misleading-indentation)
