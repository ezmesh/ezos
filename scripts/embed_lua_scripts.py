#!/usr/bin/env python3
"""
Embed Lua scripts into firmware binary.

Generates a C++ file with all Lua scripts compiled to Lua 5.4 bytecode.
Pipeline: source → strip comments/whitespace → compile to bytecode → embed.

Can be run:
1. As a PlatformIO pre-build script (via extra_scripts)
2. Directly from command line (python scripts/embed_lua_scripts.py)
"""

import os
import re
import sys
import subprocess
import zlib

from pathlib import Path

# Budget for everything this script embeds (Lua bytecode + markdown docs),
# applied to the deflated bytes that actually land in flash. It is a soft
# guard against runaway growth, not a hardware limit: the hard bound is the
# 4 MB app slot, enforced by the PlatformIO size check and the size gate in
# pr-build.yml (tools/size/size_report.py, which also reports per-folder
# deltas). The inflated bytes are loaded into PSRAM one module at a time,
# so the total does not matter for RAM. Keep LUA_LIMIT_* in
# tools/size/size_report.py in step.
SIZE_WARNING_THRESHOLD = 700 * 1024
SIZE_ERROR_THRESHOLD = 768 * 1024

# Lua source directory (relative to project root)
LUA_SOURCE_DIR = "lua"

# Doc source directory (relative to project root). Markdown files under this
# tree are embedded as raw bytes alongside the Lua scripts and exposed via
# the ez.docs binding. Anything under lua/docs/ is also picked up by the Lua
# embedder for back-compat, but new doc content should live here.
DOC_SOURCE_DIR = "lua/docs"

# The one non-Markdown file embedded from DOC_SOURCE_DIR (see find_doc_files).
MANUAL_TOC = "manual/toc.json"

# Virtual path prefix for embedded scripts
# C++ looks up scripts as "$boot.lua", require("ezui.core") → "$ezui/core.lua"
VIRTUAL_PREFIX = "$"

# Virtual path prefix for embedded docs (kept distinct from Lua scripts so a
# `require()` for a doc path fails fast instead of trying to execute markdown).
DOC_VIRTUAL_PREFIX = "@"


# ---------------------------------------------------------------------------
# Comment and whitespace stripping
# ---------------------------------------------------------------------------

def strip_lua_source(source: str) -> str:
    """Strip comments and collapse unnecessary whitespace from Lua source."""
    result = []
    i = 0
    n = len(source)

    while i < n:
        # Long comment: --[=*[  ...  ]=*]
        if source[i:i+4] == '--[=' or source[i:i+3] == '--[':
            # Count equals signs
            j = i + 2
            eq_count = 0
            while j < n and source[j] == '=':
                eq_count += 1
                j += 1
            if j < n and source[j] == '[':
                # Valid long comment opening, find matching close
                close = ']' + '=' * eq_count + ']'
                end = source.find(close, j + 1)
                if end >= 0:
                    i = end + len(close)
                    continue
                else:
                    # Unterminated long comment, skip rest
                    break
            # Not a valid long comment, treat -- as line comment
            end = source.find('\n', i)
            if end >= 0:
                result.append('\n')
                i = end + 1
            else:
                break
            continue

        # Line comment: -- to end of line
        if source[i:i+2] == '--':
            end = source.find('\n', i)
            if end >= 0:
                result.append('\n')
                i = end + 1
            else:
                break
            continue

        # Long string literal: [=*[ ... ]=*] (preserve as-is)
        if source[i] == '[':
            j = i + 1
            eq_count = 0
            while j < n and source[j] == '=':
                eq_count += 1
                j += 1
            if j < n and source[j] == '[':
                close = ']' + '=' * eq_count + ']'
                end = source.find(close, j + 1)
                if end >= 0:
                    result.append(source[i:end + len(close)])
                    i = end + len(close)
                    continue

        # Quoted string (preserve as-is)
        if source[i] in ('"', "'"):
            quote = source[i]
            result.append(quote)
            i += 1
            while i < n:
                if source[i] == '\\' and i + 1 < n:
                    result.append(source[i:i+2])
                    i += 2
                elif source[i] == quote:
                    result.append(quote)
                    i += 1
                    break
                else:
                    result.append(source[i])
                    i += 1
            continue

        # Regular character
        result.append(source[i])
        i += 1

    text = ''.join(result)

    # Collapse blank lines (keep single newlines for line number accuracy in errors)
    text = re.sub(r'\n[ \t]+\n', '\n\n', text)
    # Collapse runs of blank lines to single blank line
    text = re.sub(r'\n{3,}', '\n\n', text)
    # Strip trailing whitespace on each line
    text = re.sub(r'[ \t]+\n', '\n', text)
    # Strip leading/trailing whitespace
    text = text.strip() + '\n'

    return text


