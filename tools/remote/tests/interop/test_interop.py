"""
Interop scenarios between two ezOS T-Decks and two stock MeshCore
companion radios. See conftest.py for setup; README.md for the bench.

Every message carries a per-run random tag so stale history from an
earlier run can never satisfy an assertion.
"""

from __future__ import annotations

import itertools
import secrets
import time

import pytest

from nodes import wait_until

RUN = secrets.token_hex(3)
LABELS = ["tdeck_a", "tdeck_b", "mc_a", "mc_b"]
PAIRS = [(a, b) for a, b in itertools.permutations(LABELS, 2)]


def _tag(*parts: str) -> str:
    return f"it-{RUN} " + " ".join(parts)


def test_discovery(nodes):
    """Every node holds a contact for every other node after adverts."""
    missing = [f"{a}->{b}" for a, b in PAIRS
               if not nodes[a].knows(nodes[b].pub_hex)]
    assert not missing, f"unknown peers: {missing}"


@pytest.mark.parametrize("src,dst", PAIRS, ids=[f"{a}->{b}" for a, b in PAIRS])
def test_dm_matrix(nodes, src, dst):
    """DM with ACK across every ordered pair: ezOS<->ezOS, ezOS<->MeshCore, MeshCore<->MeshCore."""
    s, d = nodes[src], nodes[dst]
    text = _tag("dm", src, "to", dst)
    assert s.send_dm(d, text), f"{src} got no ACK from {dst}"
    assert wait_until(lambda: d.received_dm(s, text), 15, 2), f"{dst} has no copy of the DM"
    time.sleep(2)   # let the ACK/PATH tail clear the channel


@pytest.mark.parametrize("src,dst", [("tdeck_a", "mc_a"), ("mc_b", "tdeck_b")],
                         ids=["ezos->meshcore", "meshcore->ezos"])
def test_flood_then_direct(nodes, src, dst):
    """
    With no cached path the first DM floods; the PATH_RETURN gives the
    sender a route and the next DM goes DIRECT. Both must be ACKed.
    """
    s, d = nodes[src], nodes[dst]
    s.reset_path(d)
    assert s.send_dm(d, _tag("flood", src, dst)), "flood DM not ACKed"
    assert wait_until(lambda: s.has_path(d), 15, 2), "no path learned from PATH_RETURN"
    time.sleep(2)
    assert s.send_dm(d, _tag("direct", src, dst)), "direct DM not ACKed"


@pytest.mark.parametrize("size", [2, 3])
@pytest.mark.parametrize("dst", ["mc_a", "tdeck_b"])
def test_multibyte_path_hash(nodes, size, dst):
    """
    A T-Deck originates FLOOD traffic with `size`-byte path hashes
    (the MeshCore 1.14+ path_len encoding). Stock MeshCore and ezOS must
    both decode it, ACK, and accept the reply route.
    """
    s, d = nodes["tdeck_a"], nodes[dst]
    s.reset_path(d)
    s.set_origin_hash_size(size)
    try:
        text = _tag(f"hash{size}", "to", dst)
        assert s.send_dm(d, text), f"{dst} did not ACK a {size}-byte-hash DM"
        assert wait_until(lambda: d.received_dm(s, text), 15, 2)
    finally:
        s.set_origin_hash_size(1)
    time.sleep(2)


@pytest.fixture(scope="module")
def private_channel(nodes):
    """A throwaway channel every node joins; never #Public."""
    # A `#name` channel, keyed from its (random) name on both firmwares.
    name = f"#it{RUN}{secrets.token_hex(4)}"
    password = name
    for n in nodes.values():
        n.join_channel(name, password)
    yield name
    for n in nodes.values():
        try:
            n.leave_channel(name)
        except Exception:
            pass


@pytest.mark.parametrize("src", LABELS)
def test_private_channel(nodes, private_channel, src):
    """A GRP_TXT on a shared private channel reaches the other three nodes."""
    text = _tag("chan", "from", src)
    nodes[src].send_channel(private_channel, text)
    others = [l for l in LABELS if l != src]

    def missing():
        return [l for l in others if not nodes[l].received_channel(private_channel, text)]

    wait_until(lambda: not missing(), 25, 3)
    assert not missing(), f"channel msg from {src} not seen by {missing()}"
    time.sleep(2)
