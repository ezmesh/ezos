"""
Node drivers for the interop suite: one class for ezOS T-Decks (driven
over USB with ez_remote), one for stock MeshCore companion radios
(driven with meshcore-cli over TCP or serial).

Both expose the same small surface so scenarios can treat the four
nodes uniformly: `name`, `pub_hex`, `advert()`, `send_dm()`,
`received_dm()`, `join_channel()`, `send_channel()`, `received_channel()`.
"""

from __future__ import annotations

import ast
import hashlib
import json
import shutil
import subprocess
import time
from dataclasses import dataclass, field


def wait_until(pred, timeout: float, interval: float = 1.0):
    """Poll `pred` until it returns a truthy value or `timeout` expires."""
    end = time.time() + timeout
    while True:
        v = pred()
        if v or time.time() >= end:
            return v
        time.sleep(interval)


def channel_key_hex(password: str) -> str:
    """
    ezOS channel key derivation (ez.crypto.derive_channel_key). MeshCore
    derives a `#name` channel's key the same way from the name itself, so
    ezOS joining `#name` with password `#name` lands on the same key.
    """
    return hashlib.sha256(password.encode()).hexdigest()[:32]


def _lua_str(s: str) -> str:
    return "'" + s.replace("\\", "\\\\").replace("'", "\\'") + "'"


class TDeck:
    """ezOS T-Deck reached through tools/remote's EzRemote."""

    kind = "ezos"

    def __init__(self, label: str, remote):
        self.label = label
        self.r = remote
        info = self.lua("return {n=ez.mesh.get_node_name(), p=ez.mesh.get_public_key_hex()}")
        self.name = info["n"]
        self.pub_hex = info["p"].upper()

    def __repr__(self) -> str:
        return f"{self.label}({self.name})"

    def lua(self, code: str):
        return self.r.lua_exec(code)

    def advert(self) -> None:
        self.lua("return ez.mesh.send_announce()")

    def knows(self, pub_hex: str) -> bool:
        return bool(self.lua(
            "for _,n in ipairs(ez.mesh.get_nodes()) do "
            f"if tostring(n.pub_key_hex):upper()=={_lua_str(pub_hex.upper())} then return true end end "
            "return false"))

    def reset_path(self, peer) -> None:
        self.lua("require('services.direct_messages').clear_return_path("
                 f"{_lua_str(peer.pub_hex)}) return true")

    def has_path(self, peer) -> bool:
        return bool(self.lua("return require('services.direct_messages')"
                             f".get_return_path_bytes({_lua_str(peer.pub_hex)}) ~= nil"))

    def send_dm(self, peer, text: str, timeout: float = 40) -> bool:
        """Send a DM and wait for the ACK. True when delivered."""
        self.lua("spawn(function() require('services.direct_messages').send("
                 f"{_lua_str(peer.pub_hex)}, {_lua_str(text)}) end) return true")
        q = ("local h=require('services.direct_messages').get_history("
             f"{_lua_str(peer.pub_hex)}) or {{}} "
             f"for i=#h,math.max(1,#h-20),-1 do if h[i].text=={_lua_str(text)} then "
             "return h[i].status end end return 'missing'")
        status = wait_until(lambda: (s := self.lua(q)) == "delivered" and s, timeout, 2)
        return status == "delivered"

    def received_dm(self, peer, text: str) -> bool:
        return bool(self.lua(
            "local h=require('services.direct_messages').get_history("
            f"{_lua_str(peer.pub_hex)}) or {{}} "
            f"for i=#h,1,-1 do if h[i].text=={_lua_str(text)} and not h[i].is_self then "
            "return true end end return false"))

    def join_channel(self, name: str, password: str) -> None:
        self.lua(f"return require('services.channels').join({_lua_str(name)}, {_lua_str(password)})")

    def leave_channel(self, name: str) -> None:
        self.lua(f"return require('services.channels').leave({_lua_str(name)})")

    def send_channel(self, name: str, text: str) -> None:
        self.lua("spawn(function() require('services.channels').send("
                 f"{_lua_str(name)}, {_lua_str(text)}) end) return true")

    def received_channel(self, name: str, text: str) -> bool:
        return bool(self.lua(
            f"local h=require('services.channels').get_history({_lua_str(name)}) or {{}} "
            f"for i=#h,1,-1 do if tostring(h[i].text):find({_lua_str(text)},1,true) then "
            "return true end end return false"))

    def set_origin_hash_size(self, size: int) -> None:
        """
        Make this node originate packets with `size`-byte path hashes.

        ezOS always originates with 1-byte hashes; stock MeshCore can be
        configured for more. Wrapping ez.mesh.build_packet lets the suite
        produce multi-byte-hash traffic so the other nodes' decoders are
        exercised. FLOOD packets get this node's pubkey prefix as path;
        DIRECT packets keep their cached path and its hash size. size=1
        restores the original function.
        """
        self.lua(
            "local M=ez.mesh; "
            "if not _G.__orig_build_packet then _G.__orig_build_packet=M.build_packet end "
            f"local size={int(size)} "
            "if size<=1 then M.build_packet=_G.__orig_build_packet return true end "
            "local pk=M.get_public_key() "
            "M.build_packet=function(route, ptype, payload, path, hs) "
            "  if (route==0 or route==1) and (not path or #path==0) then "
            "    return _G.__orig_build_packet(route, ptype, payload, pk:sub(1,size), size) end "
            "  return _G.__orig_build_packet(route, ptype, payload, path, hs) end "
            "return true")


