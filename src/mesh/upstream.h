#pragma once

// The ripplebiz/MeshCore release that ezOS's protocol implementation
// (src/mesh/ plus the Lua DM / channel services) was last checked
// against. ezOS does not link MeshCore; it re-implements the wire
// format. Bump these together after re-auditing the protocol files that
// tools/meshcore/check_upstream.py reports as changed since this commit.
#define MESHCORE_UPSTREAM_TAG     "companion-v1.19.0"
#define MESHCORE_UPSTREAM_COMMIT  "a2921870ce519bc05db29e1a8aa6d717ba19624c"
#define MESHCORE_UPSTREAM_CHECKED "2026-12-19"
