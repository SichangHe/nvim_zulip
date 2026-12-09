#!/bin/sh
# The end-to-end playtests, as CI runs them: `tests/e2e/all.sh` from the repository root. Each scenario of `flows.lua` runs the real plugin and the real voice core in its own headless Neovim,
# against a fake Zulip over HTTP and fake wstt/wtts/player processes (docs/e2e.md). Fails when a scenario fails or when a known-failing one passes.
# The voice core library is the one PUBLISHED as the release (`voice-core-abi<N>`), downloaded into a fresh data directory, never a stale local file or a fresh build;
# `ZULIP_VOICE_CORE_LIB=path/to/libvoice_core.so` runs them against another library (the voice-core release workflow tests the one it is about to publish).
cd "$(dirname "$0")/../.." || exit 1
if [ -z "$ZULIP_VOICE_CORE_LIB" ]; then
    XDG_DATA_HOME=$(mktemp -d); export XDG_DATA_HOME
    nvim --headless -u NONE --cmd 'set rtp+=.' -c 'lua require("zulip.core").lib()' -c qa || { echo "cannot get the voice core library"; exit 1; }
fi
for tool in python3 curl; do command -v $tool >/dev/null || { echo "needs $tool"; exit 1; }; done
list() { nvim --headless -u NONE -l tests/e2e/run.lua "$1" 2>&1 < /dev/null; }
known=" $(list --known) "
out=$(mktemp)
failed=0
for s in $(list --list); do
    echo "== e2e $s"
    timeout 180 nvim --headless -u NONE -l tests/e2e/run.lua "$s" >"$out" 2>&1 < /dev/null; code=$?
    tail -n 30 "$out"; echo
    bad=0
    if [ $code -ne 0 ] || grep -q '^FAIL' "$out"; then bad=1; fi
    case "$known" in
    *" $s "*)
        if [ $bad -eq 1 ]; then echo "KNOWN FAILING: $s (listed in flows.lua known_failing)"; else echo "FAILED: $s now passes: remove it from known_failing in tests/e2e/flows.lua"; failed=1; fi ;;
    *) [ $bad -eq 1 ] && { echo "FAILED: e2e $s (exit $code)"; failed=1; } ;;
    esac
done
rm -f "$out"
exit $failed
