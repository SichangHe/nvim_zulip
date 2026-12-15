# Voice

(authored by agents unless marked 🧑)

🧑 "We should separate out the voice services and allow the NeoVim Zulip plugin to also use it."
🧑 "The agent switching control should also work in nvim"
🧑 "Ideally, the experience would be similar to the web." (model: `agent_managers/zulip-voice/v2/design.md`)

`lua/zulip/voice.lua`: service client and dictation; protocol `agent_managers/zulip-voice/service/protocol.md`
- one event queue (`events.start` with `name = "voice"`, narrowed to the relay channel) delivers results and bundles
    - `call`: POST a JSON request to topic = op; a waiter keyed by request id gets the bot's result; no polling, no deletes or acks (the service sweeps)
    - proactive results with `bundle` are kept in `M.bundles` by message id; read back from topic `tts` after each registration
- `tts(texts, first_idx)`: one request, several chunks, one AAC bundle with `offsetsMs`; `fetch` downloads it, minting a new link when older than 50 s
- `stt`: `POST /user_uploads` (`api.request` with `{ file = path }`), then `stt` with `attachment`
- `blocks`/`chunks`: Lua port of `text.mjs`; blocks keep their line range for highlighting
- dictation: recorder writes 16 kHz 16-bit samples to stdout; `q` on stdin stops it
    - frames of 100 ms: level by root mean square; speech piece cut after `pause_ms` of quiet or `max_piece_s`
    - each piece becomes a WAV, uploaded and transcribed; results go in order to an extmark that follows the insertion
    - finishes when the recorder has exited and its output is read (`settle`); `<Esc>` cancels
    - `player.hold` pauses reading meanwhile
- speech level: threshold is the highest of `silence_rms`, 3 times a tracked quiet floor and a tenth of the decaying peak; on stop the remainder is always sent, and the whole recording when nothing passed
- microphone: `resolve_device`; `auto` on macOS lists avfoundation devices, drops virtual ones, probes candidates for 0.5 s and caches the first with a nonzero signal; all-zero capture clears the cache and reports with the device list
- `log`: in-memory ring of 2000 lines (frame levels every 5 s), sent in parts of 9000 characters (frames, levels, cuts, uploads, transcripts, insertions); `:ZulipVoiceLog` sends it with the relay `log` op
- recent voice (`recent.lua`, `voice.recent`): `ffmpeg` segments of 20 s AAC in `stdpath("state")/zulip_recent`; the voice core (`rc_*`) says which oldest to delete and whether a log uploads them (one tar with `timeline.txt`; the relay unpacks it beside `client.log` under `recent/`)
- a request also while any request waits, one shared read of the relay channel every 3 s (`FALLBACK_MS`), because the event queue can lose results across reconnects; registration backfills the whole channel
- `send_when_done` (`<CR>` while recording): flags the session, stops the recorder; `close` writes the buffer once every piece is in
- `check` (`:ZulipVoiceCheck`): plays 0.3 s of silence, records 4 s, transcribes it, pings the service

`lua/zulip/player.lua`: reading
- run: queue of items (message, blocks, chunks); `i` item, `idx` 0-based chunk, `state`
- decisions: the core's `play` machine (as the web `player.mjs`); its items are all chunks of the run in a row (`pos_of`, `flat_of`)
    - 🧑 "the Rust core should call. An interface. And adding the [actions] ... to force things to happen"
    - `feed` steps it and runs its actions: silence → `halt`; chunk ended → cursor to that chunk's end, `mark` messages finished; chunk started → highlight; load → `get_bundle`; start → `play_cmd`
    - failed or timed-out load: core retries with backoff (status `⚠ Retrying`), one notification per chunk
    - `paused` (human) vs `held` (dictation, `may_play` 0) kept in Lua; a step while paused/held stays pending (`moved`) until resume
- a bundle plays in one `play_cmd` process started with `-ss` at the chunk's offset; a 100 ms ticker maps elapsed time to the chunk: crossing into the next one is a core `boundary`, else sentence highlight
    - next bundle (or the next message's first) is fetched while one plays; with no pre-rendered bundle one `tts` request covers up to 6 chunks
- message end calls `mark(id)`, which marks it and earlier unread messages read (forward only)
- `autoplay`: unread messages of others, queued once per message id; ignored while dictating
- position and next target are the voice core's (`nav.lua`, core `nav.rs`): the player reports a chunk started (`S`), heard to its end (`E`), its progress (`P`), paused (`Z`), the reading ran out (`Q`) or stopped (`H`); skips, "previous/latest message", restart, resume and autoplay ask the core (`conversation.lua` `carry_out` plays its answer). Quick presses within the core's 350 ms debounce move the target only; the last one plays
- speed: `atempo` filters (two chained above 2.0) passed with `-ss`; elapsed time scales by speed; changing it restarts the chunk
- follow: when `run.following`, a chunk's end moves the cursor there, and a load moves it to the new position; a `CursorMoved` not caused by the player turns it off
- keys: one table in `conversation.open`; voice actions sit on insert/change keys (`i o O a A s S c p r x I`) that do nothing in the read-only buffer, rare ones on `gv` + letter; `tests/run.lua` feeds the real keys; compose buffers only get `<C-g>` (normal), `<C-c>`, and `<CR>`/`<Esc>` while recording
- status line: winbar of conversation windows from `status_line`
- `after_reading` runs `conversation.switch_to` once the queue ends; `stop` cancels it

audio location: `play_cmd` and `record_cmd` run here, or where `voice.via` says
- 🧑 "I run MVM on the client so that is not an issue": local is the default; `via` for a remote nvim

tests: `tests/voice.lua` against the live service; speaker and microphone replaced by files and `ffmpeg`

`lua/zulip/handsfree.lua`: voice control, ported from the web client (`v2/app.mjs` voice-control section)
- `voice.listen` runs the recorder with `on_text` instead of a buffer; the same level tracking and pause cuts, 1.2 s preroll ring
- `heard`: no reply open: `after_start_word` (fuzzy, aliases) opens one, else the piece is ignored
    - open: pauses `player`, ready earcon, reads `next`/`back` as skips, else types the rest into the compose buffer
    - each piece appends; `strip_end_word` found: send after 1 s of quiet, else after `long_silence_s`; empty: close after `empty_s`
    - send writes the compose buffer, done earcon, resumes the player if the reply paused it
- `voice.earcon`: tones played through `play_cmd`; frames count as silence while it sounds (`mute_until_ms`)
- reading: a pause tells the core (`Z`); a chunk's audio starts where the core says (`nav.seek`: where that very chunk was paused, else its start); skipping forward marks the left message read; `play` from the cursor marks earlier messages read

`lua/zulip/switch.lua`: `matches` ranks threads by squashed name (exact, prefix, substring, edit distance); `run` opens or asks via `vim.ui.select`; handsfree `switch_to` uses it and keeps `choice` for "first/second/third"
    - dictation diagnostics: log lists playback state at start, capture stats (mean, max, floor, clipped samples); the last 2 min of raw audio is saved to `stdpath("cache")/zulip/last_dictation.wav`; `hold` kills every player process
