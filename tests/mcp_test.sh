#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$(pwd)"
BIN="$ROOT/bin/ovp"

TEST_PNG="/tmp/ovp_mcp_test.png"
python3 - "$TEST_PNG" <<'PY'
import sys
from PIL import Image, ImageDraw, ImageFont

img = Image.new("RGB", (1200, 320), "white")
draw = ImageDraw.Draw(img)
font = None
for fp in [
    "/System/Library/Fonts/Menlo.ttc",
    "/System/Library/Fonts/Supplemental/Arial.ttf",
    "/System/Library/Fonts/Helvetica.ttc",
]:
    try:
        font = ImageFont.truetype(fp, 40)
        break
    except Exception:
        pass
if font is None:
    font = ImageFont.load_default()
draw.text((50, 60), "4111 1111 1111 1111", fill="black", font=font)
draw.text((50, 160), "test@example.com", fill="black", font=font)
img.save(sys.argv[1])
PY

python3 - "$BIN" "$TEST_PNG" <<'PY'
import json
import subprocess
import sys

bin_path = sys.argv[1]
png_path = sys.argv[2]

requests = [
    {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05", "capabilities": {}, "clientInfo": {"name": "test", "version": "1.0"}}},
    {"jsonrpc": "2.0", "method": "notifications/initialized"},
    {"jsonrpc": "2.0", "id": 2, "method": "ping"},
    {"jsonrpc": "2.0", "id": 3, "method": "tools/list"},
    {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "ovp_windows", "arguments": {}}},
    {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "ovp_privacy_list", "arguments": {}}},
    {"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {"name": "ovp_inspect", "arguments": {"target": "window"}}},
    {"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "ovp_inspect", "arguments": {"target": "file", "path": png_path, "max_chars": 1500}}},
    {"jsonrpc": "2.0", "id": 8, "method": "nonexistent/method"},
]

payload = "\n".join(json.dumps(r) for r in requests) + "\n"
proc = subprocess.run(
    [bin_path, "mcp"],
    input=payload,
    text=True,
    capture_output=True,
    timeout=60,
)
assert proc.returncode == 0, f"ovp mcp exited {proc.returncode}: stderr={proc.stderr}"

lines = [l for l in proc.stdout.splitlines() if l != ""]
assert len(lines) == 8, f"expected 8 JSON lines (notification produces none), got {len(lines)}: {lines}"

parsed = {}
for idx, line in enumerate(lines):
    try:
        obj = json.loads(line)
    except Exception as e:
        raise AssertionError(f"line {idx} is not valid JSON: {line!r} ({e})")
    assert obj.get("jsonrpc") == "2.0", f"bad jsonrpc field: {obj}"
    parsed[obj["id"]] = obj

# 1. initialize
init = parsed[1]["result"]
assert init["protocolVersion"] == "2024-11-05", init
assert "tools" in init["capabilities"], init
assert init["serverInfo"] == {"name": "ovp", "version": "0.4.0"}, init

# 2. ping
assert parsed[2]["result"] == {}, parsed[2]

# 3. tools/list
tools = parsed[3]["result"]["tools"]
names = [t["name"] for t in tools]
expected = ["ovp_inspect", "ovp_windows", "ovp_ax_stable", "ovp_privacy_list"]
assert names == expected, f"unexpected tools: {names}"
for t in tools:
    assert len(t["description"]) <= 60, f"description too long ({len(t['description'])}): {t['name']}"
    assert "inputSchema" in t and isinstance(t["inputSchema"], dict), t

# 4. ovp_windows
win_res = parsed[4]["result"]
assert win_res.get("isError") is False, win_res
win_text = win_res["content"][0]["text"]
assert len(win_text.strip()) > 0, "ovp_windows returned empty text"

# 5. ovp_privacy_list
priv_res = parsed[5]["result"]
assert priv_res.get("isError") is False, priv_res
assert "ovp.privacy/1" in priv_res["content"][0]["text"], priv_res

# 6. bad args -> isError: true without crashing
bad_res = parsed[6]["result"]
assert bad_res.get("isError") is True, bad_res
assert "window_id" in bad_res["content"][0]["text"], bad_res

# 7. ovp_inspect applies PrivacyRedactor
insp_res = parsed[7]["result"]
assert insp_res.get("isError") is False, insp_res
insp_text = insp_res["content"][0]["text"]
assert "[redacted:card]" in insp_text, insp_text
assert "[redacted:email]" in insp_text, insp_text
assert "PRIVACY:" in insp_text, insp_text

# 8. unknown method -> -32601
err = parsed[8]["error"]
assert err["code"] == -32601, parsed[8]

print("OK: mcp_test.sh passed (8/8 JSON-RPC responses, 4 tools, privacy enforced, -32601 verified)")
print("tools:", ", ".join(names))
print("ovp_windows sample:", win_text.splitlines()[0])
print("unknown method error:", json.dumps(err))
PY

/usr/bin/trash "$TEST_PNG" 2>/dev/null || true
