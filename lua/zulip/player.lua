--- Reading messages aloud, modeled on the web client (`agent_managers/zulip-voice/v2/design.md`).
--- A run is a queue of messages read one after another; the audio of a message arrives as bundles
--- (several chunks in one file) and each bundle plays in one process that starts at its chunk.
local config = require("zulip.config")
local voice = require("zulip.voice")
local M = {
    --- The reading in progress, or `nil`: `{ buf, key, items, i, idx, state, auto, paused, held, gen, proc, mark }`.
    --- `i` is the item and `idx` the 0-based chunk being read; `state` is `loading`, `playing` or `paused`.
    run = nil,
    --- Where reading stopped, by conversation key: `{ id, idx }`.
    last = {},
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

local function log(...)
    voice.log(...)
end

local function fail(err)
    log("player: error: %s", err)
    vim.notify("zulip voice: " .. err, vim.log.levels.ERROR)
end

--- Loading audio longer than this ends the reading with an error instead of waiting forever.
M.LOAD_TIMEOUT_MS = 30000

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
        parts[1] = ({ loading = "… Loading", playing = "▶ Playing", paused = "⏸ Paused" })[run.state]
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
                if run.expect_move then
                    run.expect_move = false
                elseif vim.uv.now() >= (run.reload_until_ms or 0) then
                    run.following = false
                    M.paint()
                end
            end
        end,
    })
    M.paint()
end

local RELOAD_MOVE_MS = 200

