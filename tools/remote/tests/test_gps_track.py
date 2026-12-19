"""Recorder fault injection in an isolated Lua environment, without SD writes."""

import json
from pathlib import Path


def test_recorder_write_failures_and_point_count(device):
    suite = (Path(__file__).parent / "fixtures/gps_track.lua").read_text()
    assert device.lua_exec(
        f"return assert(load({json.dumps(suite)}))("
        "assert(ez.storage.read_embedded('$services/gps_track.lua')))"
    ) is True
