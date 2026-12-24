# Design

(authored by agents unless marked 🧑)

🧑 request: "Yes have an agent build a Zulip nvim integration"

modules in `lua/zulip/`
- `config`: option table; `setup` overrides it in place
- `api`: async calls to the Zulip REST API through `curl`
    - `on_done(err, result)` on the main loop; errors are returned, not thrown
    - `connect`: reads `zuliprc`, then `GET /users/me` for the account's user id; runs once
    - key reaches `curl` as a `-K -` config on standard input
        - why: command arguments are visible to other users of the machine
    - Zulip answers errors as JSON `result = "error"`; `msg` becomes `err`, `code` the fourth value
    - every call waits for a slot of the core's call cap: at most 60 starts a minute (the key's 200 shared with the web page's 100 and the relay's 20)
        - a `RATE_LIMIT_HIT` (another user of the key) pauses all calls for 10 s
    - returns a job; `kill` stops it whether it waits for a slot or runs
- `core`: the voice core, Rust state machines shared with the voice web app, loaded through LuaJIT FFI
    - 🧑 "Keep the core in agent manager. And. Produce public. Binarys releases through GitHub actions. And then. The Zulip plugin would just. Download that binary."
    - source `zulip-voice/core` in SichangHe/agent_manager; Verus proves each machine's rules, seeded simulations test them under faults; `src/ffi.rs` documents the C functions
    - `build.lua` (lazy.nvim runs it on install and update) and first use download release `voice-core-abi<ABI>` for this OS and CPU into `stdpath("data")/zulip/`
        - `ABI` in `core.lua` must equal `ABI` in `src/ffi.rs`; a signature change bumps both, so an older plugin keeps its release
    - one clock for every call: `vim.uv.now()`