local function item_of(message)
    local blocks = voice.blocks(message.content)
    local item = { message = message, blocks = blocks, chunks = voice.chunks(blocks), local_bundles = {}, waiting = {}, block_of = {} }
    for b, block in ipairs(blocks) do
        for _ = 1, #voice.chunks({ block }) do
            item.block_of[#item.block_of + 1] = b
        end
    end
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

--- The cursor goes to `row`, `col` of the reading's window when following; the move is not counted as the human's.
local function move_cursor(run, row, col)
    local win = run.following and vim.fn.bufwinid(run.buf) or -1
    local at = win ~= -1 and vim.api.nvim_win_get_cursor(win)
    if win ~= -1 and (at[1] ~= row or at[2] ~= col) then
        run.expect_move = win == vim.api.nvim_get_current_win()
        vim.api.nvim_win_set_cursor(win, { row, col })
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
        return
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
        return
    end
    -- 🧑 "the web app is able to highlight only the sentence being spoken": the chunk's words are found in the block's lines; the whole block if they cannot be
    local range = M.chunk_range(vim.api.nvim_buf_get_lines(run.buf, first - 1, last, false), item, run.idx, run.sentence_for == run.idx and run.sentence or 1)
    if range then
        vim.api.nvim_buf_set_extmark(run.buf, ns, first - 1 + range[1], range[2], { end_row = first - 1 + range[3], end_col = range[4], hl_group = "ZulipReading" })
        first = first + range[1]
    else
        vim.api.nvim_buf_set_extmark(run.buf, ns, first - 1, 0, { end_row = last, end_col = 0, hl_group = "ZulipReading", hl_eol = true })
    end
    if follow then
        if run.idx > 0 then
            -- 🧑 "move to the end of each chunk as soon as that chunk has played"
            cursor_to_end_of(run, item, run.idx - 1)
        else
            move_cursor(run, first, 0)
        end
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

local function halt(run)
    run.gen = run.gen + 1
    for _, name in ipairs({ "timer", "debounce" }) do
        if run[name] then
            run[name]:stop()
            run[name]:close()
            run[name] = nil
        end
    end
    if run.proc then
        run.proc:kill(15)
        run.proc = nil
    end
end

--- Stop reading; the position is remembered for `gp`.
function M.stop()
    local run = M.run
    M.run, M.on_idle = nil, nil
    if run then
        halt(run)
        if vim.api.nvim_buf_is_valid(run.buf) then
            vim.api.nvim_buf_clear_namespace(run.buf, ns, 0, -1)
        end
    end
    M.paint()
end

local function finish(run)
    M.run = nil
    local on_idle = M.on_idle
    M.on_idle = nil
    if vim.api.nvim_buf_is_valid(run.buf) then
        vim.api.nvim_buf_clear_namespace(run.buf, ns, 0, -1)
    end
    M.paint()
    return on_idle and on_idle()
end

--- Chunks per local speech bundle: a bundle plays only once all of it is made, so the clip that is waited for is one chunk
--- (`now`) and the ones made ahead while it plays are a few.
local LOCAL_BATCH = 3

--- The bundle with chunk `idx` of `item`, rendering one when the service did not; `on_done(err, bundle)`.
--- `now`: it is played at once, so with local speech only that chunk is made first.
local function get_bundle(item, idx, on_done, now)
    local function has(bundle)
        return idx >= bundle.firstIdx and idx < bundle.firstIdx + #bundle.texts
    end
    -- with local speech, the service's pre-rendered audio is skipped: downloading it is the latency local speech avoids
    local bundle = (not require("zulip.local_tts").enabled() and voice.bundle_for(item.message.id, idx)) or vim.iter(item.local_bundles):find(has)
    if bundle then
        return voice.fetch(bundle, function(err)
            on_done(err, bundle)
        end)
    end
    if item.waiting[idx] then
        table.insert(item.waiting[idx], on_done)
        return
    end
    item.waiting[idx] = { on_done }
    local n = require("zulip.local_tts").enabled() and (now and 1 or LOCAL_BATCH) or voice.SPEECH_BATCH
    voice.tts(vim.list_slice(item.chunks, idx + 1, idx + n), idx, function(err, rendered)
        local callbacks = item.waiting[idx]
        item.waiting[idx] = nil
        if rendered then
            table.insert(item.local_bundles, rendered)
        end
        local function done(fetch_err)
            for _, callback in ipairs(callbacks) do
                callback(err or fetch_err, rendered)
            end
        end
        if err then
            return done()
        end
        voice.fetch(rendered, done)
    end)
end

local play

--- The message of the item just read has ended: mark it read and go to the next.
local function item_done(run)
    local item = run.items[run.i]
    if run.following and item.n > 0 then
        cursor_to_end_of(run, item, item.n - 1)
    end
    if run.mark then
        run.mark(item.message.id)
    end
    run.i, run.idx = run.i + 1, 0
    if run.i > #run.items then
        return finish(run)
    end
    play(run)
end

--- Play the bundle from the current chunk on; the chunk tracked follows the elapsed time.
local function start_process(run, item, bundle)
    local gen = run.gen
    local k = run.idx - bundle.firstIdx
    local offset_ms = run.resume_ms or bundle.offsetsMs[k + 1] or 0
    run.resume_ms = nil
    local started_ms = vim.uv.now()
    local speed = config.voice.speed
    local proc_key = {}
    local bytes = bundle.bytes
    -- a WAV read from a pipe with `-ss` stops early (ffmpeg plays ~0.4-0.9 s of it, then exits 0: the mac-tts "plays nothing" bug, 2026-11-28),
    -- so a WAV bundle (local speech) is cut here instead and played without `-ss`
    local wav = bytes:sub(1, 4) == "RIFF" and require("zulip.local_tts").parse_wav(bytes)
    local cmd = { config.voice.play_cmd[1] }
    if wav then
        local align = #wav.fmt >= 14 and (wav.fmt:byte(13) + 256 * wav.fmt:byte(14)) or 2
        local skip = math.floor(offset_ms / 1000 * wav.bytes_per_s / align) * align
        bytes = require("zulip.local_tts").join_wavs({ { fmt = wav.fmt, data = wav.data:sub(skip + 1), bytes_per_s = wav.bytes_per_s } })
    else
        vim.list_extend(cmd, { "-ss", ("%.3f"):format(offset_ms / 1000) })
    end
    if speed ~= 1 then
        -- `atempo` takes 0.5 to 2.0, so faster speeds chain two.
        local filter = speed > 2 and ("atempo=2.0,atempo=%.3f"):format(speed / 2) or ("atempo=%.3f"):format(speed)
        vim.list_extend(cmd, { "-af", filter })
    end
    vim.list_extend(cmd, vim.list_slice(config.voice.play_cmd, 2))
    run.state = "playing"
    log("player: start %s at chunk %d (+%d ms), %d bytes, %d chunk(s)", cmd[1], run.idx, offset_ms, #bytes, #bundle.texts)
    run.proc = voice.spawn(cmd, { stdin = bytes, text = false }, function(result)
        M.procs[proc_key] = nil
        log("player: exit code %d after %d ms%s", result.code, vim.uv.now() - started_ms, (M.run ~= run or run.gen ~= gen) and " (superseded)" or "")
        if M.run ~= run or run.gen ~= gen then
            return
        end
        halt(run)
        if result.code ~= 0 then
            M.stop()
            return fail("player (" .. cmd[1] .. ") exited with code " .. result.code .. ": " .. vim.trim(result.stderr or ""))
        end
        local next_idx = bundle.firstIdx + #bundle.texts
        if next_idx < item.n or voice.bundle_for(item.message.id, next_idx) then
            run.idx = next_idx
            return play(run)
        end
        item_done(run)
    end)
    M.procs[proc_key] = run.proc
    run.timer = vim.uv.new_timer()
    run.timer:start(TICK_MS, TICK_MS, vim.schedule_wrap(function()
        if run.gen ~= gen then
            return
        end
        local position_ms, at = offset_ms + (vim.uv.now() - started_ms) * speed, k
        run.position_ms = position_ms
        for j, start_ms in ipairs(bundle.offsetsMs) do
            if start_ms <= position_ms then
                at = j - 1
            end
        end
        -- the sentence inside the chunk, estimated from the elapsed share of the chunk's audio by characters
        local from_ms = bundle.offsetsMs[at + 1] or 0
        local to_ms = bundle.offsetsMs[at + 2] or bundle.durationMs or from_ms
        local sentence = M.sentence_at(item.chunks[bundle.firstIdx + at + 1] or "", to_ms > from_ms and (position_ms - from_ms) / (to_ms - from_ms) or 0)
        if bundle.firstIdx + at ~= run.idx then
            run.idx = bundle.firstIdx + at
            run.sentence, run.sentence_for = sentence, run.idx
            M.last[run.key] = { id = item.message.id, idx = run.idx }
            highlight(run, true)
        elseif sentence ~= run.sentence or run.sentence_for ~= run.idx then
            run.sentence, run.sentence_for = sentence, run.idx
            highlight(run, false)
        end
    end))
    local next_idx = bundle.firstIdx + #bundle.texts
    if next_idx < item.n then
        get_bundle(item, next_idx, function() end)
    elseif run.items[run.i + 1] then
        get_bundle(run.items[run.i + 1], 0, function() end)
    end
    M.paint()
end

--- Play from the current item and chunk unless paused or dictating.
function play(run)
    if M.run ~= run then
        return
    end
    if run.paused or run.held then
        run.state = "paused"
        return M.paint()
    end
    local item = run.items[run.i]
    if item.n == 0 then
        return item_done(run)
    end
    local gen = run.gen
    run.state = "loading"
    M.last[run.key] = { id = item.message.id, idx = run.idx }
    highlight(run, true)
    M.paint()
    log("player: play message %s chunk %d of %d (%s)", tostring(item.message.id), run.idx, item.n, require("zulip.local_tts").enabled() and "local speech, service as fallback" or "voice service")
    local loaded = false
    local timeout = vim.uv.new_timer()
    timeout:start(M.LOAD_TIMEOUT_MS, 0, vim.schedule_wrap(function()
        timeout:close()
        if not loaded and M.run == run and run.gen == gen then
            M.stop()
            fail("no speech after " .. M.LOAD_TIMEOUT_MS / 1000 .. " s; reading stopped")
        end
    end))
    get_bundle(item, run.idx, function(err, bundle)
        loaded = true
        if not timeout:is_closing() then
            timeout:stop()
            timeout:close()
        end
        if M.run ~= run or run.gen ~= gen then
            return
        end
        if err then
            M.stop()
            return fail("could not get speech for the message: " .. tostring(err))
        end
        start_process(run, item, bundle)
    end, true)
end

--- Read `messages` (`{ id, sender_full_name, content }`) of the conversation buffer `buf` with key `key`
--- from `idx` of the first one, replacing any reading; `mark(id)` is called as each message ends.
function M.read(buf, key, messages, idx, mark)
    M.stop()
    local run = { buf = buf, key = key, following = config.voice.follow, i = 1, idx = idx or 0, gen = 0, items = vim.tbl_map(item_of, messages), mark = mark }
    for _, message in ipairs(messages) do
        queued[message.id] = true
    end
    if #run.items > 0 then
        M.run = run
        play(run)
    end
end

--- Read the unread `messages` of `buf` that nobody has queued yet, when `config.voice.autoplay`.
--- They join the running queue of that buffer; a reading of another buffer yields only if it is autoplay.
function M.autoplay(buf, key, messages, mark)
    -- 🧑 "if I turn on autoplay, and then I. Manually open up the voice input. It doesn't pause": nothing new starts while the human dictates or a reply is open
    if not config.voice.autoplay or voice.session or require("zulip.handsfree").reply then
        return
    end
    local fresh = vim.tbl_filter(function(message)
        return not queued[message.id]
    end, messages)
    local run = M.run
    if #fresh == 0 or (run and run.buf ~= buf and not run.auto) then
        return
    end
    if run and run.buf == buf then
        for _, message in ipairs(fresh) do
            queued[message.id] = true
            run.items[#run.items + 1] = item_of(message)
        end
        return M.paint()
    end
    M.read(buf, key, fresh, 0, mark)
    if M.run then
        M.run.auto = true
    end
end

--- Pause, or resume when paused.
function M.toggle_pause()
    local run = M.run
    if not run then
        return vim.notify("zulip voice: nothing is playing; `gs` reads from the cursor")
    end
    if run.paused then
        run.paused, run.following = false, config.voice.follow
        play(run)
    else
        run.paused = true
        run.resume_ms = run.state == "playing" and run.position_ms or nil
        halt(run)
        run.state = "paused"
        M.paint()
    end
end

--- Restart playing soon at the current position; repeated moves within the delay add up.
local function restart(run)
    halt(run)
    run.resume_ms = nil
    run.paused, run.state = false, "loading"
    highlight(run, true)
    M.paint()
    run.debounce = vim.uv.new_timer()
    run.debounce:start(DEBOUNCE_MS, 0, vim.schedule_wrap(function()
        run.debounce:close()
        run.debounce = nil
        play(run)
    end))
end

--- Change the playback speed by `delta`, within 0.5 to 3.0, restarting the chunk when playing.
function M.change_speed(delta)
    config.voice.speed = math.min(3, math.max(0.5, math.floor((config.voice.speed + delta) * 10 + 0.5) / 10))
    require("zulip.state").save()
    local run = M.run
    if run and not run.paused then
        restart(run)
    end
    M.paint()
end

--- Keep the spoken chunk in view, or stop doing so.
function M.toggle_follow()
    config.voice.follow = not config.voice.follow
    require("zulip.state").save()
    local run = M.run
    if run then
        run.following = config.voice.follow
        highlight(run, true)
    end
    M.paint()
end

--- Move `delta` (+1 or -1) chunks, across messages.
function M.step_chunk(delta)
    local run = M.run
    if not run then
        return
    end
    if delta > 0 then
        if run.idx + 1 < run.items[run.i].n then
            run.idx = run.idx + 1
        elseif run.items[run.i + 1] then
            run.i, run.idx = run.i + 1, 0
        end
    elseif run.idx > 0 then
        run.idx = run.idx - 1
    elseif run.i > 1 then
        run.i = run.i - 1
        run.idx = math.max(run.items[run.i].n - 1, 0)
    end
    restart(run)
end

--- Move to the next message, or the previous one; previous first restarts the current message.
function M.step_message(delta)
    local run = M.run
    if not run then
        return
    end
    if delta > 0 and run.items[run.i + 1] then
        if run.mark then
            run.mark(run.items[run.i].message.id)
        end
        run.i, run.idx = run.i + 1, 0
    elseif delta < 0 then
        run.i, run.idx = run.idx > 0 and run.i or math.max(run.i - 1, 1), 0
    end
    restart(run)
end

--- Replay the chunk being read from its start.
function M.replay_chunk()
    if M.run then
        restart(M.run)
    end
end

--- Replay the message being read from its first chunk.
function M.restart_message()
    local run = M.run
    if not run then
        return
    end
    run.idx = 0
    restart(run)
end

--- Run `fn` now, or when the reading in progress ends (not if it is stopped or replaced).
function M.after_reading(fn)
    if M.run then
        M.on_idle = fn
    else
        fn()
    end
end

--- A short description of the playback state, for the log.
function M.describe()
    local run = M.run
    return ("run=%s state=%s processes=%d autoplay=%s"):format(run and "yes" or "no", run and run.state or "-", vim.tbl_count(M.procs), tostring(config.voice.autoplay))
end

--- Hold playback while dictating.
function M.hold()
    for _, proc in pairs(M.procs) do
        proc:kill(15)
    end
    local run = M.run
    if run then
        run.held = true
        halt(run)
        run.state = "paused"
    end
    M.paint()
end

--- Resume playback held by dictation.
function M.release()
    local run = M.run
    if run then
        run.held = false
        play(run)
    end
    M.paint()
end

return M
