"""
Randomised calls into the on-device ``ez.*`` Lua API.

Every allowed function is called many times with random argument
combinations (wrong types, boundary integers, NaN/inf, huge and binary
strings, nested and self-referencing tables, functions) under ``pcall``.
A Lua error is a fine outcome. What fails the test is the device itself
misbehaving: no answer to ping, a reboot (``ez.system.millis()`` going
backwards), or the Lua VM no longer executing code.

Safety model: default deny
--------------------------
The test never calls a function that is not named in ``ALLOW`` below, so a
new binding added to firmware is skipped (and reported by
``test_unclassified_functions``) until someone decides it is safe. ``DENY``
is a second, independent gate: it lists names and name prefixes of
destructive or outward-facing operations (restart, sleep, flash/OTA,
storage writes, identity/keys, radio and mesh transmit, WiFi connect/AP,
HTTP/sockets, USB mass storage, audio record/play, brightness, input
injection, bus posts, timers). A function must be in ``ALLOW`` and not match
``DENY``; ``test_allowlist_and_denylist_are_disjoint`` checks the two lists
never overlap, so editing one cannot silently re-enable something the other
forbids.

Opt-in
------
Runs only with ``EZ_TEST_LUA_FUZZ=1``. Optional knobs:

    EZ_TEST_LUA_FUZZ_SEED    RNG seed (default 1). A failure prints it.
    EZ_TEST_LUA_FUZZ_ITERS   calls per function (default 200).
    EZ_TEST_LUA_FUZZ_ONLY    comma-separated module names to restrict to.

Example::

    EZ_TEST_LUA_FUZZ=1 EZ_TEST_LUA_FUZZ_SEED=7 pytest tools/remote/tests/test_lua_api_fuzz.py
"""

from __future__ import annotations

import fnmatch
import os
import random
import time
import warnings

import pytest

ENABLED = os.environ.get("EZ_TEST_LUA_FUZZ") == "1"
SEED = int(os.environ.get("EZ_TEST_LUA_FUZZ_SEED", "1"))
ITERS = int(os.environ.get("EZ_TEST_LUA_FUZZ_ITERS", "200"))
ONLY = {m for m in os.environ.get("EZ_TEST_LUA_FUZZ_ONLY", "").split(",") if m}

# Calls per lua_exec round trip. Small enough that the request stays well
# under the 16 KiB remote-control payload cap, large enough to be quick.
BATCH_CALLS = 20
MAX_BATCH_BYTES = 10_000

