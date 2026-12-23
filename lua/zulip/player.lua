--- Reading messages aloud, modeled on the web client (`agent_managers/zulip-voice/v2/design.md`).
--- A run is a queue of messages read one after another; the audio of a message arrives as bundles
--- (several chunks in one file) and each bundle plays in one process that starts at its chunk.
--- What happens when is decided by the voice core's playback state machine (`zulip-voice/core/src/play.rs`), as in the web app:
--- `feed` gives it each event and performs the actions it returns (silence, chunk ended, chunk started, load, start).
local config = require("zulip.config")
local core = require("zulip.core")
local voice = require("zulip.voice")
local nav = require("zulip.nav")
local M = {
    --- The reading in progress, or `nil`: `{ buf, key, items, i, idx, state, auto, paused, held, gen, proc, mark }`.
    --- `i` is the item and `idx` the 0-based chunk being read; `state` (`loading`, `playing`, `paused` or `error`) comes from the core;
    --- `paused` (by the human) and `held` (dictation) are why it is paused; `gen` makes callbacks of killed audio stale.
    run = nil,
    --- The core's player handle, reused by every reading.
    h = nil,
    --- Runs once when the reading ends without being stopped.
    on_idle = nil,
    --- Buffers whose window shows the status line.
    bufs = {},
    --- Every player process alive, so dictation can silence all of them.
    procs = {},
}
local ns = vim.api.nvim_create_namespace("zulip_player")
local queued = {}
local DEBOUNCE_MS = 250
local TICK_MS = 100
vim.api.nvim_set_hl(0, "ZulipReading", { default = true, link = "Visual" })

local trace = require("zulip.trace")

local function log(...)
    voice.log(...)
end

--- Who holds the reading, and when it goes on, is the core's (`hold.rs`); this performs what it returns.
local WHO = { voice = 1, actor = 2 }
local band, rshift = bit.band, bit.rshift

local function hstep(tag, a, b)
    local lib = core.lib()
    M.hh = M.hh or lib.hold_new()
    return lib.hold_step(M.hh, tag, a or 0, b or 0, core.now())
end

--- Whether something holds the reading (dictation, a sound or prompt playing).
function M.held()
    return M.hh ~= nil and band(core.lib().hold_state(M.hh), 1) == 1
end

--- Whether the human paused the reading.
function M.paused()
    return M.hh ~= nil and band(core.lib().hold_state(M.hh), 2) == 2
end

local function fail(err)
    log("player: error: %s", err)
    vim.notify("zulip voice: " .. err, vim.log.levels.ERROR)
end

--- Silence played before each start of speech, so the audio device's start-up never clips or fades in the first word.
M.LEAD_IN_MS = 100
--- 🧑 2026-12-06 "playback start fades in, so the first word is inaudible": an output device that was idle (a speaker or headset that slept) takes longer than `LEAD_IN_MS` to wake and ramps up
--- after it. When no audio of ours played in the last `WARM_MS`, the silence is `WAKE_LEAD_IN_MS` long (the human heard no gap before the first word on a device that was awake).
-- 2026-12-23: 100 and 300 ms (150 and 600 before). The silence had been missing from the laptop's own speech (32-bit samples, see `local_tts.to_16bit`), and the human now wants no waiting.
M.WAKE_LEAD_IN_MS, M.WARM_MS = 300, 5000
M.audio_end_ms = nil
--- The silence to play before this start of speech.
function M.lead_in_ms()
    return M.audio_end_ms and vim.uv.now() - M.audio_end_ms < M.WARM_MS and M.LEAD_IN_MS or M.WAKE_LEAD_IN_MS
end

--- Whether the core was last told the reading's audio is loading (tag 27). The waiting sound is the core's: it starts it 150 ms after `true`, so a quick load stays silent.
M.loading_reported = false
--- Report to the voice core whether the reading's audio is loading or retrying; only changes are sent.
local function report_loading(on)
    if M.loading_reported == on then return end
    M.loading_reported = on
    pcall(function() require("zulip.handsfree").loading(on) end)
end

--- A load (speech made and downloaded) not done after the core's `LOAD_TIMEOUT_MS` (`pace_const(4)`, 30 s, the web's too) counts as failed, which the core retries after a backoff.
--- Tests may set `M.LOAD_TIMEOUT_MS` to shorten it.
M.LOAD_TIMEOUT_MS = nil
local function load_timeout_ms() return M.LOAD_TIMEOUT_MS or core.lib().pace_const(4) end