@dataclass
class Companion:
    """Stock MeshCore companion radio driven with meshcore-cli (`meshcli`)."""

    label: str
    target: str            # "tcp:<host>[:port]" or "serial:<device>"
    name: str = ""
    pub_hex: str = ""
    kind: str = "meshcore"
    _inbox: list = field(default_factory=list)

    def __post_init__(self):
        info = self.cmd("infos")[0]
        self.name = info["name"]
        self.pub_hex = info["public_key"].upper()

    def __repr__(self) -> str:
        return f"{self.label}({self.name})"

    def _conn_args(self) -> list[str]:
        kind, _, rest = self.target.partition(":")
        if kind == "tcp":
            host, _, port = rest.partition(":")
            return ["-t", host] + (["-p", port] if port else [])
        if kind == "serial":
            return ["-s", rest]
        raise ValueError(f"bad companion target {self.target!r}")

    def cmd(self, *args: str, timeout: float = 60) -> list:
        """Run chained meshcli commands with JSON output; returns parsed docs."""
        exe = shutil.which("meshcli") or shutil.which("meshcore-cli")
        out = subprocess.run([exe, "-j", *self._conn_args(), *args],
                             capture_output=True, text=True, timeout=timeout).stdout
        docs, dec, i = [], json.JSONDecoder(), 0
        while i < len(out):
            if out[i] in "{[":
                try:
                    doc, i = dec.raw_decode(out, i)
                    docs.append(doc)
                    continue
                except json.JSONDecodeError:
                    # Some commands (get_channel) print a Python repr even
                    # with -j; accept a whole line of that.
                    end = out.find("\n", i)
                    end = len(out) if end < 0 else end
                    try:
                        docs.append(ast.literal_eval(out[i:end]))
                        i = end
                        continue
                    except (ValueError, SyntaxError):
                        pass
            i += 1
        return docs

    def advert(self) -> None:
        self.cmd("advert")

    def contacts(self) -> dict:
        docs = self.cmd("contacts")
        return docs[0] if docs else {}

    def knows(self, pub_hex: str) -> bool:
        return pub_hex.lower() in self.contacts()

    def _contact_name(self, peer) -> str:
        c = self.contacts().get(peer.pub_hex.lower())
        return c["adv_name"] if c else peer.name

    def reset_path(self, peer) -> None:
        self.cmd("reset_path", self._contact_name(peer))

    def has_path(self, peer) -> bool:
        c = self.contacts().get(peer.pub_hex.lower()) or {}
        return c.get("out_path_len", -1) >= 0

    def send_dm(self, peer, text: str, timeout: float = 40) -> bool:
        docs = self.cmd("msg", self._contact_name(peer), text, "wait_ack", timeout=timeout + 20)
        return any(isinstance(d, dict) and "code" in d and "expected_ack" not in d for d in docs)

    def _sync(self) -> None:
        for doc in self.cmd("sync_msgs"):
            self._inbox.extend(doc if isinstance(doc, list) else [doc])

    def received_dm(self, peer, text: str) -> bool:
        self._sync()
        prefix = peer.pub_hex.lower()
        return any(m.get("type") == "PRIV" and m.get("text") == text
                   and prefix.startswith(m.get("pubkey_prefix", "?")) for m in self._inbox)

    def join_channel(self, name: str, password: str) -> None:
        # meshcli derives a `#name` channel's key from the name and takes
        # no key argument for it; any other name needs an explicit key.
        if name.startswith("#"):
            assert password == name, "MeshCore #channels use the name as the key source"
            self.cmd("add_channel", name)
        else:
            self.cmd("add_channel", name, channel_key_hex(password))

    def leave_channel(self, name: str) -> None:
        self.cmd("remove_channel", name)

    def _channel_idx(self, name: str) -> int:
        docs = [d for d in self.cmd("get_channel", name) if isinstance(d, dict)]
        if not docs:
            raise AssertionError(f"{self.label}: channel {name!r} not configured")
        return docs[0]["channel_idx"]

    def send_channel(self, name: str, text: str) -> None:
        idx = self._channel_idx(name)
        if idx == 0:
            raise AssertionError("refusing to send on channel 0 (Public)")
        self.cmd("chan", str(idx), text)

    def received_channel(self, name: str, text: str) -> bool:
        self._sync()
        idx = self._channel_idx(name)
        return any(m.get("type") == "CHAN" and m.get("channel_idx") == idx
                   and text in str(m.get("text", "")) for m in self._inbox)
