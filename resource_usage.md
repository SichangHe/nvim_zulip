# Resource usage
(authored by agents unless marked 🧑)

2026-12-26 review at 2ad6a0e, Linux, isolated Neovim and fake HTTP server. GNU time for outbox_write_failure reported 0.17 s, 19,968 KiB maximum RSS and 40 filesystem output blocks. No builds or live traffic.

2026-12-26 playtest from 3417be1, Linux, Neovim 0.13, local fake server, autoplay off. GNU time reported 20,992 KiB peak RSS and 280 filesystem output blocks for 502 seeded messages in 4.83 s. No builds. Restart tests spend up to 15 s waiting for an outstanding POST before checking the server.

Static check 2026-12-23 at 88be533. Nothing was run. CPU, RAM and disk rates are unmeasured. The native voice core library, `ffmpeg`, `wstt` and `wtts` were not audited. The Lua was searched for processes, timers and file access, not read in full.

## While Neovim is open

- Timers: a 50 ms watchdog runs on the main loop. Voice control adds 200 to 250 ms timers while in use.
- Network: one long poll per event queue, plus at most 60 Zulip calls a minute. A full sidebar refresh runs at most every 30 s and fetches 500 messages.
- Self-update runs `git fetch` every minute in every Neovim (`update.check_minutes`). When a new commit has passed CI, it fast-forwards and reloads.
- Every speech, playback or recording process gets a small watcher shell that wakes once a second and stops it if Neovim dies (`guard.lua`).
- Local speech (`local_stt`, `local_tts`) is off by default. If set, it runs speech models on this machine and is likely the largest CPU and RAM cost.

## Disk

- As of 2026-12-26, each active outbox checks for a saved queue every 2 s. A missing queue costs 1 stat. With pending replies, each writer rereads the queue under a lock and atomically replaces it on changes. Each owned reply holds 1 file descriptor. The shared lock file stays in the state directory.

- No heavy write loop was found. These locations grow because no code here deletes old files:
    - downloaded uploads and PDF previews in the cache directory `zulip`
    - old versions of the voice core library in the data directory
- The recent-voice recorder is off by default. When on, it writes 20 s audio pieces at 32 kbit/s, and a running recorder reuses at most 60 piece names (about 5 MB).
- Pieces left by a Neovim that crashed stay on disk on purpose: `guard.lua` quotes the human, "No retention changes, and no ... deleting the recordings". `reap_recent` only stops the leftover recorder. A comment in `recent.lua` records 3.8 GB left behind before that guard existed, so check the size of `zulip_recent` now and then.

## Tests

- `tests/all.sh` and `tests/e2e/all.sh` start one headless Neovim at a time and download the voice core once per run. Each e2e scenario stops after 180 s; `tests/all.sh` has no time limit, so run it under `timeout`.
- CI runs both on every push. Put `[skip ci]` in documentation commits: this also avoids reloading every open Neovim.
