#!/bin/sh
# Runs both mock-REAPER test suites against the Rig Scenes engine.
# Usage: run_tests.sh [path/to/rig_scenes_engine.lua]
# Defaults to the engine next to this folder. Set LUA to pick the interpreter
# (REAPER embeds Lua 5.4).
DIR="$(cd "$(dirname "$0")" && pwd)"
ENGINE="${1:-$DIR/../rig_scenes_engine.lua}"
LUA="${LUA:-lua}"
status=0
for t in test_engine.lua test_engine_multi.lua; do
  echo "== $t"
  "$LUA" "$DIR/$t" "$ENGINE" || status=1
done
exit $status
