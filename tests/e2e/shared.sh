#!/bin/sh
# The scenarios shared with the web app, each in its own Neovim: `SHARED_TESTS=path/to/agent_manager/zulip-voice/shared-tests tests/e2e/shared.sh [NAME...]` (docs/e2e.md).
# Prints only failures. Fails when a scenario fails, or when one listed as known failing in Neovim passes. `KNOWN_MAY_PASS=1` allows the latter (this repository's CI: the list is as old as the published core). `JOBS` run at a time (default 3); the voice core library as in `all.sh`.
cd "$(dirname "$0")/../.." || exit 1
: "${SHARED_TESTS:?the directory of scenarios.json}"
if [ -z "$ZULIP_VOICE_CORE_LIB" ]; then
    XDG_DATA_HOME=$(mktemp -d); export XDG_DATA_HOME
    nvim --headless -u NONE --cmd 'set rtp+=.' -c 'lua require("zulip.core").lib()' -c qa || { echo "cannot get the voice core library"; exit 1; }
fi
list() { nvim --headless -u NONE -l tests/e2e/shared.lua "$1" 2>&1 </dev/null; }
KNOWN=" $(list --known) "; export KNOWN
names=${*:-$(list --list)}
[ -n "$names" ] || { echo "no scenarios"; exit 1; }
printf '%s\n' $names | xargs -P "${JOBS:-3}" -I{} sh -c '
    out=$(timeout 90 nvim --headless -u NONE -l tests/e2e/shared.lua {} 2>&1 </dev/null); code=$?
    bad=0; { [ $code -ne 0 ] || printf "%s\n" "$out" | grep -q "^FAIL"; } && bad=1
    case "$KNOWN" in
    *" {} "*) if [ $bad -eq 1 ]; then echo "KNOWN FAILING {}"; else echo "FAILED {}: passes now, remove its known_failing.nvim"; [ -n "$KNOWN_MAY_PASS" ] || exit 1; fi ;;
    *) [ $bad -eq 0 ] || { printf "%s\nFAILED {} (exit $code)\n" "$out"; exit 1; } ;;
    esac'
