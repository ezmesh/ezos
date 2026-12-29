# Firmware sources for the ESP-IDF builds (framework = arduino, espidf).
# This replaces `build_src_filter` in platformio.ini for these envs.
#
# T-Deck envs: everything under src/ except src/home/.
# Home node (env:heltec_v3_home passes -DEZ_HOME_NODE=1): src/home/,
# src/mesh/, the radio driver, the crypto wrappers and the OTA public key
# (the list of `build_src_filter` in the env).
file(GLOB_RECURSE app_sources
    ${CMAKE_SOURCE_DIR}/src/*.c
    ${CMAKE_SOURCE_DIR}/src/*.cpp)
if(EZ_HOME_NODE)
    list(FILTER app_sources INCLUDE REGEX "/src/(home|mesh)/|/src/hardware/radio\\.cpp$|/src/util/(ez_crypto|pbkdf2_sha256)\\.cpp$|/src/ota_pubkey\\.cpp$")
else()
    list(FILTER app_sources EXCLUDE REGEX "/src/home/")
endif()
idf_component_register(SRCS ${app_sources})
# ESP-IDF builds components with -Werror=all; the plain Arduino build did
# not, and the firmware relies on that (printf %d with uint32_t etc.).
target_compile_options(${COMPONENT_LIB} PRIVATE -Wno-error=all -Wno-error=format -Wno-error=misleading-indentation)
if(EZ_HOME_NODE)
    # More of the same for the home-node sources (string-literal pointer
    # checks in the version macros, snprintf truncation into OLED lines).
    target_compile_options(${COMPONENT_LIB} PRIVATE -Wno-error=address -Wno-error=format-truncation)
endif()