- `events`: owns one queue while the sidebar is visible
    - 🧑 "Can it be push-based"
    - `POST /register` subscribes to `message` and `update_message_flags` before fetching the initial snapshot
    - the core's `conn` decides; this module runs the requests and feeds back outcomes
        - one request at a time; polls ask from the queue's latest event id, which never goes back
        - after registering, one `dont_block` poll; then long polls
        - failures keep the queue and retry the poll with backoff (0.5 s doubling, at most 8 s); the first failure of an outage is reported once
        - `BAD_EVENT_QUEUE_ID`: register a new queue silently, then refresh (the old one is gone, nothing to release)
        - `RATE_LIMIT_HIT`: wait 10 s, not counted as a failure
        - a poll running over 70 s is killed and retried (3 s tick)
    - curl timeout: the server's advertised long-poll timeout plus 10 s, else 100 s
    - stop cancels the poll and timers, releases the queue, ignores old callbacks
        - a registration completed after stop releases its newly created queue
    - [Zulip register API](https://zulip.com/api/register-queue): "This endpoint returns a `queue_id` and a `last_event_id`; these can be used in subsequent calls to the \"events\" endpoint to request events from the Zulip server using long-polling."
- `sidebar`: owns the conversation list and its buffer
    - one `GET /messages` for the newest `n_recent` messages, grouped by `conversations`
        - snapshot after registration or relevant events gives list, order and unread counts without maintaining a second message cache
        - unread: message without the `read` flag, not sent by the account itself
    - conversation: channel topic `{ stream_id, topic }` or direct message `{ user_ids }`
        - `key`: `STREAM_ID/TOPIC` with the topic in lower case, or sorted user ids joined by `,`; unique, so buffer names start with it
    - `refreshing` serializes snapshots; `pending` retains events arriving during a snapshot for another refresh
    - failed snapshots retry; generation checks ignore replies from before sidebar close
    - each refresh calls `conversation.reload_changed`
    - hiding or wiping the buffer, or exiting Neovim, stops event delivery
- `conversation`: message buffer and compose buffer per conversation key
    - `load`: `GET /messages` narrowed by `channel` + `topic` or `dm`, `apply_markdown = false` so content is the Markdown as written
        - serialize loads per buffer and coalesce concurrent requests; a failed load retries after `refresh_ms` only if the buffer is still displayed
        - `M.shown[buf]`: each message's heading and last text row (`spans`) and the unread IDs
        - `mark_seen` on `CursorMoved`: `POST /messages/flags` adds `read` to each unread message whose last row the cursor moved below, unless `mark_read = false`
        - reload keeps each window's view: cursor and top line stay on the same message at the same offset; the first load goes to the marker or the end
        - new-messages marker: a line above the first message without the `read` flag
            - `b:zulip_new_id` keeps that message across reloads, because marking read clears the flags; a later unread batch moves it
            - a cursor on the last line moves to the marker when the load found unread messages, else to the new last line
        - narrow operators `channel` and `dm` need Zulip server 9+
    - `reload_changed`: reloads a displayed buffer when `b:zulip_newest_id` differs from the list's `newest_id`
    - `goto_tag` (`gf`): `tag` takes `NAME` from `[NAME]`, `NAME.md` or a bare word; opens the sidebar row whose topic equals it ignoring case, in the current window; no match runs the built-in `gf`
        - 🧑 "should work, regardless. Of whether there is exists messages from that agent"
        - the list has the newest `n_recent` messages' topics, then every other AMH topic of a task that is not closed (`GET /users/me/ID/topics`, at most once a minute); amh opens a topic for each agent
        - a name not listed: the topics are fetched anew once (`sidebar.find_or_fetch`; also for `[switch: ]` lines and `:ZulipSwitch NAME`)
    - `compose`: one `acwrite` buffer; `BufWriteCmd` sends, so `:w` works
    - `send`: `POST /messages`, `type` `stream` or `direct`; then deletes the compose buffer and reloads
        - each message moves through the core's `outbox` machine: after a post with no answer it is looked for among the conversation's 50 newest messages (own, same text, sent since) before any new post, so it is never posted twice
        - no answer: the message moves to `stdpath("state")/zulip_outbox.json` with its machine state and is retried every 15 s and when the server answers again; a message failing only for lack of a connection is never dropped
        - refused by the server: the compose buffer stays with the error; a queued one is dropped with the error
        - a library that cannot be loaded is reported; the compose buffer stays
    - `render` prepends the server address to links starting `](/`, so Neovim can open them
- `update`: every `update.check_minutes` (1) fast-forwards to origin/main when its CI passed, then calls `reload.at_once` (any time: reading position, voice control, open session, compose text and windows are carried; a changed voice core library (checked every minute, by content hash) is loaded under its own file name, else `:restart` is announced once)
    - a changed `core.lua` or a failed reload leaves the new code for the next restart
- `reload`: loads new code in place when idle (no playback, dictation, open hands-free reply, unsent compose text; else retries every 30 s)
    - snapshot: setup options, sidebar and conversation windows with cursors (as `conversation.left`), current and previous conversation, hands-free, autoplay, follow
    - teardown: each module's stop (timers, listener, processes, queues), then every zulip buffer is wiped (their keymaps and autocmds bind old closures); windows keep a blank buffer
    - unload `zulip.*` except `core`, `setup` again, reopen windows with `conversation.open` (hands-free comes back through `state.handsfree` on the current buffer)
    - failure: tear down the partial new modules, put the old ones back in `package.loaded`, set them up again, report
    - the running `reload` is the old code: it relies only on `setup`, `toggle`, `open`, `package.loaded`
- `viz`: previews under upload links via snacks.nvim image placements
    - `uploads`: matches `/user_uploads/...` links, relative or with the server address
    - downloads once into `stdpath("cache")/zulip`; PDFs become `FILE.png`, first page by `pdftoppm`, skipped without it
    - `toggle` (`p`) flips `config.previews` and redraws every conversation buffer; off means placements cleared
- `voice`: speech through the voice service, agent switching; see [`voice.md`](voice.md)

tests
- `tests/events.lua`: real curl requests to a local HTTP fixture; heartbeat, message, read flags, cursor, in-flight snapshot event, expired queue, hide, late registration
- `tests/reload.lua`: reload to a copied newer version (one timer of each kind, keymaps call new code, state restored, busy waits) and a failing one (old code works)
- `tests/voice.lua`: live voice service round trips
- `tests/run.lua`: pure checks, outbox offline and lost-answer cases (no second post), then sidebar, open, compose, send, quote against the live server
    - sends to the account itself; `mark_read = false` so a bot account's flags stay untouched
