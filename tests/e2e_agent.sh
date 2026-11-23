#!/bin/sh
# End-to-end check of agent integration: MCP server, setup, go.
# Usage: tests/e2e_agent.sh <zig-anything>   (needs zig and python3)
set -eu
ZA=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
ROOT=$(pwd)
PY=${PYTHON:-python3}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"

echo "== docs/tools.md is current"
"$ZA" tools --markdown | cmp - "$ROOT/docs/tools.md"

echo "== go: stops at waiting_for_port, then a (simulated) agent finishes the port"
cp "$ROOT/tests/fixtures/textkit/textkit.py" .
set +e
"$ZA" go textkit.py > go1.txt
code=$?
set -e
test "$code" -eq 3
grep -q waiting_for_port zig-anything/units/textkit/state.json
grep -q "First mismatches" zig-anything/units/textkit/TASK.md
"$ZA" go textkit.py --agent-cmd "cp $ROOT/tests/fixtures/textkit/port.zig {port}"
grep -q '"state": "enabled"' zig-anything/units/textkit/state.json

echo "== MCP server"
$PY - "$ZA" <<'PYEOF'
import json, subprocess, sys
p = subprocess.Popen([sys.argv[1], "mcp"], stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
def rpc(i, method, params=None):
    m = {"jsonrpc": "2.0", "id": i, "method": method}
    if params is not None:
        m["params"] = params
    p.stdin.write(json.dumps(m) + "\n"); p.stdin.flush()
    return json.loads(p.stdout.readline())
assert rpc(1, "initialize", {"protocolVersion": "2025-06-18"})["result"]["serverInfo"]["name"] == "zig-anything"
p.stdin.write('{"jsonrpc":"2.0","method":"notifications/initialized"}\n'); p.stdin.flush()
names = [t["name"] for t in rpc(2, "tools/list")["result"]["tools"]]
assert {"bridge", "record", "diff", "gate", "app_record", "app_replay"} <= set(names), names
r = rpc(3, "tools/call", {"name": "diff", "arguments": {"unit": "textkit", "json": True}})["result"]
assert not r["isError"], r
assert '"mismatches":[]' in r["content"][0]["text"]
r = rpc(4, "tools/call", {"name": "gate", "arguments": {}})["result"]
assert r["isError"]
assert rpc(5, "no/such")["error"]["code"] == -32601
p.stdin.close()
assert p.wait() == 0
print("mcp ok:", len(names), "tools")
PYEOF

echo "== setup: adds only its own entries and removes them again"
H="$WORK/home"
mkdir -p "$H/.codex"
printf '{"theme":"dark","mcpServers":{"other":{"command":"x"}}}\n' > "$H/.claude.json"
printf 'model = "m"\n' > "$H/.codex/config.toml"
cp "$H/.codex/config.toml" codex.orig
"$ZA" setup --home "$H" --agent claude --agent codex
"$ZA" setup --home "$H" --agent claude --agent codex >/dev/null
grep -q '"zig-anything"' "$H/.claude.json"
test "$(grep -c 'mcp_servers.zig-anything' "$H/.codex/config.toml")" -eq 1
test -f "$H/.claude/skills/zig-anything/SKILL.md"
"$ZA" setup --home "$H" --agent claude --agent codex --remove
cmp "$H/.codex/config.toml" codex.orig
$PY -c "import json,sys; d=json.load(open(sys.argv[1])); assert d=={'theme':'dark','mcpServers':{'other':{'command':'x'}}}, d" "$H/.claude.json"
test ! -f "$H/.claude/skills/zig-anything/SKILL.md"
echo "e2e agent OK"