--- The status line text: dictation, offline, reading state and autoplay.
function M.status_line()
    local run = M.run
    local dictation = voice.status()
    local parts = {}
    if dictation == "recording" then
        parts[1] = "● Recording"
    elseif dictation == "transcribing" then
        parts[1] = "Transcribing…"
    elseif run then
        parts[1] = ({ loading = "… Loading", playing = "▶ Playing", paused = "⏸ Paused", error = "⚠ Retrying" })[run.state] or "… Loading"
        parts[1] = ("%s %d/%d"):format(parts[1], run.i, #run.items)
    else
        parts[1] = "Idle"
    end
    if voice.status() == "offline" then
        parts[#parts + 1] = "offline"
    end
    local control = require("zulip.handsfree").label()
    if control then
        parts[#parts + 1] = control .. " (" .. config.voice.keys.handsfree .. " to stop)"
    else
        parts[#parts + 1] = "voice control off (" .. config.voice.keys.handsfree .. " to start)"
    end
    parts[#parts + 1] = ("%.1fx"):format(config.voice.speed)
    if run then
        parts[#parts + 1] = run.following and "follow" or "follow off"
    end
    parts[#parts + 1] = "autoplay " .. (config.voice.autoplay and "on" or "off")
    local keys = config.voice.keys
    if dictation == "recording" then
        parts[#parts + 1] = "<CR> in compose sends · <Esc> cancels · " .. keys.dictate .. " stops"
    else
        parts[#parts + 1] = keys.prefix .. "? keys"
    end
    return " " .. table.concat(parts, " · "):gsub("%%", "%%%%")
end

--- Show the status line in the window of each conversation buffer.
function M.paint()
    for buf in pairs(M.bufs) do
        for _, win in ipairs(vim.api.nvim_buf_is_valid(buf) and vim.fn.win_findbuf(buf) or {}) do
            vim.wo[win].winbar = "%#Comment#" .. M.status_line()
        end
    end
end

--- Mark `buf` as one whose windows show the status line, and stop following the audio when the cursor is moved by hand.
function M.attach(buf)
    M.bufs[buf] = true
    -- winbar belongs to the window, so it follows the buffer in and out of windows.
    vim.api.nvim_create_autocmd("BufWinEnter", { buffer = buf, callback = M.paint })
    vim.api.nvim_create_autocmd("BufWinLeave", {
        buffer = buf,
        callback = function(event)
            for _, win in ipairs(vim.fn.win_findbuf(event.buf)) do
                vim.wo[win].winbar = ""
            end
        end,
    })
    vim.api.nvim_create_autocmd("CursorMoved", {
        buffer = buf,
        callback = function()
            local run = M.run
            if run and run.buf == buf and run.following then
                -- 🧑 "it still does not scroll to the place where we are playing": a move the player made in a window that was not current fires
                -- CursorMoved only later, when the window is entered, and switched following off. A cursor standing where the player put it is never the human's move.
                local at = vim.api.nvim_win_get_cursor(0)
                local ours = run.last_set and at[1] == run.last_set[1] and at[2] == run.last_set[2]
                if run.expect_move or ours then
                    run.expect_move = false
                elseif vim.uv.now() >= (run.reload_until_ms or 0) then
                    run.following = false
                    require("zulip.voice").log("player: follow off: cursor moved by hand to %d:%d", at[1], at[2])
                    M.paint()
                end
            end
        end,
    })
    M.paint()
end

local RELOAD_MOVE_MS = 200

local function item_of(message)
    local parsed = voice.message(message.content)   -- the core's chunking, the same as the web app's
    local item = { message = message, blocks = parsed.blocks, chunks = parsed.chunks, local_bundles = {}, flying = {}, block_of = parsed.block_of }
    item.n = #item.chunks
    return item
end

--- The sentences of a chunk's spoken text.
local function sentences(text)
    local out = {}
    for piece in (text .. " "):gmatch("(.-[.!?]+)%s+") do
        out[#out + 1] = piece
    end
    local rest = table.concat(out, " ")
    local tail = vim.trim(text:sub(#rest + 1))
    if tail ~= "" then
        out[#out + 1] = tail
    end
    return #out > 0 and out or { text }
end

--- Index (1-based) of the sentence of `text` at `fraction` (0 to 1) of its length.
function M.sentence_at(text, fraction)
    local list, total = sentences(text), #text
    local at, seen = math.max(0, math.min(1, fraction)) * total, 0
    for i, sentence in ipairs(list) do
        seen = seen + #sentence + 1
        if at < seen then
            return i
        end
    end
    return #list
end

local function norm(word)
    return word:lower():gsub("[^%w]", "")
end

--- Where chunk `idx` of `item` sits in its block's buffer `lines`: `{ row, col, end_row, end_col }` (0-based rows into `lines`, byte columns), or nil.
--- The spoken text differs from the shown text (Markdown removed, numbers in words), so the words are aligned greedily and the chunk's first and last matched words bound it.
function M.chunk_range(lines, item, idx, sentence)
    local b = item.block_of[idx + 1]
    if not b then
        return nil
    end
    local first_chunk = idx
    while first_chunk > 0 and item.block_of[first_chunk] == b do
        first_chunk = first_chunk - 1
    end
    local speech, from, to = {}, nil, nil
    for k = first_chunk + 1, #item.chunks do
        if item.block_of[k] ~= b then
            break
        end
        local parts = { item.chunks[k] }
        if k == idx + 1 and sentence then
            parts = sentences(item.chunks[k])
        end
        for n, part in ipairs(parts) do
            local here = k == idx + 1 and (not sentence or n == math.min(sentence, #parts))
            if here then
                from = #speech + 1
            end
            for w in part:gmatch("%S+") do
                if norm(w) ~= "" then
                    speech[#speech + 1] = norm(w)
                end
            end
            if here then
                to = #speech
            end
        end
    end
    if not from or to < from then
        return nil
    end
    local tokens = {}
    for row, line in ipairs(lines) do
        local col = 1
        while true do
            local s, e = line:find("%S+", col)
            if not s then
                break
            end
            local w = norm(line:sub(s, e))
            if w ~= "" then
                tokens[#tokens + 1] = { row = row - 1, s = s - 1, e = e, w = w }
            end
            col = e + 1
        end
    end
    local at, map = 1, {}
    for i, w in ipairs(speech) do
        for j = at, math.min(#tokens, at + 4) do
            if tokens[j].w == w then
                map[i], at = j, j + 1
                break
            end
        end
    end
    local a, z
    for i = from, to do
        a = a or map[i]
    end
    for i = to, from, -1 do
        z = z or map[i]
    end
    if not (a and z) or z < a then
        return nil
    end
    return { tokens[a].row, tokens[a].s, tokens[z].row, tokens[z].e }
end

--- The chunk (0-based) of `message` to read from for a cursor at `row`, `col` (0-based) of the message's `lines` (its content as shown): the one under the cursor, else the next one below.
--- Past the last one, and in it when nothing follows the message (`newest`: where the cursor stands after a thread was opened): the whole message, 0.
-- 🧑 2026-12-23 "I should be able to start a playback in a finer granularity instead of just a message. Currently, if I press I in the middle of a message, it just starts playing at the front."
function M.chunk_at(lines, message, row, col, newest)
    local item = item_of(message)
    for idx = 0, item.n - 1 do
        local block = item.blocks[item.block_of[idx + 1]]
        if block and row <= block.last then
            local range = row >= block.first and M.chunk_range(vim.list_slice(lines, block.first + 1, block.last + 1), item, idx)
            local last_of_block = item.block_of[idx + 2] ~= item.block_of[idx + 1]
            if row < block.first or last_of_block or (range and (block.first + range[3] > row or (block.first + range[3] == row and range[4] > col))) then
                return (newest and idx == item.n - 1) and 0 or idx
            end
        end
    end
    return 0
end

--- The cursor goes to `row`, `col` of the reading's window when following; the move is not counted as the human's.
local function move_cursor(run, row, col)
    if not run.following then
        return voice.log("player: cursor stays at %d:%d: follow is off", row, col)
    end
    -- the window may be in another tab, where `bufwinid` does not look
    local wins = vim.fn.win_findbuf(run.buf)
    local win = vim.tbl_contains(wins, vim.api.nvim_get_current_win()) and vim.api.nvim_get_current_win() or wins[1]
    if not win then
        return voice.log("player: cursor stays at %d:%d: buffer %d is in no window", row, col, run.buf)
    end
    local at = vim.api.nvim_win_get_cursor(win)
    if at[1] ~= row or at[2] ~= col then
        voice.log("player: cursor to %d:%d (was %d:%d)", row, col, at[1], at[2])
        run.expect_move = win == vim.api.nvim_get_current_win()
        run.last_set = { row, col }
        vim.api.nvim_win_set_cursor(win, { row, col })
        vim.api.nvim_win_call(win, function() vim.cmd("normal! zz") end)   -- keep the reading position in view, centred
    end
end

--- The span of the message of `item` in the reading's buffer and the 1-based buffer rows `first`, `last` of its block `b`.
local function block_rows(run, item, b)
    local shown = require("zulip.conversation").shown[run.buf]
    local span = shown and vim.iter(shown.spans):find(function(candidate)
        return candidate.id == item.message.id
    end)
    local block = span and item.blocks[b or 1]
    return block and span.first + 1 + block.first, block and span.first + 1 + block.last
end

--- Put the cursor on the last word of chunk `idx` of `item`, which has just been played; the block's start when it cannot be found.
local function cursor_to_end_of(run, item, idx)
    local first, last = block_rows(run, item, item.block_of[idx + 1])
    if not first then
        return voice.log("player: no cursor move at the end of message %s chunk %d: its text is not in the buffer", tostring(item.message.id), idx)
    end
    local range = M.chunk_range(vim.api.nvim_buf_get_lines(run.buf, first - 1, last, false), item, idx)
    if range then
        move_cursor(run, first + range[3], math.max(range[4] - 1, 0))
    else
        move_cursor(run, last, 0)
    end
end

--- Highlight the block holding the chunk being read; with `follow`, move the cursor to the end of the chunk played before
--- (the start of the message for its first chunk).
local function highlight(run, follow)
    if not vim.api.nvim_buf_is_valid(run.buf) then
        return
    end
    vim.api.nvim_buf_clear_namespace(run.buf, ns, 0, -1)
    local item = run.items[run.i]
    if not item then
        return
    end
    local first, last = block_rows(run, item, item.block_of[run.idx + 1])
    if not first then
        return voice.log("player: no highlight or cursor move for message %s chunk %d: its text is not in the buffer", tostring(item.message.id), run.idx)
    end
    -- 🧑 "the web app is able to highlight only the sentence being spoken": the chunk's words are found in the block's lines; the whole block if they cannot be
    local range = M.chunk_range(vim.api.nvim_buf_get_lines(run.buf, first - 1, last, false), item, run.idx, run.sentence_for == run.idx and run.sentence or 1)
    local col = 0
    if range then
        vim.api.nvim_buf_set_extmark(run.buf, ns, first - 1 + range[1], range[2], { end_row = first - 1 + range[3], end_col = range[4], hl_group = "ZulipReading" })
        first, col = first + range[1], range[2]
    else
        vim.api.nvim_buf_set_extmark(run.buf, ns, first - 1, 0, { end_row = last, end_col = 0, hl_group = "ZulipReading", hl_eol = true })
    end
    -- 🧑 "it still does not move the cursor according to where the readback is at": with following, the cursor sits at the start of the sentence
    -- being read, moving with it (the view centred there); when a chunk ends, `feed` puts it at that chunk's end
    if follow and run.following then
        move_cursor(run, first, col)
    end
end

--- Re-highlight after the buffer `buf` reloaded.
function M.refresh(buf)
    if M.run and M.run.buf == buf then
        highlight(M.run, false)
    end
end

--- Whether the reading in progress is of `buf` and following the audio; call before `buf` reloads.
function M.is_following(buf)
    return M.run ~= nil and M.run.buf == buf and M.run.following
end

--- After `buf` reloaded while following (`was_following`, from `M.is_following`): the rewrite moved the cursor by itself,
--- which must not count as moving it by hand (`CursorMoved` comes later, hence the time window), and the view goes back to the chunk.
function M.refollow(buf, was_following)
    local run = M.run
    if was_following and run and run.buf == buf then
        run.following, run.reload_until_ms = true, vim.uv.now() + RELOAD_MOVE_MS
        highlight(run, true)
        M.paint()
    end
end

local function close_timer(run, name)
    if run[name] then
        run[name]:stop()
        run[name]:close()
        run[name] = nil
    end
end

--- Silence the audio: kill the player process and drop a pending restart; `run.gen` makes their callbacks stale.
local function halt(run)
    run.gen, run.play = run.gen + 1, nil
    close_timer(run, "debounce")
    if run.proc then
        run.proc:kill(15)
        run.proc = nil
    end
end

--- Stop reading, keeping the holds (a reading that replaces this one inherits them).
--- `replaced`: a new reading the core asked for takes its place (the core already moved on: no "stopped" to tell).
local function drop_run(replaced)
    local run = M.run
    M.run, M.on_idle = nil, nil
    report_loading(false)   -- a stopped or replaced reading loads nothing (a replacing one reports its own load)
    require("zulip.local_tts").supersede()
    if run then
        if not replaced then nav.event(run.key, "H") end   -- stopped: the core keeps where it was, to go on later
        halt(run)
        close_timer(run, "ticker")
        if vim.api.nvim_buf_is_valid(run.buf) then
            vim.api.nvim_buf_clear_namespace(run.buf, ns, 0, -1)
        end
    end
    M.paint()
end

--- Stop reading; the core keeps the position (`nav.lua`).
function M.stop()
    drop_run()
    if M.hh then core.lib().hold_step(M.hh, 7, 0, 0, core.now()) end
end

local function finish(run)
    M.run = nil
    report_loading(false)
    pcall(function() require("zulip.handsfree").queue_end() end)   -- read to its end by itself: the core plays its end tone
    if M.hh then core.lib().hold_step(M.hh, 7, 0, 0, core.now()) end
    halt(run)
    close_timer(run, "ticker")
    local on_idle = M.on_idle
    M.on_idle = nil
    if vim.api.nvim_buf_is_valid(run.buf) then
        vim.api.nvim_buf_clear_namespace(run.buf, ns, 0, -1)
    end
    M.paint()
    return on_idle and on_idle()
end

--- The request in flight that makes chunk `idx` of `item`, if any. A request older than the load budget is forgotten (its relay or engine may never answer:
--- `with_relay` waits for the event queue without a deadline), so a timed-out load's retry asks anew instead of joining it forever.
local function flight_of(item, idx)
    local now = vim.uv.now()
    for i = #item.flying, 1, -1 do
        if now - item.flying[i].at > load_timeout_ms() then table.remove(item.flying, i) end
    end
    return vim.iter(item.flying):find(function(f) return idx >= f.from and idx <= f.to end)
end

--- Where chunk `idx` of `item` gets its audio: the core's choice (`pace_source`, the web's too): 0 service, 1 local, 2 join the request in flight, 3 request it; and the bundle.
local function source_of(item, idx)
    local function fits(b)
        return type(b) == "table" and idx >= b.firstIdx and idx < b.firstIdx + #b.texts and b.texts[idx - b.firstIdx + 1] == item.chunks[idx + 1]
    end
    local svc = voice.bundle_for(item.message.id, idx)
    local loc = vim.iter(item.local_bundles):find(fits)
    if not loc then   -- made ahead by the core's Warm (its texts must still be the chunks)
        local warmed = voice.warmed[item.message.id]
        if fits(warmed) then
            local same = true
            for i, text in ipairs(warmed.texts) do same = same and text == item.chunks[warmed.firstIdx + i] end
            if same then table.insert(item.local_bundles, warmed); loc = warmed end
        end
    end
    local bits = (fits(svc) and 1 or 0) + (svc and svc.bytes and 2 or 0) + (loc and 4 or 0) + (loc and loc.bytes and 8 or 0)
        + (require("zulip.local_tts").enabled() and 16 or 0) + (flight_of(item, idx) and 32 or 0)
    local src = core.lib().pace_source(bits)
    return src, src == 0 and svc or src == 1 and loc or nil
end

--- One speech request for chunks `from` .. `from + n - 1` of `item`; `callbacks` get `(err, bundle)` once its audio is here.
local function request(item, from, n, callbacks, now)
    local flight = { from = from, to = from + n - 1, callbacks = callbacks, at = vim.uv.now(), ahead = not now }
    table.insert(item.flying, flight)
    voice.tts(vim.list_slice(item.chunks, from + 1, from + n), from, function(err, rendered)
        for i, f in ipairs(item.flying) do
            if f == flight then table.remove(item.flying, i) break end
        end
        if rendered then
            table.insert(item.local_bundles, rendered)
        end
        local function done(fetch_err)
            for _, callback in ipairs(flight.callbacks) do
                callback(err or fetch_err, rendered)
            end
        end
        if err then
            return done()
        end
        voice.fetch(rendered, done)
    -- 🧑 2026-12-22 after "next message" the loading sound played ~16 s (web, relay queued=15538ms): the look-ahead request reached the relay first and was rendered
    -- whole before the chunk waited for. Look-ahead says so (`ahead`): the relay renders what a human waits for first.
    end, { trace = now, ahead = not now })
end

--- The bundle with chunk `idx` of `item`, rendering one when nothing has it; `on_done(err, bundle)`.
--- `now`: the human waits for it (a load), so the core may split the chunk off into a request of its own (`pace_first`).
local function get_bundle(item, idx, on_done, now)
    local src, bundle = source_of(item, idx)
    if bundle then
        return voice.fetch(bundle, function(err)
            on_done(err, bundle)
        end)
    end
    if src == 2 then   -- a request in flight makes it: no request of its own
        local flight = flight_of(item, idx)
        -- 🧑 2026-12-19 "Sometimes the web app takes forever to. Play a play playback." (web reports 2026-12-22 19:01, 19:26): the chunk waited for sat in a look-ahead
        -- request, which answers only when all its chunks are made. It is asked for alone as well (once), the relay renders it first, and the first answer plays.
        -- Local speech has one engine and no priorities: its jobs of at most 3 chunks go on as they are.
        if now and flight.ahead and flight.to > flight.from and not require("zulip.local_tts").enabled() then
            local answered, failed = false, 0
            local function once(err, got)
                if err then failed = failed + 1 end
                if answered or (err and failed < 2) then return end
                answered = true
                on_done(err, got)
            end
            table.insert(flight.callbacks, once)
            voice.log("player: chunk %d is waited for inside a look-ahead request: asked for alone", idx)
            request(item, idx, 1, { once }, true)
            return
        end
        table.insert(flight.callbacks, on_done)
        return
    end
    -- the chunks from here on that nothing makes; how many go into the request and whether the first goes alone is the core's (`pace_batch`, `pace_first`,
    -- the web's rule): the service up to 12 chunks and 900 characters, local speech 3; a cold start asks for the waited-for chunk alone and the rest right behind
    local lens = {}
    for i = idx, #item.chunks - 1 do
        if i > idx and source_of(item, i) ~= 3 then break end
        lens[#lens + 1] = #item.chunks[i + 1]
    end
    local mode = require("zulip.local_tts").enabled() and 2 or 0
    local line = table.concat(lens, " ")
    local n = math.max(1, core.lib().pace_batch(line, #line, mode))
    local first = math.max(1, core.lib().pace_first(n, now and 1 or 0))
    request(item, idx, first, { on_done }, now)
    if first < n then
        request(item, idx + first, n - first, {}, false)
    end
end

--- Event tags of the core's `play_step` (`src/ffi.rs`); the core's items are the chunks of all messages of the run in a row.
local PLAY, APPEND, PAUSE, RESUME, RETRY, LOADED, STARTED, BOUNDARY, ENDED, TICK = 0, 1, 3, 4, 5, 7, 8, 9, 10, 11
--- `run.state` by the core's status; blocked does not occur here (nothing asks for a tap).
local STATES = { "idle", "loading", "playing", "paused", "paused", "error" }

--- The item and 0-based chunk of the core's item `k`; past the end, `#run.items + 1`, 0.
local function pos_of(run, k)
    for i, item in ipairs(run.items) do
        if k < item.n then
            return i, k
        end
        k = k - item.n
    end
    return #run.items + 1, 0
end

--- The core's item of chunk `idx` of item `i`.
local function flat_of(run, i, idx)
    for j = 1, i - 1 do
        idx = idx + run.items[j].n
    end
    return idx
end

local feed

--- Get the audio of the core's current item and report it loaded under the core's generation `gen`.
local function load(run, gen)
    run.i, run.idx = pos_of(run, core.lib().pl_index(M.h))
    local item = run.items[run.i]
    if not item then
        return feed(run, LOADED, gen, 0)
    end
    if not trace.active() then
        trace.begin("load")
    end
    highlight(run, true)
    M.paint()
    log("player: load message %s chunk %d of %d (%s)", tostring(item.message.id), run.idx, item.n, require("zulip.local_tts").enabled() and "local speech, service as fallback" or "voice service")
    local done = false
    local timeout = vim.uv.new_timer()
    if not M.held() then report_loading(true) end   -- a load while input holds playback is not a wait the human hears: nothing will play until the release
    local function report(err, bundle)
        if done then
            log("player: speech for chunk %d arrived after the load ended, dropped (%s)", run.idx, err and tostring(err) or "clip was made")
            return
        end
        done = true
        timeout:stop()
        timeout:close()
        -- a failed load stays "loading" (the core's player retries it after a backoff, as the web counts error-retrying as loading)
        if M.run == run and not err then report_loading(false) end
        if M.run == run and core.lib().pl_gen(M.h) == gen then
            run.bundle, run.error = bundle, err
            feed(run, LOADED, gen, err and 0 or 1)
        else
            log("player: speech for chunk %d made but not played: %s", run.idx, M.run ~= run and "the reading was replaced or stopped" or "a newer request (generation) replaced this load")
        end
    end
    local timeout_ms = load_timeout_ms()
    timeout:start(timeout_ms, 0, vim.schedule_wrap(function()
        report("no speech after " .. timeout_ms / 1000 .. " s")
    end))
    -- a jump to a chunk nothing makes yet: the look-ahead (made for where the reading was) is stale and this chunk goes first. A chunk the
    -- look-ahead already made or is making keeps it, and the jobs after it (🧑 2026-12-17 "a lot of loading sound when it should instead play":
    -- every chunk load superseded the look-ahead of that very chunk, which was then made again behind the dropped one, 2-5 s per chunk).
    -- A new reading's stale look-ahead is superseded by `drop_run`.
    if source_of(item, run.idx) == 3 then
        require("zulip.local_tts").supersede()
    end
    get_bundle(item, run.idx, function(err, bundle)
        report(err and "could not get speech for the message: " .. tostring(err), bundle)
    end, true)
end

--- While a chunk plays, what follows is made ready, as the web does: the chunks the core picks (`pace_ahead`) are asked for, and the bundles the core picks
--- (`pace_warm`: the next `WARM_AHEAD` distinct ones that exist) are downloaded, so a hand-over waits for nothing.
local function prepare_ahead(run)
    local lib = core.lib()
    local list = {}   -- {item, idx} from the playing chunk on (a bounded look: the core warms only a few bundles ahead)
    for i = run.i, #run.items do
        local item = run.items[i]
        for idx = (i == run.i and run.idx or 0), item.n - 1 do
            if #list >= 64 then break end
            list[#list + 1] = { item, idx }
        end
    end
    local ids, keys, bundles = {}, {}, {}
    for k, at in ipairs(list) do
        local _, bundle = source_of(at[1], at[2])
        if bundle and not ids[bundle] then ids[bundle] = #bundles + 1; bundles[#bundles + 1] = bundle end
        keys[k] = bundle and ids[bundle] or 0
    end
    local line = table.concat(keys, " ")
    -- asked for: the core's `pace_ahead`, the first AHEAD chunks after the playing bundle (so a 12-chunk bundle's successor is made while it plays)
    local n = lib.pace_ahead(line, #line)
    for pos in (n > 0 and require("ffi").string(lib.pace_out(), n) or ""):gmatch("%d+") do
        local at = list[tonumber(pos) + 1]
        get_bundle(at[1], at[2], function() end)
    end
    n = lib.pace_warm(line, #line)
    for pos in (n > 0 and require("ffi").string(lib.pace_out(), n) or ""):gmatch("%d+") do
        local bundle = bundles[keys[tonumber(pos) + 1]]
        if bundle and not bundle.bytes then voice.fetch(bundle, function() end) end
    end
end

--- Play `run.bundle` from the current chunk on, then report it started under the core's generation `gen`.
local function start_process(run, gen)
    local item, bundle = run.items[run.i], run.bundle
    local epoch = run.gen
    local k = run.idx - bundle.firstIdx
    -- where this chunk's audio starts is the core's: where the human paused this very chunk, else its start (a seek never goes with another chunk: 2026-12-10 "cut to ~0.3 s")
    local seek_ms = nav.seek(run.key, item.message.id, run.idx)
    local offset_ms = (bundle.offsetsMs[k + 1] or 0) + seek_ms
    local started_ms = vim.uv.now()
    local speed = config.voice.speed
    local proc_key = {}
    local bytes = bundle.bytes
    -- a WAV read from a pipe with `-ss` stops early (ffmpeg plays ~0.4-0.9 s of it, then exits 0: the wtts "plays nothing" bug, 2026-11-28),
    -- so a WAV bundle (local speech) is cut here instead and played without `-ss`
    local wav = bytes:sub(1, 4) == "RIFF" and require("zulip.local_tts").parse_wav(bytes)
    local lead_ms = M.lead_in_ms()
    local cmd = { config.voice.play_cmd[1] }
    if wav then
        local align = #wav.fmt >= 14 and (wav.fmt:byte(13) + 256 * wav.fmt:byte(14)) or 2
        local skip = math.floor(offset_ms / 1000 * wav.bytes_per_s / align) * align
        -- the lead-in absorbs the output device's start-up (it can swallow or ramp up the first ~100 ms): silence plays first, the first word starts at full level
        if skip > 0 then wav = require("zulip.local_tts").ramp_in(wav, skip) end   -- a start in the middle of a wave is a click
        local lead = wav.fmt:byte(15) == 16 and math.floor(lead_ms * speed / 1000 * wav.bytes_per_s / align) * align or 0
        bytes = require("zulip.local_tts").join_wavs({ { fmt = wav.fmt, data = ("\0"):rep(lead) .. wav.data:sub(skip + 1), bytes_per_s = wav.bytes_per_s } })
    else
        vim.list_extend(cmd, { "-ss", ("%.3f"):format(offset_ms / 1000) })
    end
    if speed ~= 1 then
        -- `atempo` takes 0.5 to 2.0, so faster speeds chain two.
        local filter = speed > 2 and ("atempo=2.0,atempo=%.3f"):format(speed / 2) or ("atempo=%.3f"):format(speed)
        vim.list_extend(cmd, { "-af", filter .. (wav and "" or (",adelay=%d:all=1"):format(lead_ms)) })
    elseif not wav then
        vim.list_extend(cmd, { "-af", ("adelay=%d:all=1"):format(lead_ms) })
    end
    vim.list_extend(cmd, vim.list_slice(config.voice.play_cmd, 2))
    log("player: start %s at chunk %d (+%d ms), %d bytes, %d chunk(s)", cmd[1], run.idx, offset_ms, #bytes, #bundle.texts)
    -- ffplay prints its status line (to stderr) once audio runs, but not at -loglevel quiet: the first such output is the "first audio" mark
    local spawn_opts = { stdin = bytes, text = false }
    local errs = ""
    if trace.active() and cmd[1]:match("ffplay$") then
        for i, a in ipairs(cmd) do
            if a == "-loglevel" and cmd[i + 1] == "quiet" then
                cmd[i + 1] = "info"
                spawn_opts.stderr = function(_, chunk)
                    if chunk then
                        if #errs < 2000 then errs = errs .. chunk end
                        vim.schedule(function()
                            trace.mark("first_audio", "first audio (approximate: first ffplay stderr output)")
                            trace.finish()
                        end)
                    end
                end
            end
        end
    end
    run.proc = voice.spawn(cmd, spawn_opts, function(result)
        result.stderr = result.stderr or errs
        M.procs[proc_key] = nil
        M.audio_end_ms = vim.uv.now()
        log("player: exit code %d after %d ms%s", result.code, vim.uv.now() - started_ms, (M.run ~= run or run.gen ~= epoch) and " (superseded)" or "")
        if M.run ~= run or run.gen ~= epoch then
            return
        end
        -- chunks the ticker had no time to report (short ones, a busy editor) end here, so the core does not replay them
        local last = bundle.firstIdx + #bundle.texts - 1
        while result.code == 0 and M.run == run and run.state == "playing" and run.idx < last do
            local idx = run.idx
            feed(run, BOUNDARY, 1)
            if run.idx == idx then
                break
            end
        end
        if M.run ~= run then
            return
        end
        halt(run)
        if result.code ~= 0 then
            M.stop()
            return fail("player (" .. cmd[1] .. ") exited with code " .. result.code .. ": " .. vim.trim(result.stderr or ""))
        end
        feed(run, ENDED)
    end)
    trace.mark("spawned", "player spawned", cmd[1])
    M.procs[proc_key] = run.proc
    run.play = { item = item, bundle = bundle, offset_ms = offset_ms, started_ms = started_ms + lead_ms, speed = speed }
    prepare_ahead(run)
    feed(run, STARTED, gen, 0)
    -- the position is this process's from now on: a pause before the first tick must not save the previous chunk's (🧑 2026-12-11 log 16:39:04: "+14692 ms, 44 bytes", an empty replay)
    if M.run == run then nav.event(run.key, ("P %d"):format(seek_ms)) end
end

--- Every `TICK_MS` of a reading: report crossing into the bundle's next chunk, highlight the sentence being spoken, and let the core
--- check for stalls and retry errors.
local function tick(run)
    local p = run.play
    if p then
        local position_ms = p.offset_ms + (vim.uv.now() - p.started_ms) * p.speed
        -- when the chunk's end is crossed is the core's (`pace_boundary`, the web's too); the process plays the bundle's chunks one after another,
        -- so the next chunk starts where this one ends, in the same audio (the bundle's last chunk ends with the process)
        local end_ms = p.bundle.offsetsMs[run.idx - p.bundle.firstIdx + 2]
        local crossed = end_ms and core.lib().pace_boundary(position_ms, end_ms, end_ms) or 0
        if crossed ~= 0 then
            return feed(run, BOUNDARY, crossed == 1 and 1 or 0)
        end
        -- the sentence inside the chunk, estimated from the elapsed share of the chunk's audio by characters
        local from_ms = p.bundle.offsetsMs[run.idx - p.bundle.firstIdx + 1] or 0
        local to_ms = p.bundle.offsetsMs[run.idx - p.bundle.firstIdx + 2] or p.bundle.durationMs or from_ms
        nav.event(run.key, ("P %d"):format(math.max(0, position_ms - from_ms)))
        local sentence = M.sentence_at(p.item.chunks[run.idx + 1] or "", to_ms > from_ms and (position_ms - from_ms) / (to_ms - from_ms) or 0)
        if sentence ~= run.sentence or run.sentence_for ~= run.idx then
            run.sentence, run.sentence_for = sentence, run.idx
            highlight(run, true)
        end
    end
    feed(run, TICK, p and 1 or 0)
end

--- 🧑 "the Rust core should call. An interface. And adding the [actions] or some sort of. Channel message send to force things to happen."
--- Step the core with an event (`tag`, `a`, `b`) and perform what it returns, in its order: silence, ended, started, request.
function feed(run, tag, a, b)
    local lib = core.lib()
    local req = lib.play_step(M.h, tag, a or 0, b or 0, M.held() and 0 or 1, core.now())
    local gen, ended, started, before = lib.pl_gen(M.h), lib.pl_ended(), lib.pl_started(), run.state
    run.state = STATES[lib.pl_status(M.h) + 1]
    if M.run == run and run.state ~= "loading" and run.state ~= "error" then report_loading(false) end
    -- a reading paused while its audio loaded (a prompt played meanwhile, as "Now on NAME" after a switch) and resumed before the audio came is still a wait the human hears
    if M.run == run and run.state == "loading" and before == "paused" and run.bundle == nil and not M.held() then report_loading(true) end
    if lib.pl_pause_audio() == 1 then
        halt(run)
    end
    if lib.pl_interrupt() == 1 then
        log("player: interrupted (%s); the core retries", run.error or "stalled")
        if not run.warned then
            run.warned = true
            fail((run.error or "playback stalled") .. "; retrying")
        end
    end
    if ended == ended then
        -- 🧑 "When a chunk of audio has been played, it should teleport the cursor. To the end of that."
        local i, idx = pos_of(run, ended)
        if run.following then
            cursor_to_end_of(run, run.items[i], idx)
        else
            log("player: chunk %d of message %s ended; the cursor stays: follow is off", idx, tostring(run.items[i] and run.items[i].message.id))
        end
        if run.items[i] then nav.event(run.key, ("E %d %d"):format(run.items[i].message.id, idx)) end   -- heard to its end: the core moves the position past it
        for j = i, pos_of(run, ended + 1) - 1 do
            if run.mark then
                run.mark(run.items[j].message.id)
            end
        end
    end
    if M.run ~= run then
        return
    end
    if started == started then
        -- 🧑 "the notice plays between chunks": the core hears every boundary, so it can place a sound there (the hands-free poll sees only the whole reading)
        if run.began then vim.schedule(function() require("zulip.handsfree").boundary() end) end
        run.began = true
        run.i, run.idx = pos_of(run, started)
        run.warned = false
        local again = run.edited and run.edited[run.items[run.i].message.id]
        if again then return vim.schedule(function() if M.run == run then M.stop() again() end end) end
        nav.event(run.key, ("S %d %d"):format(run.items[run.i].message.id, run.idx))
        if run.started then run.started(run.items[run.i].message.id) end
        highlight(run, true)
    end
    if run.state == "idle" then
        nav.event(run.key, "Q")   -- read to its end: nothing to resume in this conversation
        return finish(run)
    elseif req == 1 then
        return load(run, gen)
    elseif req == 2 then
        return start_process(run, gen)
    end
    if run.state ~= before or tag ~= TICK then
        M.paint()
    end
end

--- Read `messages` (`{ id, sender_full_name, content }`) of the conversation buffer `buf` with key `key`
--- from `idx` of the first one, replacing any reading; `mark(id)` is called as each message ends.
function M.read(buf, key, messages, idx, mark, started)
    trace.begin("read")
    drop_run(true)   -- a hold outlives the reading it was made on: the core keeps it for the next one
    local ok, lib = pcall(core.lib)
    if not ok then
        return fail(lib)
    end
    M.h = M.h or lib.play_new()
    local run = { buf = buf, key = key, following = config.voice.follow, i = 1, idx = idx or 0, gen = 0, state = "loading", items = {}, mark = mark, started = started }
    -- Speech preparation (blocks, chunking) is the slow part of opening a thread with many unread messages: only the messages up to the
    -- first one with something to say are prepared before Play; the rest are appended to the core one per loop turn.
    local later = {}
    for _, message in ipairs(messages) do
        if #later == 0 and (#run.items == 0 or run.items[#run.items].n == 0) then
            run.items[#run.items + 1] = item_of(message)
        else
            later[#later + 1] = message
        end
    end
    for _, message in ipairs(messages) do
        queued[message.id] = true
    end
    if #run.items > 0 then
        log("player: reading %d message(s) of buffer %d from chunk %d, follow %s", #run.items, buf, run.idx, run.following and "on" or "OFF (voice.follow is " .. tostring(config.voice.follow) .. ")")
        M.run = run
        local held = band(hstep(6), 8) ~= 0   -- a hold is on: this reading waits for the release instead of talking over the human
        run.ticker = vim.uv.new_timer()
        run.ticker:start(TICK_MS, TICK_MS, vim.schedule_wrap(function()
            if M.run == run then
                tick(run)
            end
        end))
        local start = flat_of(run, 1, run.idx)
        -- messages with nothing to say before the first chunk never end in the core: they are done now
        for j = 1, pos_of(run, start) - 1 do
            if run.mark and run.items[j].n == 0 then
                run.mark(run.items[j].message.id)
            end
        end
        feed(run, PLAY, flat_of(run, #run.items + 1, 0), start)
        local function prepare_next(k)
            local message = later[k]
            if not message or M.run ~= run then
                return
            end
            local item = item_of(message)
            run.items[#run.items + 1] = item
            feed(run, APPEND, item.n)
            vim.schedule(function() prepare_next(k + 1) end)
        end
        if #later > 0 then
            log("player: %d more message(s) are prepared one per loop turn", #later)
            vim.schedule(function() prepare_next(1) end)
        end
        if held then
            feed(run, PAUSE, 0)
            halt(run)
        end
    end
end

--- Message `id` of `buf` has a new text; `again()` reads it from its start. As on the web, the one being read stops, "The message was updated." is said, and the new text is read;
--- one still to come is read anew when its turn comes (its old chunks would no longer be in the buffer).
-- playtest 2026-12-23: the old text went on, with errors for rows that were gone, and the message stayed unread
function M.edited(buf, id, again)
    local run = M.run
    if not run or run.buf ~= buf then return end
    for j = run.i, #run.items do
        if run.items[j].message.id == id then
            if j > run.i then
                run.edited = run.edited or {}
                run.edited[id] = again
                return
            end
            log("player: message %d was edited while it is read: from its start", id)
            M.stop()
            require("zulip.handsfree").cue("updated")
            vim.defer_fn(function() if M.run == nil then again() end end, 700)
            return
        end
    end
end

--- Whether a speech request the reading waits for or asked ahead is in flight (chunks warmed ahead yield to it: the core's `pace_warm_wait`).
function M.requests_in_flight()
    for _, item in ipairs(M.run and M.run.items or {}) do
        if #item.flying > 0 then return true end
    end
    return false
end

--- When `config.voice.autoplay` and the unread `messages` of `buf` hold one nobody has queued yet: they join the running queue of that buffer,
--- else `start()` begins a reading (what it reads is the core's); a reading of another buffer yields only if it is autoplay.
function M.autoplay(buf, key, messages, mark, start)
    -- 🧑 "It plays back other agents' messages while I am seeing a different thread": only the conversation open now autoplays
    local current = require("zulip.conversation").current
    if not current or current.key ~= key then
        return
    end
    local fresh = vim.tbl_filter(function(message)
        return not queued[message.id]
    end, messages)
    if #fresh == 0 then
        return
    end
    -- what an arrival does is the core's (`app_arrival`, DESIGN step 5): nothing starts while the human dictates, a reply is open or command mode listens
    -- (🧑 "if I turn on autoplay, and then I. Manually open up the voice input. It doesn't pause"; 🧑 2026-12-02 "playback kept talking after command mode started");
    -- a reading of this thread goes on through it, autoplay or not (the web's rule); else autoplay starts one unless the human reads another thread
    local run, hf = M.run, require("zulip.handsfree")
    local blocked = voice.session ~= nil or hf.reply ~= nil or hf.in_command()
    local bits = 1 + (blocked and 4 or 0) + (config.voice.autoplay and 8 or 0) + ((run and run.buf == buf) and 16 or 0) + ((run and run.buf ~= buf and not run.auto) and 32 or 0) + 64
    local act = require("zulip.core").lib().app_arrival(bits)   -- 0 nothing, 2 later, 4 append, 5 start (1 heard and 3 banner do not come: it has items, nvim is never locked)
    if act == 4 then
        local more = 0
        for _, message in ipairs(fresh) do
            queued[message.id] = true
            run.items[#run.items + 1] = item_of(message)
            more = more + run.items[#run.items].n
        end
        -- the core moves the position through the messages it knows: the appended ones too
        nav.messages(key, require("zulip.conversation").shown[buf])
        return feed(run, APPEND, more)
    end
    if act ~= 5 then
        return
    end
    start()   -- what a new reading starts with is the core's (`nav.lua` "A": a reading cut off mid-chunk first, then the unread past the watermark)
    if M.run then
        M.run.auto = true
    end
end

local apply
local function start_debounce(run)
    close_timer(run, "debounce")
    run.debounce = vim.uv.new_timer()
    run.debounce:start(DEBOUNCE_MS, 0, vim.schedule_wrap(function()
        close_timer(run, "debounce")
        if M.run == run then apply(run, hstep(4)) end
    end))
end

--- Perform the effects `o` of a hold step, in the core's order.
function apply(run, o)
    if band(o, 1) ~= 0 then
        for _, proc in pairs(M.procs) do proc:kill(15) end
    end
    if run then
        local pos = band(rshift(o, 1), 3)
        if pos == 1 and run.state == "playing" then nav.event(run.key, "Z")   -- the core keeps where in the chunk it was paused
        elseif pos == 2 then nav.event(run.key, "X") end
        if band(o, 8) ~= 0 then
            feed(run, PAUSE, 0)
            halt(run)
        end
        local timer = band(rshift(o, 6), 3)
        if timer == 2 then close_timer(run, "debounce") elseif timer == 1 then start_debounce(run) end
        local resume = band(rshift(o, 4), 3)
        if resume == 2 then
            feed(run, PLAY, flat_of(run, #run.items + 1, 0), flat_of(run, run.i, run.idx))   -- from the chunk moved to
        elseif resume == 1 then
            feed(run, RESUME)
        end
    end
    return o
end

local tap_h
local TAP_STATUS = { loading = 1, playing = 2, paused = 3, error = 4 }
--- The connection to Zulip is live again after an outage: what that does is the voice core's (`tap.rs` Reconnected, as on the web; DESIGN step 4's open nvim part):
--- a reading whose audio failed is retried now (not after the backoff); a reading the human paused stays paused; one held otherwise resumes; with no reading,
--- a reading cut off in the thread shown goes on.
--- The connection to Zulip was lost: whether a reading was going on (not paused) then, the only reading a reconnect may continue.
-- 🧑 2026-12-21 "even when. Auto play is disabled. It starts playing when the laptop is. Sleeping and then waking up" (log 15:28:08: "connection back (status 0): resume"
-- with nothing playing before the sleep): a reconnect with nothing loaded resumed whatever reading had been cut off at any time.
function M.connection_lost()
    M.reading_at_drop = M.run ~= nil and not M.paused()
end

function M.reconnected()
    local lib = core.lib()
    tap_h = tap_h or lib.tap_new()
    local run = M.run
    lib.tap_step(tap_h, 8, 0, M.paused() and 128 or 0, core.now())   -- the human's pause is `hold.rs`'s: the tap machine is told it
    local status = run and (M.paused() and 3 or TAP_STATUS[run.state] or 0) or 0
    local act = lib.tap_step(tap_h, 7, status, 0, core.now())
    log("player: connection back (status %d): %s", status, ({ [0] = "nothing", [4] = "resume", [5] = "retry" })[act] or tostring(act))
    if act == 5 and run then
        feed(run, RETRY)
    elseif act == 4 then
        if run then
            M.continue()
        elseif M.reading_at_drop then
            local conv = require("zulip.conversation")
            local cur = conv.current
            local buf = cur and conv.bufs[cur.key]
            if buf and conv.resume_reading then conv.resume_reading(buf, cur) end
        end
    end
    M.reading_at_drop = nil
end

--- Pause, or resume when paused.
function M.toggle_pause()
    local o = hstep(2)
    if band(o, 256) ~= 0 then
        return vim.notify("zulip voice: nothing is playing; `gs` reads from the cursor")
    end
    local run = M.run
    if run and band(o, 0x30) ~= 0 then run.following = config.voice.follow end
    apply(run, o)
end

--- Restart playing soon at the current position; repeated moves within the delay add up.
local function restart(run)
    apply(run, hstep(3))
    run.state = "loading"
    highlight(run, true)
    M.paint()
end

--- Change the playback speed by `delta`, within 0.5 to 3.0, restarting the chunk when playing.
function M.change_speed(delta)
    config.voice.speed = math.min(3, math.max(0.5, math.floor((config.voice.speed + delta) * 10 + 0.5) / 10))
    require("zulip.state").save()
    local run = M.run
    if run and not M.paused() then
        restart(run)
    end
    M.paint()
end

--- Continue the current reading whatever stopped it: the human's pause, or a hold left behind (🧑 2026-12-01 "It got stuck after switching to an urgent thread that redirects back. It could not resume the playback, even after I said resume":
--- command mode held the reading, the switch dropped the hold without resuming, and "resume" only undid a pause). Returns whether there was a reading.
function M.continue()
    local run = M.run
    if not run then
        return false
    end
    if M.paused() then
        M.toggle_pause()
    elseif M.held() or run.state ~= "playing" then
        require("zulip.voice").log("player: resume: clearing a leftover hold (state %s)", tostring(run.state))
        apply(run, hstep(5, run.state == "playing" and 1 or 0))
        M.paint()
    end
    return true
end

--- Keep the spoken chunk in view, or stop doing so.
function M.toggle_follow()
    config.voice.follow = not config.voice.follow
    vim.notify("zulip voice: the cursor " .. (config.voice.follow and "follows" or "no longer follows") .. " the reading")
    local run = M.run
    if run then
        run.following = config.voice.follow
        highlight(run, true)
    end
    M.paint()
end

--- Replay the chunk being read from its start.
function M.replay_chunk()
    if M.run then
        restart(M.run)
    end
end

--- Run `fn` now, or when the reading in progress ends (not if it is stopped or replaced).
function M.after_reading(fn)
    if M.run then
        local prev = M.on_idle   -- queue behind an earlier waiter instead of replacing it
        M.on_idle = prev and function() prev() return fn() end or fn
    else
        fn()
    end
end

--- A short description of the playback state, for the log.
function M.describe()
    local run = M.run
    return ("run=%s state=%s processes=%d autoplay=%s"):format(run and "yes" or "no", run and run.state or "-", vim.tbl_count(M.procs), tostring(config.voice.autoplay))
end

--- Hold playback while dictating or while a sound or prompt plays (`who`: "voice" by default, "actor" for the audio actor).
--- The reading resumes only when nobody holds it any more.
function M.hold(who)
    apply(M.run, hstep(0, WHO[who or "voice"]))
    M.paint()
end

--- Resume playback held by `who`, unless someone else still holds it.
function M.release(who)
    apply(M.run, hstep(1, WHO[who or "voice"]))
    M.paint()
end

--- What the shell sees of the holders' reasons; the core releases a hold whose reason is gone for 2 s.
function M.watch_holds(actor_live, voice_live)
    local o = hstep(8, actor_live and 1 or 0, voice_live and 1 or 0)
    if o ~= 0 then
        local stale = band(rshift(o, 9), 3)
        if stale ~= 0 then
            voice.log("player: reading held for 2 s with nothing playing a sound or dictating (holders: %s): released", (stale == 3 and "voice,actor") or (stale == 1 and "voice" or "actor"))
        end
        apply(M.run, o)
        M.paint()
    end
end

return M