# ---------------------------------------------------------------------------
# Bytecode compilation
# ---------------------------------------------------------------------------

def _luac_is_32bit(luac: str) -> bool:
    """True when luac emits bytecode for 4-byte lua_Integer/lua_Number.

    The firmware VM is built with LUA_32BITS; a stock 64-bit luac 5.4
    also reports "5.4" but its chunks fail to load on the device. The
    Lua 5.4 chunk header stores Instruction, lua_Integer and lua_Number
    sizes at byte offsets 12, 13 and 14.
    """
    import tempfile
    with tempfile.TemporaryDirectory() as tmp:
        src = os.path.join(tmp, 'probe.lua')
        out = os.path.join(tmp, 'probe.luac')
        with open(src, 'w') as f:
            f.write('return 1\n')
        try:
            subprocess.run([luac, '-s', '-o', out, src], check=True,
                           capture_output=True, timeout=5)
            with open(out, 'rb') as f:
                header = f.read(15)
        except (subprocess.SubprocessError, OSError):
            return False
    if len(header) < 15 or header[13] != 4 or header[14] != 4:
        print(f"*** {luac} is not a LUA_32BITS build "
              f"(lua_Integer {header[13] if len(header) > 13 else '?'} bytes)")
        return False
    return True


def find_luac(project_root: Path) -> str:
    """Find the Lua 5.4 bytecode compiler (32-bit, matching ESP32 config).

    Returns the path to luac32 or raises SystemExit if not found.
    Build it with:
        cd .pio/libdeps/t-deck-plus/Esp32Lua/src/lua
        cc -O2 -DLUA_32BITS=1 -o ../../../../../../tools/bin/luac32 \\
            luac.c lapi.c lauxlib.c lbaselib.c lcode.c lcorolib.c \\
            lctype.c ldblib.c ldebug.c ldo.c ldump.c lfunc.c lgc.c \\
            linit.c liolib.c llex.c lmathlib.c lmem.c loadlib.c \\
            lobject.c lopcodes.c loslib.c lparser.c lstate.c lstring.c \\
            lstrlib.c ltable.c ltablib.c ltm.c lundump.c lutf8lib.c \\
            lvm.c lzio.c -lm
    """
    local_luac = project_root / "tools" / "bin" / "luac32"
    if local_luac.exists() and os.access(str(local_luac), os.X_OK):
        try:
            out = subprocess.run([str(local_luac), '-v'], capture_output=True, text=True, timeout=5)
            if '5.4' in (out.stdout + out.stderr) and _luac_is_32bit(str(local_luac)):
                return str(local_luac)
        except (subprocess.TimeoutExpired, OSError):
            pass

    print("\n*** ERROR: luac32 not found at tools/bin/luac32 ***")
    print("    Bytecode compilation is required. Build it with:")
    print("      cd .pio/libdeps/t-deck-plus/Esp32Lua/src/lua")
    print("      cc -O2 -DLUA_32BITS=1 -o ../../../../../../tools/bin/luac32 \\")
    print("          luac.c lapi.c lauxlib.c lbaselib.c lcode.c lcorolib.c \\")
    print("          lctype.c ldblib.c ldebug.c ldo.c ldump.c lfunc.c lgc.c \\")
    print("          linit.c liolib.c llex.c lmathlib.c lmem.c loadlib.c \\")
    print("          lobject.c lopcodes.c loslib.c lparser.c lstate.c lstring.c \\")
    print("          lstrlib.c ltable.c ltablib.c ltm.c lundump.c lutf8lib.c \\")
    print("          lvm.c lzio.c -lm")
    sys.exit(1)


class EmbedError(Exception):
    """A Lua script could not be compiled or embedded."""