# Functions that may be fuzzed: reads of device state and pure computation.
ALLOW: dict[str, set[str]] = {
    "crypto": {
        "sha256", "sha512", "hmac_sha256", "aes128_ecb_encrypt", "aes128_ecb_decrypt",
        "random_bytes", "random_int", "channel_hash", "derive_channel_key",
        "public_channel_key", "bytes_to_hex", "hex_to_bytes", "base64_encode",
        "base64_decode", "ed25519_verify", "pbkdf2_sha256", "aes_gcm_encrypt",
        "aes_gcm_decrypt",
    },
    "compression": {"inflate"},
    "image": {"jpeg_size", "png_size"},
    "storage": {
        "json_encode", "json_decode", "get_pref", "file_size", "exists",
        "is_sd_available", "get_sd_info", "get_flash_info", "is_embedded",
        "list_embedded", "read_embedded", "pref_writes",
    },
    "display": {
        "text_width", "emoji_only", "has_emoji", "get_emoji_size",
        "emoji_groups", "rgb", "get_width", "get_height", "get_cols", "get_rows",
        "get_font_width", "get_font_height", "get_image_size", "clear_clip_rect",
        "draw_text", "draw_text_bg", "draw_text_shadow", "draw_text_centered",
        "draw_char", "draw_box", "draw_hline", "fill_rect", "draw_rect",
        "fill_rect_dithered", "fill_rect_hlines", "fill_rect_vlines", "draw_pixel",
        "draw_line", "draw_circle", "fill_circle", "draw_triangle", "fill_triangle",
        "draw_round_rect", "fill_round_rect", "draw_progress", "draw_battery",
        "draw_signal", "draw_wifi", "draw_gps", "draw_bitmap",
        "draw_bitmap_transparent", "draw_indexed_bitmap",
        "draw_indexed_bitmap_scaled", "draw_bitmap_1bit", "draw_jpeg", "draw_png",
    },
    "system": {
        "millis", "uptime", "get_battery_percent", "get_battery_voltage",
        "is_charging", "get_free_heap", "get_free_psram", "get_memory_info", "get_total_heap",
        "get_total_psram", "get_reset_reason", "coredump_status", "get_time",
        "get_time_unix", "get_timezone", "chip_model", "cpu_freq", "gc",
        "gc_step", "get_lua_memory", "is_low_memory", "get_last_error",
        "is_usb_msc_active", "is_sd_available", "get_firmware_info",
        "get_loop_delay", "get_wake_reason", "get_mac_address",
    },
    "mesh": {
        "is_initialized", "get_node_id", "get_short_id", "get_node_name",
        "get_nodes", "get_node_count", "get_tx_count", "get_rx_count",
        "get_path_hash", "get_public_key", "get_public_key_hex",
        "get_tx_queue_size", "get_tx_queue_capacity", "is_tx_queue_full",
        "get_tx_throttle", "has_packets", "packet_count", "get_path_check",
        "get_announce_interval", "parse_header", "make_header", "ed25519_verify",
    },
    "radio": {
        "is_initialized", "get_config", "get_last_rssi", "get_last_snr",
        "is_transmitting", "is_receiving", "is_busy", "get_profile", "available",
    },
    "gps": {
        "get_location", "get_time", "get_movement", "get_satellites", "get_stats",
        "is_valid", "get_last_info_sentence", "get_chip_info", "get_signal_enabled",
    },
    "keyboard": {
        "is_shift_held", "is_ctrl_held", "is_alt_held", "is_fn_held",
        "has_trackball", "get_trackball_sensitivity", "get_trackball_mode",
        "get_last_trackball_ms", "get_backlight", "get_repeat_enabled",
        "get_repeat_delay", "get_repeat_rate", "is_raw", "has_key_activity",
    },
    "wifi": {
        "is_connected", "get_ip", "get_rssi", "get_ssid", "get_mac", "get_status",
        "get_gateway", "get_dns", "is_enabled", "is_ap_active", "get_ap_ip",
        "get_ap_client_count", "scan_status", "scan_results",
    },
    "net": {"tcp_connected", "tcp_recv", "udp_recv"},
    "audio": {"is_playing", "is_recording", "mic_available", "get_volume"},
    "synth": {"is_active"},
    "touch": {"is_initialized", "product_id", "firmware_version"},
    "ntp": {"is_running", "is_synced", "get_servers", "last_sync_ms"},
    "ota": {"running_partition", "pending_partition", "image_state", "signing_pubkey", "dev_server_status"},
    "identity": {"is_locked", "is_wrapped", "wrap_info"},
    "bus": {"has_subscribers", "pending_count"},
    "debug": {"asyncio_stats", "heap", "last_panic"},
}

# Whole modules that are never touched, with the reason.
DENY_MODULES = {
    "log": "log sink; nothing to fuzz",
    "bench": "benchmarks load the device and write results",
}

# Name patterns (fnmatch, matched against the bare function name) that are
# refused even if a function ends up in ALLOW by mistake.
DENY_PATTERNS = [
    # lifecycle: restart, sleep, power, reload
    "restart", "deep_sleep", "light_sleep", "sleep", "wake", "reload_scripts",
    "rollback_and_reboot", "delay", "yield", "set_loop_delay",
    # OTA / firmware / flash
    "apply_full_url", "confirm_system_write", "mark_valid", "dev_server_start",
    "dev_server_stop", "regenerate_token", "*_partition_write",
    # storage mutation
    "write_*", "append_*", "remove*", "rename", "mkdir", "rmdir", "copy_file",
    "format*", "clear_*", "set_pref", "sd_remount", "save_screenshot",
    # identity / keys
    "unlock*", "wrap", "unwrap", "change_passphrase", "delete_*",
    "ed25519_sign", "calc_shared_secret", "set_node_name",
    # mesh / radio transmit and configuration
    "send*", "queue_send", "build_packet", "schedule_rebroadcast", "on_*",
    "enable_packet_queue", "pop_packet", "start_receive", "receive",
    "set_announce_interval", "set_tx_throttle", "set_path_check",
    # wifi / network egress
    "scan", "scan_start", "connect", "disconnect", "start_ap", "stop_ap",
    "tcp_listen", "tcp_accept", "tcp_connect", "tcp_close", "udp_open",
    "udp_close", "udp_*start", "udp_*stop", "udp_probe", "tcp_serve_blob",
    "tcp_fetch_blob", "tcp_send", "udp_send", "wait_connected", "http_*",
    # USB mass storage
    "start_usb_msc", "stop_usb_msc",
    # audio capture / playback and synth output
    "record*", "stop_record", "play*", "beep", "start", "stop", "preload*",
    "unload", "note_on", "note_off", "silence", "set_volume", "set_frequency",
    # display state and input
    "set_brightness", "set_backlight", "set_font_*", "set_clip_rect", "set_mode", "engage_raw",
    "set_trackball_*", "set_repeat_*", "read", "read_*", "inject*", "scene_*",
    # bus, timers
    "post", "subscribe", "unsubscribe", "set_timer", "set_interval", "cancel_timer",
    # any other setter
    "set_*",
]

