"""
Fixtures for the four-node interop suite: two ezOS T-Decks plus two stock
MeshCore companion radios, all on the same LoRa channel.

Environment:
    EZ_TEST_DEVICE_A / EZ_TEST_DEVICE_B   T-Deck serial ports
                                           (default /dev/ttyACM0, /dev/ttyACM1)
    EZ_TEST_MC_A / EZ_TEST_MC_B           Companion targets, "tcp:<host>[:port]"
                                           or "serial:<device>". No default:
                                           without them the suite is skipped.
    EZ_TEST_MESH_TX=1                     Required. Every scenario transmits.

Only direct messages and a randomly named private channel are used --
never #Public (see CLAUDE.md).
"""

from __future__ import annotations

import os
import shutil
import sys
import time
from pathlib import Path

import pytest

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
sys.path.insert(0, str(HERE.parents[1]))          # tools/remote

from nodes import Companion, TDeck, wait_until  # noqa: E402


def pytest_collection_modifyitems(config, items):
    reason = None
    if not os.environ.get("EZ_TEST_MESH_TX"):
        reason = "interop transmits on the mesh; set EZ_TEST_MESH_TX=1"
    elif not (os.environ.get("EZ_TEST_MC_A") and os.environ.get("EZ_TEST_MC_B")):
        reason = "set EZ_TEST_MC_A / EZ_TEST_MC_B to the companion radios"
    elif not (shutil.which("meshcli") or shutil.which("meshcore-cli")):
        reason = "meshcore-cli not on PATH (pipx install meshcore-cli)"
    if reason:
        for item in items:
            item.add_marker(pytest.mark.skip(reason=reason))


@pytest.fixture(scope="session")
def nodes():
    # Reuse the T-Deck session helpers from the two-device suite. Loaded by
    # path: a plain `import conftest` would resolve to this file.
    import importlib.util
    spec = importlib.util.spec_from_file_location("e2e_conftest", HERE.parent / "e2e" / "conftest.py")
    e2e = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(e2e)

    ta = TDeck("tdeck_a", e2e._open_remote(os.environ.get("EZ_TEST_DEVICE_A", "/dev/ttyACM0"), "A"))
    tb = TDeck("tdeck_b", e2e._open_remote(os.environ.get("EZ_TEST_DEVICE_B", "/dev/ttyACM1"), "B"))
    ca = Companion("mc_a", os.environ["EZ_TEST_MC_A"])
    cb = Companion("mc_b", os.environ["EZ_TEST_MC_B"])
    all_nodes = [ta, tb, ca, cb]

    # Adverts, spaced so they don't collide on air, until everyone knows
    # everyone. Repeated a few times because a single zero-hop advert can
    # be lost to a collision with background traffic.
    def all_known():
        return all(a.knows(b.pub_hex) for a in all_nodes for b in all_nodes if a is not b)

    for _ in range(3):
        for n in all_nodes:
            n.advert()
            time.sleep(3)
        if wait_until(all_known, 15, 3):
            break
    yield {n.label: n for n in all_nodes}

    for t in (ta, tb):
        try:
            t.set_origin_hash_size(1)
        except Exception:
            pass
        e2e._exit_test_mode(t.r)
        t.r.close()