def compile_to_bytecode(luac_path: str, source: str, chunk_name: str) -> bytes:
    """Compile Lua source to bytecode with luac.

    Raises EmbedError when luac fails, times out or cannot be started, so a
    syntax error stops the build instead of being reported and skipped.
    """
    import tempfile
    with tempfile.NamedTemporaryFile(mode='w', suffix='.lua', delete=False) as src_f:
        src_f.write(source)
        src_path = src_f.name
    out_path = src_path + '.out'
    try:
        try:
            result = subprocess.run(
                [luac_path, '-s', '-o', out_path, src_path],
                capture_output=True, text=True, timeout=10
            )
        except (subprocess.TimeoutExpired, OSError) as e:
            raise EmbedError(f"luac failed for {chunk_name}: {e}") from e
        if result.returncode != 0 or not os.path.exists(out_path):
            err = (result.stderr or result.stdout).strip() or f"exit {result.returncode}"
            raise EmbedError(f"luac failed for {chunk_name}: {err}")
        return Path(out_path).read_bytes()
    finally:
        for p in [src_path, out_path]:
            try:
                os.unlink(p)
            except OSError:
                pass


# ---------------------------------------------------------------------------
# Embedding
# ---------------------------------------------------------------------------

def escape_bytes_for_c(data: bytes) -> str:
    """Convert bytes to C byte array initializer for binary-safe embedding."""
    # For bytecode (binary data), use a byte array instead of string literal
    # to avoid hex escape ambiguity issues
    parts = []
    for i in range(0, len(data), 16):
        chunk = data[i:i+16]
        parts.append(','.join(f'0x{b:02x}' for b in chunk))
    return ','.join(parts)


def deflate_raw(data: bytes, zdict: bytes = None) -> bytes:
    """Raw deflate (no zlib header), level 9, as inflated by src/util/ez_inflate.

    With `zdict`, the stream is compressed as if `zdict` came right before
    the data, so back-references can point into it. The decoder has to
    place the same dictionary bytes in front of its output buffer
    (ez_inflate::inflate_alloc_dict).
    """
    if zdict:
        c = zlib.compressobj(9, zlib.DEFLATED, -15, 9, zdict=zdict)
    else:
        c = zlib.compressobj(9, zlib.DEFLATED, -15, 9)
    return c.compress(data) + c.flush()


# ---------------------------------------------------------------------------
# Shared deflate dictionary (issue #390)
# ---------------------------------------------------------------------------

# Deflate back-references reach at most 32 KB back, so a larger
# dictionary could not be used.
DICT_SIZE = 32 * 1024
# Segment length and d-mer length for train_dictionary(). 128/8 gave the
# smallest total on the tree at the time (k=32..256 were all within 3 KB).
DICT_SEGMENT = 128
DICT_DMER = 8
# Set EZ_LUA_DICT=0 in the environment to embed plain per-module streams
# (no dictionary), e.g. to bisect a load failure. The runtime handles both.
USE_DICT = os.environ.get("EZ_LUA_DICT", "1") != "0"