# Allowed names that look like a deny pattern but are read-only. The disjoint
# check below ignores these; each is a deliberate exception.
ALLOW_DESPITE_PATTERN = {
    ("radio", "available"),       # reads a flag; does not receive
    ("keyboard", "has_key_activity"),
    ("storage", "read_embedded"),  # reads firmware-embedded script text, not the filesystem
    ("display", "clear_clip_rect"),  # resets the clip rectangle; no storage involved
}


def _denied(name: str) -> bool:
    return any(fnmatch.fnmatchcase(name, pat) for pat in DENY_PATTERNS)


def test_allowlist_and_denylist_are_disjoint():
    """Runs without a device: guards against the two lists drifting apart."""
    clashes = [
        f"{mod}.{fn}"
        for mod, fns in ALLOW.items()
        for fn in sorted(fns)
        if (mod in DENY_MODULES or _denied(fn)) and (mod, fn) not in ALLOW_DESPITE_PATTERN
    ]
    assert not clashes, f"allowed functions that match the denylist: {clashes}"


def _lua_string(data: bytes) -> str:
    """Lua source literal for arbitrary bytes, using decimal escapes."""
    out = []
    for b in data:
        if 32 <= b < 127 and b not in (34, 92):
            out.append(chr(b))
        else:
            out.append(f"\\{b:03d}")
    return '"' + "".join(out) + '"'


_INTS = [0, 1, -1, 2, 7, 8, 15, 16, 17, 31, 32, 255, 256, 1000, 4096, 65535, 65536,
         2**20, 2**24, 2**31 - 1, -(2**31), 2**31, 2**53, 2**63 - 1, -(2**63)]
_FLOATS = ["0.5", "-0.5", "1e38", "-1e38", "1e-38", "(0/0)", "(1/0)", "(-1/0)", "3.4e38", "123456.789"]
_STRINGS = [b"", b"a", b"hello world", b"%s%d%n", b"../../etc/passwd", b"/sd/", b"/",
            b"\x00", b"a\x00b", b"\xff\xfe\xfd", b"\xc3\xa9\xe2\x82\xac", b"{}", b"[]",
            b'{"a":1}', b"[1,2,3", b"null", b"true", b"-", b"0x10", b"deadbeef",
            b"SGVsbG8=", b"====", b"\r\n", b"x" * 16, b"y" * 32, b"z" * 300]


def _gen_value(rng: random.Random, depth: int = 0) -> str:
    kind = rng.randrange(14)
    if kind == 0:
        return "nil"
    if kind == 1:
        return rng.choice(["true", "false"])
    if kind in (2, 3):
        return str(rng.choice(_INTS) if kind == 2 else rng.randint(-1000, 1000))
    if kind == 4:
        return rng.choice(_FLOATS)
    if kind in (5, 6):
        return _lua_string(rng.choice(_STRINGS))
    if kind == 7:
        n = rng.choice([0, 1, 2, 7, 15, 16, 17, 32, 64, 200])
        return _lua_string(bytes(rng.randrange(256) for _ in range(n)))
    if kind == 8 and depth < 3:
        items = ", ".join(_gen_value(rng, depth + 1) for _ in range(rng.randrange(4)))
        return "{" + items + "}"
    if kind == 9 and depth < 3:
        fields = ", ".join(
            f"{rng.choice(['a', 'b', 'x', 'y', 'name', 'len'])} = {_gen_value(rng, depth + 1)}"
            for _ in range(rng.randrange(4))
        )
        return "{" + fields + "}"
    if kind == 10:
        return "cyc()"
    if kind == 11:
        return "function() end"
    if kind == 12:
        return "coroutine.create(function() end)"
    return str(rng.randint(0, 300))


