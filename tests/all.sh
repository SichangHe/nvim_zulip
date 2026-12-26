#!/bin/sh
# Every test, as CI runs them: `tests/all.sh` from the repository root. Fails when any test exits non-zero or prints a line starting with `FAIL`.
# The voice core library is the newest release, downloaded once into a fresh data directory (CI has none either), so a stale copy in
# `~/.local/share/nvim/zulip` never decides what passes. `ZULIP_VOICE_CORE_LIB=path/to/libvoice_core.so` tests a library built from a checkout instead.
tests="tests/run.lua tests/core_voice.lua tests/warm_order.lua tests/threads_order.lua tests/fixes_reading.lua tests/voice.lua tests/switching.lua tests/events.lua tests/local_tts.lua tests/update.lua tests/reload.lua tests/switch_speed.lua tests/cache_events.lua tests/core_hash.lua tests/send_fast.lua tests/reply_target.lua tests/restart_layout.lua tests/send_once.lua tests/send_waiting.lua tests/tone_silence.lua tests/amh_replace.lua tests/sidebar_view.lua tests/all_topics.lua tests/notify_lid.lua tests/position_after.lua tests/one_sound.lua tests/loading_sound.lua tests/hold_leadin.lua tests/kws.lua tests/kws_partial.lua tests/clip_end.lua tests/mic_lost.lua tests/send_marks_nothing.lua tests/ffi_symbols.lua tests/stream_adopt.lua tests/stream_join.lua tests/pause_after_start.lua tests/exit_after_stop.lua tests/voice_latest_previous.lua tests/skip_debounce.lua tests/switch_no_loading_sound.lua tests/queue_end.lua tests/connection_sentence.lua tests/say_fallback.lua tests/problem_cues.lua tests/read_on_start.lua tests/batch_size.lua tests/prepare_ahead.lua tests/reconnect_resume.lua tests/outbox_online.lua tests/recent_voice.lua tests/recent_upload_link.lua tests/lookahead_stall.lua tests/orphans.lua tests/recent_bound.lua tests/keywords.lua tests/after_reply.lua tests/nested_stop.lua tests/speech_guard.lua"
tests="$tests tests/outbox_store.lua"
out=$(mktemp)
if [ -z "$ZULIP_VOICE_CORE_LIB" ]; then
    XDG_DATA_HOME=$(mktemp -d); export XDG_DATA_HOME
    nvim --headless -u NONE --cmd 'set rtp+=.' -c 'lua require("zulip.core").lib()' -c qa || { echo "cannot get the voice core library"; exit 1; }
fi
failed=0
for t in $tests; do
    echo "== $t"
    nvim --headless -u NONE -l "$t" >"$out" 2>&1 < /dev/null; code=$?
    tail -n 40 "$out"
    if [ $code -ne 0 ] || grep -q '^FAIL' "$out"; then echo "FAILED: $t (exit $code)"; failed=1; fi
done
rm -f "$out"
exit $failed