def train_dictionary(samples: list, dict_size: int = DICT_SIZE,
                     k: int = DICT_SEGMENT, d: int = DICT_DMER) -> bytes:
    """Pick a shared deflate dictionary from `samples` (a simplified COVER).

    Every d-byte substring (d-mer) is weighted by the number of modules it
    appears in, minus one, so bytes unique to one module count for
    nothing. The concatenated samples are cut into dict_size / k epochs;
    from each epoch the k-byte segment whose distinct d-mers have the
    highest total weight is taken, and the d-mers it covers drop to weight
    0 so later segments do not repeat them. Segments are ordered by score,
    best last: deflate codes short distances more cheaply, and the end of
    the dictionary sits right in front of the module being inflated.

    Deterministic for the same input, so rebuilds are reproducible.
    """
    weight = {}
    for s in samples:
        for m in {s[i:i + d] for i in range(len(s) - d + 1)}:
            weight[m] = weight.get(m, 0) + 1
    for m in weight:
        weight[m] -= 1

    data = b"".join(samples)
    n = len(data)
    epoch = max(k, n // max(1, dict_size // k))
    segs = []
    for start in range(0, max(0, n - k), epoch):
        end = min(n, start + epoch)
        best, best_pos = 0, -1
        window = {}
        score = 0
        for i in range(start, end - d + 1):
            m = data[i:i + d]
            c = window.get(m, 0)
            if c == 0:
                score += weight.get(m, 0)
            window[m] = c + 1
            j = i - (k - d + 1)
            if j >= start:
                o = data[j:j + d]
                window[o] -= 1
                if window[o] == 0:
                    score -= weight.get(o, 0)
            if j >= start - 1 and score > best:
                best, best_pos = score, i - (k - d)
        if best_pos >= 0:
            seg = data[best_pos:best_pos + k]
            for t in range(k - d + 1):
                weight[seg[t:t + d]] = 0
            segs.append((best, seg))
    segs.sort(key=lambda x: x[0])
    return b"".join(seg for _, seg in segs)[-dict_size:]


# C++ shared by both generated files: look an entry up by path and inflate it.
LOOKUP_TEMPLATE = """
static long find_{kind}(const char* path) {{
    if (!path) return -1;
    for (size_t i = 0; i < {count}; i++) {{
        if (strcmp({table}[i].path, path) == 0) return (long)i;
    }}
    return -1;
}}

bool has_{kind}(const char* path) {{ return find_{kind}(path) >= 0; }}

char* load_{kind}(const char* path, size_t* out_size) {{
    long i = find_{kind}(path);
    if (out_size) *out_size = 0;
    if (i < 0) return nullptr;
    char* buf = {inflate};
    if (buf && out_size) *out_size = {table}[i].size;
    return buf;
}}
"""


def generate_var_name(path: str) -> str:
    """Generate a valid C variable name from a path."""
    name = path.lstrip('/')
    name = ''.join(c if c.isalnum() else '_' for c in name)
    return f"lua_{name}"


def find_lua_scripts(project_root: Path) -> list:
    """Find all .lua files and return (virtual_path, file_path) tuples."""
    lua_dir = project_root / LUA_SOURCE_DIR
    if not lua_dir.exists():
        return []

    scripts = []
    for lua_file in lua_dir.rglob("*.lua"):
        relative = lua_file.relative_to(lua_dir)
        relative_str = str(relative).replace("\\", "/")
        if VIRTUAL_PREFIX.endswith("/"):
            virtual_path = VIRTUAL_PREFIX + relative_str
        else:
            virtual_path = VIRTUAL_PREFIX + relative_str
        scripts.append((virtual_path, lua_file))

    scripts.sort(key=lambda x: x[0])
    return scripts


def find_doc_files(project_root: Path) -> list:
    """Find all .md files under DOC_SOURCE_DIR, plus the manual's TOC file.

    Returns (virtual_path, file_path) tuples. Virtual paths are rooted at
    DOC_VIRTUAL_PREFIX with the DOC_SOURCE_DIR prefix stripped, so
    `lua/docs/manual/getting-started.md` becomes `@manual/getting-started.md`.
    """
    doc_dir = project_root / DOC_SOURCE_DIR
    if not doc_dir.exists():
        return []

    docs = []
    for md_file in doc_dir.rglob("*.md"):
        relative = md_file.relative_to(doc_dir)
        relative_str = str(relative).replace("\\", "/")
        virtual_path = DOC_VIRTUAL_PREFIX + relative_str
        docs.append((virtual_path, md_file))
    # The manual's reading order (group titles and page order). The Help
    # screen reads it as "@manual/toc.json" to group and sort its list, so
    # the device and the website follow the same table of contents.
    toc = doc_dir / MANUAL_TOC
    if toc.exists():
        docs.append((DOC_VIRTUAL_PREFIX + MANUAL_TOC, toc))

    docs.sort(key=lambda x: x[0])
    return docs


def generate_embedded_scripts_cpp(script_data: list, output_path: Path) -> tuple:
    """Generate the C++ file with deflated scripts.

    Returns (inflated_total, deflated_total, dict_csize) in bytes;
    deflated_total includes the deflated dictionary.
    """
    total_size = 0
    total_csize = 0
    zdict = train_dictionary([b for _, b in script_data]) if USE_DICT else b""
    dict_packed = deflate_raw(zdict) if zdict else b""

    lines = [
        "// AUTO-GENERATED FILE - DO NOT EDIT",
        "// Generated by scripts/embed_lua_scripts.py",
        "//",
        "",
        "",
        '#include "embedded_lua_scripts.h"',
        '#include "../util/ez_inflate.h"',
        '#include <cstdint>',
        '#include <cstring>',
        "",
        "namespace embedded_lua {",
        "",
    ]

    # Shared dictionary, stored deflated. ez_inflate keeps one inflated
    # copy in PSRAM after the first dictionary-coded load.
    lines.append(f"// Shared deflate dictionary: {len(zdict)} bytes, {len(dict_packed)} deflated")
    if zdict:
        lines.append(f"static const uint8_t lua_dict[] = {{{escape_bytes_for_c(dict_packed)}}};")
    else:
        lines.append("static const uint8_t lua_dict[] = {0};")
    lines.append(f"static const ez_inflate::Dictionary dict = {{lua_dict, {len(dict_packed)}, {len(zdict)}}};")
    lines.append("")
    total_csize += len(dict_packed)

    entries = []
    for virtual_path, content in script_data:
        var_name = generate_var_name(virtual_path)
        packed = deflate_raw(content, zdict)
        total_size += len(content)
        total_csize += len(packed)
        lines.append(f"// {virtual_path} ({len(content)} bytes, {len(packed)} deflated)")
        lines.append(f'static const uint8_t {var_name}[] = {{{escape_bytes_for_c(packed)}}};')
        lines.append("")
        entries.append((virtual_path, var_name, len(packed), len(content), 1 if zdict else 0))

    lines[3] = f"// Embedded scripts: {len(script_data)}, {total_size:,} bytes inflated"
    lines[4] = f"// Deflated (in flash): {total_csize:,} bytes ({total_csize/1024:.1f} KB)"

    lines.append("static const struct {")
    lines.append("    const char* path;")
    lines.append("    const uint8_t* data;")
    lines.append("    size_t csize;  // deflated bytes in flash")
    lines.append("    size_t size;   // inflated bytecode size")
    lines.append("    uint8_t dict;  // format: 1 = coded against `dict`, 0 = plain stream")
    lines.append("} scripts[] = {")
    for virtual_path, var_name, csize, size, has_dict in entries:
        lines.append(f'    {{"{virtual_path}", {var_name}, {csize}, {size}, {has_dict}}},')
    lines.append("};")
    lines.append(f"static const size_t script_count = {len(entries)};")
    lines.append(LOOKUP_TEMPLATE.format(
        kind="script", table="scripts", count="script_count",
        inflate="scripts[i].dict\n"
                "        ? ez_inflate::inflate_alloc_dict(scripts[i].data, scripts[i].csize, scripts[i].size, dict)\n"
                "        : ez_inflate::inflate_alloc(scripts[i].data, scripts[i].csize, scripts[i].size)"))
    lines.extend([
        "size_t get_script_count() { return script_count; }",
        f"size_t get_total_size() {{ return {total_size}; }}",
        "",
        "const char* get_script_path(size_t index) {",
        "    return index < script_count ? scripts[index].path : nullptr;",
        "}",
        "",
        "size_t get_script_size(size_t index) {",
        "    return index < script_count ? scripts[index].size : 0;",
        "}",
        "",
        "} // namespace embedded_lua",
        "",
    ])

    output_path.write_text('\n'.join(lines))
    return total_size, total_csize, len(dict_packed)


def generate_header(output_path: Path):
    """Generate the header file."""
    lines = [
        "// AUTO-GENERATED FILE - DO NOT EDIT",
        "// Generated by scripts/embed_lua_scripts.py",
        "",
        "#pragma once",
        "",
        "#include <cstddef>",
        "",
        "namespace embedded_lua {",
        "",
        f"// Inflate an embedded script by path (e.g. \"{VIRTUAL_PREFIX}boot.lua\") into a",
        "// new NUL-terminated PSRAM buffer the caller releases with free().",
        "// Returns nullptr if not found or out of memory.",
        "char* load_script(const char* path, size_t* out_size = nullptr);",
        "",
        "// True if an embedded script exists at path (no inflate).",
        "bool has_script(const char* path);",
        "",
        "// Get total number of embedded scripts",
        "size_t get_script_count();",
        "",
        "// Total inflated size of all embedded scripts in bytes",
        "size_t get_total_size();",
        "",
        "// Get script path by index (0 to get_script_count()-1)",
        "const char* get_script_path(size_t index);",
        "",
        "// Inflated script size by index",
        "size_t get_script_size(size_t index);",
        "",
        "} // namespace embedded_lua",
        "",
    ]
    output_path.write_text('\n'.join(lines))


def generate_docs_header(output_path: Path):
    """Generate the embedded_docs header (mirrors embedded_lua API)."""
    lines = [
        "// AUTO-GENERATED FILE - DO NOT EDIT",
        "// Generated by scripts/embed_lua_scripts.py",
        "",
        "#pragma once",
        "",
        "#include <cstddef>",
        "",
        "namespace embedded_docs {",
        "",
        f"// Get embedded doc content by path (e.g., \"{DOC_VIRTUAL_PREFIX}manual/getting-started.md\")",
        "// Inflated into a new NUL-terminated PSRAM buffer; release with free().",
        "// Returns nullptr if not found or out of memory.",
        "char* load_doc(const char* path, size_t* out_size = nullptr);",
        "",
        "bool has_doc(const char* path);",
        "",
        "// Get total number of embedded docs",
        "size_t get_doc_count();",
        "",
        "// Get doc path by index (0..get_doc_count()-1)",
        "const char* get_doc_path(size_t index);",
        "",
        "// Inflated doc size by index",
        "size_t get_doc_size(size_t index);",
        "",
        "} // namespace embedded_docs",
        "",
    ]
    output_path.write_text('\n'.join(lines))


def generate_embedded_docs_cpp(doc_data: list, output_path: Path) -> tuple:
    """Generate embedded_docs.cpp. Returns (inflated_total, deflated_total)."""
    total_size = 0
    total_csize = 0

    lines = [
        "// AUTO-GENERATED FILE - DO NOT EDIT",
        "// Generated by scripts/embed_lua_scripts.py",
        "//",
        "",
        "",
        '#include "embedded_docs.h"',
        '#include "../util/ez_inflate.h"',
        '#include <cstdint>',
        '#include <cstring>',
        "",
        "namespace embedded_docs {",
        "",
    ]

    entries = []
    for virtual_path, content in doc_data:
        var_name = "doc_" + ''.join(
            c if c.isalnum() else '_' for c in virtual_path.lstrip(DOC_VIRTUAL_PREFIX))
        packed = deflate_raw(content)
        total_size += len(content)
        total_csize += len(packed)
        lines.append(f"// {virtual_path} ({len(content)} bytes, {len(packed)} deflated)")
        lines.append(f'static const uint8_t {var_name}[] = {{{escape_bytes_for_c(packed)}}};')
        lines.append("")
        entries.append((virtual_path, var_name, len(packed), len(content)))

    lines[3] = f"// Embedded docs: {len(doc_data)}, {total_size:,} bytes inflated"
    lines[4] = f"// Deflated (in flash): {total_csize:,} bytes ({total_csize/1024:.1f} KB)"

    lines.append("static const struct {")
    lines.append("    const char* path;")
    lines.append("    const uint8_t* data;")
    lines.append("    size_t csize;")
    lines.append("    size_t size;")
    lines.append("} docs[] = {")
    for virtual_path, var_name, csize, size in entries:
        lines.append(f'    {{"{virtual_path}", {var_name}, {csize}, {size}}},')
    lines.append("};")
    lines.append(f"static const size_t doc_count_v = {len(entries)};")
    lines.append(LOOKUP_TEMPLATE.format(
        kind="doc", table="docs", count="doc_count_v",
        inflate="ez_inflate::inflate_alloc(docs[i].data, docs[i].csize, docs[i].size)"))
    lines.extend([
        "size_t get_doc_count() { return doc_count_v; }",
        "",
        "const char* get_doc_path(size_t index) {",
        "    return index < doc_count_v ? docs[index].path : nullptr;",
        "}",
        "",
        "size_t get_doc_size(size_t index) {",
        "    return index < doc_count_v ? docs[index].size : 0;",
        "}",
        "",
        "} // namespace embedded_docs",
        "",
    ])

    output_path.write_text('\n'.join(lines))
    return total_size, total_csize


def embed_doc_files(project_root: Path) -> int:
    """Embed Markdown docs alongside Lua scripts. Returns 0 on success."""
    src_dir = project_root / "src"
    output_cpp = src_dir / "lua" / "embedded_docs.cpp"
    output_h = src_dir / "lua" / "embedded_docs.h"

    docs = find_doc_files(project_root)
    if not docs:
        # Empty stubs so the C++ side compiles even with no doc content yet.
        generate_docs_header(output_h)
        output_cpp.write_text(
            "// AUTO-GENERATED FILE - DO NOT EDIT\n"
            "// No embedded docs found\n"
            '#include "embedded_docs.h"\n'
            "namespace embedded_docs {\n"
            "char* load_doc(const char*, size_t* n) { if (n) *n = 0; return nullptr; }\n"
            "bool has_doc(const char*) { return false; }\n"
            "size_t get_doc_count() { return 0; }\n"
            "const char* get_doc_path(size_t) { return nullptr; }\n"
            "size_t get_doc_size(size_t) { return 0; }\n"
            "}\n"
        )
        return 0

    print(f"Embedding {len(docs)} doc files...")
    doc_data = []
    raw_size = 0
    for virtual_path, file_path in docs:
        raw = file_path.read_bytes()
        raw_size += len(raw)
        doc_data.append((virtual_path, raw))

    generate_docs_header(output_h)
    _, total_csize = generate_embedded_docs_cpp(doc_data, output_cpp)
    print(f"  Doc raw size: {raw_size:,} bytes ({raw_size/1024:.1f} KB)")
    print(f"  Doc embedded size (deflated): {total_csize:,} bytes ({total_csize/1024:.1f} KB)")
    return total_csize


def generated_outputs(project_root: Path) -> list:
    """Generated C++ sources the firmware build compiles."""
    lua_dir = project_root / "src" / "lua"
    return [lua_dir / "embedded_lua_scripts.cpp", lua_dir / "embedded_docs.cpp"]


def embed_lua_scripts(project_root: Path) -> int:
    """Embed lua/ into the firmware sources. Returns 0 on success, 1 on error.

    On any failure (luac error, budget overrun, exception) the generated
    .cpp files are deleted before returning or re-raising. A build that
    ignored the failure would then stop at a missing source instead of
    quietly linking the Lua from the previous successful run.
    """
    try:
        result = _embed_lua_scripts(project_root)
    except BaseException as e:
        _remove_outputs(project_root)
        if isinstance(e, EmbedError):
            print(f"\n*** ERROR: {e} ***")
            return 1
        raise
    if result != 0:
        _remove_outputs(project_root)
    return result


def _remove_outputs(project_root: Path):
    for path in generated_outputs(project_root):
        try:
            path.unlink()
        except FileNotFoundError:
            pass


def _embed_lua_scripts(project_root: Path) -> int:
    src_dir = project_root / "src"
    output_cpp = src_dir / "lua" / "embedded_lua_scripts.cpp"
    output_h = src_dir / "lua" / "embedded_lua_scripts.h"

    # Embed docs first so a doc-only edit still surfaces in the build output.
    docs_size = embed_doc_files(project_root)

    scripts = find_lua_scripts(project_root)

    if not scripts:
        print(f"WARNING: No Lua scripts found in {LUA_SOURCE_DIR}/")
        generate_header(output_h)
        output_cpp.write_text(
            "// AUTO-GENERATED FILE - DO NOT EDIT\n"
            "// No Lua scripts found\n"
            '#include "embedded_lua_scripts.h"\n'
            "namespace embedded_lua {\n"
            "char* load_script(const char*, size_t* n) { if (n) *n = 0; return nullptr; }\n"
            "bool has_script(const char*) { return false; }\n"
            "size_t get_script_count() { return 0; }\n"
            "size_t get_total_size() { return 0; }\n"
            "const char* get_script_path(size_t) { return nullptr; }\n"
            "size_t get_script_size(size_t) { return 0; }\n"
            "}\n"
        )
        return 0

    print(f"Embedding {len(scripts)} Lua scripts...")

    luac = find_luac(project_root)
    print(f"  Bytecode compiler: {luac}")

    # Process each script: strip → compile to bytecode
    source_size = 0
    script_data = []

    for virtual_path, file_path in scripts:
        raw = file_path.read_text(encoding='utf-8')
        source_size += len(raw.encode('utf-8'))

        # Strip comments and whitespace
        stripped = strip_lua_source(raw)

        # Compile to bytecode
        bytecode = compile_to_bytecode(luac, stripped, virtual_path)
        script_data.append((virtual_path, bytecode))

    generate_header(output_h)
    bytecode_size, total_size, dict_csize = generate_embedded_scripts_cpp(script_data, output_cpp)
    plain_size = sum(len(deflate_raw(b)) for _, b in script_data)

    pct_saved = ((source_size - total_size) / source_size * 100) if source_size > 0 else 0
    print(f"  Source size: {source_size:,} bytes ({source_size/1024:.1f} KB)")
    print(f"  Bytecode size: {bytecode_size:,} bytes ({bytecode_size/1024:.1f} KB)")
    print(f"  Embedded size (deflated): {total_size:,} bytes ({total_size/1024:.1f} KB)")
    if dict_csize:
        print(f"    incl. shared dictionary {dict_csize/1024:.1f} KB; plain per-module "
              f"streams would be {plain_size/1024:.1f} KB (saves {(plain_size - total_size)/1024:.1f} KB)")
    print(f"  Saved vs source: {source_size - total_size:,} bytes ({pct_saved:.0f}%)")
    print(f"  Output: {output_cpp}")

    # Largest modules by embedded bytecode size, to decide which apps
    # are worth moving out of firmware into .ezpkg packages (#206).
    largest = sorted(script_data, key=lambda s: len(s[1]), reverse=True)[:15]
    print("  Largest embedded modules (bytecode):")
    for virtual_path, bytecode in largest:
        print(f"    {len(bytecode)/1024:7.1f} KB  {virtual_path}")

    # Budget: Lua and docs together.
    embedded = total_size + docs_size
    print(f"  Embedded total (Lua {total_size/1024:.1f} KB + docs {docs_size/1024:.1f} KB): "
          f"{embedded/1024:.1f} KB of the {SIZE_ERROR_THRESHOLD/1024:.0f} KB budget")
    if embedded > SIZE_ERROR_THRESHOLD:
        print(f"\n*** ERROR: Embedded Lua + docs exceed the {SIZE_ERROR_THRESHOLD/1024:.0f}KB budget! ***")
        print(f"    Current size: {embedded/1024:.1f}KB")
        return 1
    elif embedded > SIZE_WARNING_THRESHOLD:
        pct = (embedded / SIZE_ERROR_THRESHOLD) * 100
        print(f"\n*** WARNING: Embedded Lua + docs at {pct:.0f}% of the {SIZE_ERROR_THRESHOLD/1024:.0f}KB budget ***")
        print(f"    Remaining: {(SIZE_ERROR_THRESHOLD - embedded)/1024:.1f}KB")

    return 0


# PlatformIO pre-build hook. `Import` only exists when SCons runs this file;
# catch exactly that NameError so every real failure below still stops the
# build.
try:
    Import("env")  # noqa: F821
except NameError:
    env = None

if env is not None:
    cpp_defines = env.get("CPPDEFINES", [])
    build_flags = env.get("BUILD_FLAGS", [])

    # EZOS_VERSION / EZOS_BUILD_SHA / EZOS_BUILD_AT: scripts/build_version.py

    skip_embedding = False
    for d in cpp_defines:
        if isinstance(d, tuple):
            if d[0] == "NO_EMBEDDED_SCRIPTS":
                skip_embedding = True
                break
        elif d == "NO_EMBEDDED_SCRIPTS":
            skip_embedding = True
            break

    if not skip_embedding:
        skip_embedding = any("NO_EMBEDDED_SCRIPTS" in str(f) for f in build_flags)

    if skip_embedding:
        print("NO_EMBEDDED_SCRIPTS defined - skipping script embedding")
    else:
        project_dir = Path(env.get("PROJECT_DIR", "."))
        if embed_lua_scripts(project_dir) != 0:
            env.Exit(1)
            # env.Exit raises SystemExit; make sure a stub that returns
            # still fails.
            raise SystemExit(1)


def main():
    """Direct execution entry point."""
    script_dir = Path(__file__).parent
    project_root = script_dir.parent
    return embed_lua_scripts(project_root)


if __name__ == "__main__":
    sys.exit(main())