def _gen_call(rng: random.Random, path: str) -> str:
    nargs = rng.choice([0, 0, 1, 1, 2, 2, 3, 4, 5, 8])
    args = ", ".join(_gen_value(rng) for _ in range(nargs))
    return f"pcall({path}{', ' if args else ''}{args})"


_PRELUDE = "local function cyc() local t = {} t.self = t t[1] = t return t end\n"


def _enumerate(device) -> dict[str, list[str]]:
    """Function names present on the device, grouped by ez.* module."""
    code = """
        local out = {}
        for mod, tbl in pairs(ez) do
            if type(tbl) == 'table' then
                local names = {}
                for name, v in pairs(tbl) do
                    if type(v) == 'function' then names[#names + 1] = name end
                end
                table.sort(names)
                out[mod] = names
            end
        end
        return out
    """
    result = device.lua_exec(code)
    return {m: (fns if isinstance(fns, list) else []) for m, fns in result.items()}


def _alive(device, boot_millis_floor: int) -> int:
    """Raise AssertionError unless the device answers and has not rebooted."""
    assert device.ping(), "device did not answer ping"
    now = device.lua_exec("return ez.system.millis()")
    assert isinstance(now, (int, float)), f"millis() returned {now!r}"
    assert now >= boot_millis_floor, (
        f"device rebooted: millis went from {boot_millis_floor} to {now}"
    )
    return int(now)


def test_unclassified_functions(device):
    """Reports functions that are neither allowed nor deliberately denied.

    Never fails: new bindings are skipped by default. The warning is the
    prompt to add the function to ALLOW (or confirm it should stay out).
    """
    present = _enumerate(device)
    unclassified = []
    for mod, fns in sorted(present.items()):
        if mod in DENY_MODULES:
            continue
        for fn in fns:
            if fn not in ALLOW.get(mod, set()) and not _denied(fn):
                unclassified.append(f"{mod}.{fn}")
    if unclassified:
        warnings.warn(
            f"{len(unclassified)} ez.* functions are not in ALLOW and not covered by "
            f"DENY_PATTERNS, so they are skipped: {', '.join(unclassified)}"
        )


@pytest.mark.skipif(not ENABLED, reason="set EZ_TEST_LUA_FUZZ=1 to fuzz the on-device Lua API")
@pytest.mark.parametrize("module", sorted(ALLOW))
def test_fuzz_module(device, module):
    if ONLY and module not in ONLY:
        pytest.skip(f"{module} not in EZ_TEST_LUA_FUZZ_ONLY")

    present = _enumerate(device).get(module, [])
    targets = sorted(
        fn for fn in present
        if fn in ALLOW[module]
        and module not in DENY_MODULES
        and (not _denied(fn) or (module, fn) in ALLOW_DESPITE_PATTERN)
    )
    if not targets:
        pytest.skip(f"ez.{module} has no allowed functions on this firmware")

    # Seed from (SEED, module) so each module is reproducible on its own.
    rng = random.Random(f"{SEED}:{module}")
    floor = _alive(device, 0)

    for fn in targets:
        path = f"ez.{module}.{fn}"
        remaining = ITERS
        batch_index = 0
        while remaining > 0:
            lines = [_PRELUDE]
            size = len(_PRELUDE)
            count = 0
            while count < min(BATCH_CALLS, remaining) and size < MAX_BATCH_BYTES:
                line = _gen_call(rng, path)
                lines.append(line + "\n")
                size += len(line) + 1
                count += 1
            lines.append("collectgarbage()\nreturn 1")
            code = "".join(lines)
            remaining -= count
            try:
                device.lua_exec(code)
                floor = _alive(device, floor)
            except Exception as exc:  # timeouts, serial errors, failed asserts
                pytest.fail(
                    f"{path} broke the device (seed={SEED}, batch={batch_index}): "
                    f"{type(exc).__name__}: {exc}\n--- batch that was running ---\n{code[:3000]}"
                )
            batch_index += 1
        # Give mesh/network tasks a moment between functions.
        time.sleep(0.05)
