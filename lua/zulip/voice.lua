--- Client of the voice service (`agent_managers/zulip-voice/service/protocol.md`) and dictation.
--- Requests go to the private channel `config.voice.channel` as the account; results and the service's
--- pre-rendered speech bundles arrive as bot messages through one event queue.
--- Audio is recorded by a command that may run on another machine (`config.voice.via`).
local api = require("zulip.api")
local config = require("zulip.config")
local events = require("zulip.events")
local M = {
    --- Voice channel id once looked up.
    relay_id = nil,
    --- The dictation in progress, or `nil`.
    session = nil,
    --- Whether the last service call failed.
    offline = false,
    --- Pre-rendered speech bundles by message id, each `{ firstIdx, texts, offsetsMs, uri, audioURL, arrived_ms }`.
    bundles = {},
    --- The hands-free listener's session, or `nil`.
    listener = nil,
    --- Frames before this time count as silence, so our own earcons are not heard as speech.
    mute_until_ms = 0,
    --- Moving average of speech-to-text time per piece (ms), or `nil`.
    stt_ms = nil,
    --- `fn() -> pause_ms, max_piece_s` for the hands-free listener's next cut; `nil` uses `config.voice`.
    pace = nil,
    --- `fn(err)` called when the hands-free listener's recorder ended.
    on_listener_stop = nil,
}
local n_requests = 0
local waiters, ready = {}, nil
local MAX_CHUNK_CHARS = 240
local MAX_TTS_CHARS = 1800
local PREPARED_TTL_MS = 6 * 3600 * 1000
local URL_TTL_MS = 50000
local FALLBACK_MS = 3000

local function fail(err)
    vim.notify("zulip voice: " .. err, vim.log.levels.ERROR)
end

local LOG_LINES = 2000
local log_ring = {}
local log_t = {}   -- epoch ms of each line of `log_ring`: the recent-voice timeline matches lines to the audio
local log

--- Remember a line of debugging text in memory; `:ZulipVoiceLog` ships them to the service.
function log(format, ...)
    log_ring[#log_ring + 1] = os.date("%H:%M:%S ") .. format:format(...)
    local s, us = vim.uv.gettimeofday()
    log_t[#log_ring] = s * 1000 + math.floor(us / 1000)
    if #log_ring > LOG_LINES then
        table.remove(log_ring, 1)
        table.remove(log_t, 1)
    end
end

--- Seconds-per-unit words for "%/hour" style rates.
local UNIT_WORDS = { hr = "hour", h = "hour", mo = "month", yr = "year", min = "minute", sec = "second", s = "second" }
local UNITS = { "hour", "hr", "h", "day", "week", "month", "mo", "year", "yr", "minute", "min", "second", "sec", "s" }

--- Spoken form of numbers next to symbols; the same rules, in the same order, as `speakNumbers` in the service's `text.mjs`
--- (the speech engine drops or garbles "~2%/hour", "≈6.0%", "6.0–8.0%", "3%→8%"; the strings must match the pre-rendered audio's).
local function speak_numbers(t)
    -- Each rule runs only when its trigger text is present: the gsubs below are slow on long messages that have none (100 messages took ~0.7 s).
    local function has(plain)
        return t:find(plain, 1, true) ~= nil
    end
    local SIGN = "[%+%-]?"
    for _, mark in ipairs({ "~", "≈", "∼" }) do   -- a Lua class `[≈∼]` would match single bytes of multibyte characters, so one pattern per mark
        if has(mark) then
            t = t:gsub(mark .. "%s?(" .. SIGN .. "%$?%d)", "about %1"):gsub(mark .. "%s?(−%$?%d)", "about %1")
        end
    end
    if has("→") then t = t:gsub("%s?→%s?", " to ") end
    if has("⇒") then t = t:gsub("%s?⇒%s?", " to ") end
    if has("->") then t = t:gsub("%s?%->%s?", " to ") end
    if has("<") then
        t = t:gsub("^<%s?(%$?%d)", "less than %1"):gsub("([%s(])<%s?(%$?%d)", "%1less than %2")
    end
    if has(">") then
        t = t:gsub("^>%s?(%$?%d)", "more than %1"):gsub("([%s(])>%s?(%$?%d)", "%1more than %2")
    end
    for _, dash in ipairs({ "–", "—" }) do
        if has(dash) then
            for _ = 1, 2 do   -- a match ends on the digit the next one starts with: chains ("1–2–3") need a second pass
                t = t:gsub("(%d)%s?" .. dash .. "%s?(" .. SIGN .. "%$?%d)", "%1 to %2")
            end
        end
    end
    if has("-") and has("%") then
        t = t:gsub("%f[%d](%d+%.?%d*)%s?%-%s?(%d+%.?%d*%s?%%)", "%1 to %2")
    end
    if has("%") then
        for _ = 1, 2 do
            t = t:gsub("(%d)%.0+(%s?%%)", "%1%2"):gsub("(%d)%.0+(%s+to%s+" .. SIGN .. "%d)", "%1%2")
        end
    end
    if t:find("[kK]") then
        t = t:gsub("%f[%d](%d%.?%d*)%s?[kK]([^%w%-])", "%1 thousand%2"):gsub("%f[%d](%d%.?%d*)%s?[kK]$", "%1 thousand")
    end
    if has("M") then
        t = t:gsub("%f[%d](%d%.?%d*)M([^%w%-])", "%1 million%2"):gsub("%f[%d](%d%.?%d*)M$", "%1 million")
    end
    if has(":") then
        t = t:gsub("(%f[%d]%d%d?%d?):(%d)(%f[^%d:])", "%1 to %2%3"):gsub("(%f[%d]%d%d?%d?):(%d)$", "%1 to %2")
    end
    if has("%") then
        for _, unit in ipairs(UNITS) do
            t = t:gsub("%%%s?/%s?(" .. unit .. ")(%f[^%w])", function(u, rest)
                return " percent per " .. (UNIT_WORDS[u:lower()] or u:lower()) .. rest
            end):gsub("%%%s?/%s?(" .. unit .. ")$", function(u)
                return " percent per " .. (UNIT_WORDS[u:lower()] or u:lower())
            end)
        end
    end
    return t
end

--- What a speech engine should say for Markdown `text` (same cleaning as the service's `text.mjs`).
local function speech_text(text)
    text = text:gsub("!?%[([^%]]*)%]%([^)]*%)", "%1"):gsub("https?://%S+", "link"):gsub("`([^`]*)`", "%1")
    text = text:gsub("%*%*", ""):gsub("__", ""):gsub("~~", ""):gsub("%*", "")
    for _ = 1, 2 do
        text = text:gsub("(%w)_(%w)", "%1 %2")
    end
    text = speak_numbers(text:gsub("^>%s?(.*)$", "quote: %1 unquote"))
    return vim.trim(text:gsub("%s+", " "))
end

--- For tests: the speech string of Markdown `text`.
function M._speech_text(text)
    return speech_text(text)
end

--- The sentences of `text`, each with its trailing spaces. A `.`, `!` or `?` ends one only before whitespace,
--- so "63.7", "v2.0" and "0.12.1" stay whole (a `[^.!?]+` pattern drops everything up to such a `.`: "63.7 vs 68.4 FPS" was read "7 vs 4 FPS"), and "vs. " is no end.
local function sentences(text)
    local out, pos = {}, 1
    while pos <= #text do
        local _, stop = text:find("[.!?]+%s+", pos)
        while stop and text:sub(pos, stop):find("%f[%w]vs%.%s+$") do
            _, stop = text:find("[.!?]+%s+", stop + 1)
        end
        stop = stop or #text
        out[#out + 1] = text:sub(pos, stop)
        pos = stop + 1
    end
    return out
end

--- Sentence groups of at most `MAX_CHUNK_CHARS` characters (one speech chunk each) in `text`.
local groups_cache, groups_count = {}, 0
local groups_of
local function groups(text)
    local cached = groups_cache[text]
    if cached then
        return cached
    end
    if groups_count >= 2000 then
        groups_cache, groups_count = {}, 0
    end
    local out = groups_of(text)
    groups_cache[text], groups_count = out, groups_count + 1
    return out
end

function groups_of(text)
    local out, group = {}, ""
    for _, sentence in ipairs(sentences(text .. " ")) do
        if group ~= "" and #group + #sentence > MAX_CHUNK_CHARS then
            out[#out + 1] = group
            group = ""
        end
        group = group .. sentence
    end
    out[#out + 1] = group
    return vim.tbl_map(function(chunk)
        return vim.trim(chunk):sub(1, MAX_TTS_CHARS)
    end, out)
end

--- Whether `line` heads a pending-item footer such as `pending item created:`; it and the bullets after it are not spoken.
function M.is_footer_heading(line)
    return vim.trim(line):lower():match("^pending items?%s+%w.*:$") ~= nil
end

--- The speakable blocks of a message's Markdown `content`, each `{ speech, first, last }` with
--- its 1-based line range in `content`. The `[task]` title line, `[switch: ...]` lines and code are skipped.
local blocks_cache, blocks_count = {}, 0
function M.blocks(content)
    -- Cached by content: a render reads every shown message (100 long ones took ~0.9 s cold), and a reload sees the same texts again.
    -- The cached tables are read-only for callers.
    local cached = blocks_cache[content]
    if cached then
        return cached
    end
    if blocks_count >= 1000 then
        blocks_cache, blocks_count = {}, 0
    end
    local blocks = M._blocks(content)
    blocks_cache[content], blocks_count = blocks, blocks_count + 1
    return blocks
end

function M._blocks(content)
    local blocks, from, last, in_code, parts = {}, nil, 0, false, {}
    local quoted, quote_id = false, 0 -- the current line is inside a block quote (numbered `quote_id`); its `>` markers are stripped before parsing
    local function flush()
        if from and table.concat(parts, " "):match("%w") then
            blocks[#blocks + 1] = { speech = speech_text(table.concat(parts, " ")), first = from, last = last, quote = quoted and quote_id or nil }
        end
        from, parts = nil, {}
    end
    local footer = false
    for n, line in ipairs(vim.split(content, "\n")) do
        local rest, is_quoted = line:match("^%s*>(.*)$"), false
        while rest do
            line, is_quoted = rest:gsub("^ ", ""), true
            rest = line:match("^%s*>(.*)$")
        end
        if is_quoted ~= quoted and not in_code then
            flush()
        end
        if is_quoted and not quoted then
            quote_id = quote_id + 1
        end
        quoted = is_quoted
        if footer and vim.trim(line) ~= "" and not line:match("^%s*[-*]%s+") and not M.is_footer_heading(line) then
            footer = false
        end
        if M.is_footer_heading(line) then
            flush()
            footer = true
        elseif footer and line:match("^%s*[-*]%s+") then
            flush()
        elseif line:match("^%s*```") then
            footer = false
            flush()
            in_code = not in_code
        elseif in_code or line:match("^%[switch: .+%]$") or (n == 1 and line:match("^%[[^%]]+%]")) then
            flush()
        elseif vim.trim(line) == "" then
            flush()
        elseif line:match("^%s*[-*+]%s") or line:match("^%s*%d+[.)]%s") or line:match("^#+%s") then
            flush()
            from, last = n, n
            parts = { (line:gsub("^%s*[-*+]%s+", ""):gsub("^%s*%d+[.)]%s+", ""):gsub("^#+%s+", "")) }
            flush()
        else
            from, last = from or n, n
            parts[#parts + 1] = vim.trim(line)
        end
    end
    flush()
    -- a whole block quote is spoken "quote: " once at its start and " unquote" once at its end
    for i, block in ipairs(blocks) do
        local q = block.quote
        if q and (not blocks[i - 1] or blocks[i - 1].quote ~= q) then
            block.speech = "quote: " .. block.speech
        end
        if q and (not blocks[i + 1] or blocks[i + 1].quote ~= q) then
            block.speech = block.speech .. " unquote"
        end
    end
    return blocks
end

--- U+2029, put at the end of a chunk that ends a paragraph or bullet: wtts and the voice service add a pause there.
M.PARAGRAPH_END = "\226\128\169"

--- With local speech, the first chunk of a message is kept short so a play starts after one short render: `chunk` split into
--- its first sentence(s) (as many as fit in `FIRST_CHUNK_CHARS`, at least one) and the rest; nil when it is short already
--- or has no sentence boundary inside it.
M.FIRST_CHUNK_CHARS = 80
function M.split_first(chunk)
    local list = sentences(chunk .. " ")
    local head, n = "", 0
    for _, sentence in ipairs(list) do
        if n > 0 and #vim.trim(head .. sentence) > M.FIRST_CHUNK_CHARS then
            break
        end
        head, n = head .. sentence, n + 1
    end
    if n == 0 or n >= #list then
        return nil
    end
    return vim.trim(head), vim.trim(table.concat(list, "", n + 1))
end

--- The chunks of `blocks` as played: `M.chunks`, with the first split short when speech is local.
--- Returns the chunks and the index of the block each belongs to.
function M.play_chunks(blocks)
    local chunks, block_of = M.chunks(blocks), {}
    for b, block in ipairs(blocks) do
        for _ = 1, #groups(block.speech) do
            block_of[#block_of + 1] = b
        end
    end
    if chunks[1] and require("zulip.local_tts").enabled() then
        local head, rest = M.split_first(chunks[1])
        if head then
            chunks[1] = head
            table.insert(chunks, 2, rest)
            table.insert(block_of, 1, block_of[1])
        end
    end
    return chunks, block_of
end

--- The strings to say for `blocks`, in order.
function M.chunks(blocks)
    local chunks = {}
    for _, block in ipairs(blocks) do
        vim.list_extend(chunks, groups(block.speech))
    end
    return chunks
end

--- The `n` chunks of `chunks` after the first `idx`, each ending a paragraph or bullet (the next chunk is in another block of `block_of`, or none follows)
--- ending with `PARAGRAPH_END`: the speech engine adds its `[pauses] paragraph_ms` silence there.
function M.with_paragraph_ends(chunks, block_of, idx, n)
    local texts = vim.list_slice(chunks, idx + 1, idx + n)
    for i = 1, #texts do
        if block_of[idx + i] ~= block_of[idx + i + 1] then
            texts[i] = texts[i] .. M.PARAGRAPH_END
        end
    end
    return texts
end

--- A bundle in `bundles` with the chunk `idx` of message `message_id`, or `nil`.
function M.bundle_for(message_id, idx)
    return vim.iter(M.bundles[message_id] or {}):find(function(bundle)
        return idx >= bundle.firstIdx and idx < bundle.firstIdx + #bundle.texts
    end)
end

local function handle(message)
    if message.stream_id ~= M.relay_id or message.sender_id == api.account.user_id then
        return
    end
    local ok, body = pcall(vim.json.decode, message.content)
    if not (ok and type(body) == "table" and body.voice == 1 and body.op == "result") then
        return
    end
    if waiters[body.id] then
        log("relay result %s", body.id)
        local waiter = waiters[body.id]
        waiters[body.id] = nil
        waiter(body)
    elseif body.proactive and body.bundle and body.audioURL then
        local parts = M.bundles[body.messageId] or {}
        if not vim.iter(parts):any(function(part)
            return part.id == body.id
        end) then
            body.arrived_ms = math.min(os.time() * 1000, message.timestamp * 1000)
            parts[#parts + 1] = body
        end
        M.bundles[body.messageId] = parts
        for key, list in pairs(M.bundles) do
            if os.time() * 1000 - list[1].arrived_ms > PREPARED_TTL_MS then
                M.bundles[key] = nil
            end
        end
    end
end

--- Find the voice channel and listen on its event queue, then run `then_do`; errors go to `on_done`.
--- Bundles rendered while not listening are read back after each registration.
local function with_relay(on_done, then_do)
    api.connect(config.zuliprc, function(err)
        if err then
            M.offline = true
            return on_done(err)
        end
        if ready then
            return ready(on_done, then_do)
        end
        local waiting = {}
        ready = function(done, run)
            waiting[#waiting + 1] = { done, run }
        end
        ready(on_done, then_do)
        local function live()
            ready = function(_, run)
                run()
            end
            for _, call in ipairs(waiting) do
                call[2]()
            end
            waiting = {}
        end
        api.request("GET", "/get_stream_id", { stream = config.voice.channel }, function(stream_err, reply)
            if stream_err then
                ready = nil
                M.offline = true
                for _, call in ipairs(waiting) do
                    call[1](("channel `%s`: %s"):format(config.voice.channel, stream_err))
                end
                return
            end
            M.relay_id = reply.stream_id
            events.start(function(received)
                for _, event in ipairs(received or {}) do
                    if event.type == "message" then
                        handle(event.message)
                    end
                end
                if not received then
                    log("event queue registered")
                    local narrow = { { operator = "channel", operand = M.relay_id } }
                    api.request("GET", "/messages", { narrow = narrow, anchor = "newest", num_before = 300, num_after = 0, apply_markdown = false }, function(_, back)
                        for _, message in ipairs(back and back.messages or {}) do
                            handle(message)
                        end
                    end, nil, "background")
                    if waiting[1] then
                        live()
                    end
                end
            end, {
                name = "voice",
                event_types = { "message" },
                narrow = { { "stream", config.voice.channel } },
                on_error = function(queue_err)
                    log("event queue error: %s", queue_err)
                end,
            })
        end)
    end)
end

--- While any request waits, read the relay channel every `FALLBACK_MS` (one shared request): the
--- event queue can lose results across reconnects or stalled polls.
function M.watch()
    if M.watching then
        return
    end
    M.watching = vim.uv.new_timer()
    M.watching:start(FALLBACK_MS, FALLBACK_MS, vim.schedule_wrap(function()
        if next(waiters) == nil then
            M.watching:stop()
            M.watching:close()
            M.watching = nil
            return
        end
        local narrow = { { operator = "channel", operand = M.relay_id } }
        api.request("GET", "/messages", { narrow = narrow, anchor = "newest", num_before = 50, num_after = 0, apply_markdown = false }, function(_, back)
            for _, message in ipairs(back and back.messages or {}) do
                handle(message)
            end
        end)
    end))
end

--- Post a request for `op` with `fields` and wait for its result; `on_done(err, result)`.
--- The service removes requests and results itself.
local function call(op, fields, on_done)
    n_requests = n_requests + 1
    local body = vim.tbl_extend("force", { voice = 1, op = op, id = ("nv_%d_%d"):format(os.time(), n_requests) }, fields)
    local timer = vim.uv.new_timer()
    local function finish(err, result)
        timer:stop()
        timer:close()
        waiters[body.id] = nil
        M.offline = err ~= nil and result == nil
        on_done(err, result)
    end
    waiters[body.id] = function(result)
        finish(result.error, result)
    end
    timer:start(1000 * config.voice.timeout_s, 0, vim.schedule_wrap(function()
        finish(op .. " timed out")
    end))
    M.watch()
    log("request %s %s", op, body.id)
    api.request("POST", "/messages", { type = "stream", to = M.relay_id, topic = op, content = vim.json.encode(body) }, function(err)
        if err and waiters[body.id] then
            finish(err)
        end
    end)
end

M.log = log
--- The log lines so far (tests).
function M.log_lines() return log_ring end
--- The log lines with their times: `{ t = epoch ms, text }`.
function M.log_entries()
    local out = {}
    for i, text in ipairs(log_ring) do out[i] = { t = log_t[i] or 0, text = text } end
    return out
end

--- After a log: the recent voice (`recent.lua`) goes too when the core says so (`rc_upload`), as one tar upload the relay keeps beside `client.log`.
function M.send_recent(on_done)
    on_done = on_done or function() end
    local recent = require("zulip.recent")
    local why = recent.decide()
    if why ~= 0 then
        if why ~= 1 then log("recent voice not uploaded: %s", recent.WHY[why]) end
        return on_done(recent.WHY[why])
    end
    recent.bundle(function(err, tar, n)
        if err then log("recent voice not uploaded: %s", err) return on_done(err) end
        with_relay(on_done, function()
            api.request("POST", "/user_uploads", { file = { file = tar } }, function(up_err, reply)
                os.remove(tar)
                if up_err then log("recent voice upload failed: %s", up_err) return on_done(up_err) end
                local first = recent.segments()[1]
                call("log", { label = "nvim_zulip recent voice", text = ("%d segments from %s"):format(n, first and os.date("!%Y-%m-%dT%H:%M:%SZ", math.floor(first.start / 1000)) or "?"), audio = reply.uri }, function(log_err)
                    log("recent voice %s (%d segments)", log_err and ("NOT sent: " .. tostring(log_err)) or "sent", n)
                    if not log_err then vim.notify(("zulip voice: recent voice sent (%d segments)"):format(n)) end
                    on_done(log_err)
                end)
            end, 120)
        end)
    end)
end

--- Send the remembered debugging lines to the service's `client.log`, in parts of at most 9000 characters.
function M.send_log()
    local parts, part = {}, {}
    local size = 0
    for _, line in ipairs(log_ring) do
        if size + #line + 1 > 9000 and #part > 0 then
            parts[#parts + 1], part, size = table.concat(part, "\n"), {}, 0
        end
        part[#part + 1] = line:sub(1, 8000)
        size = size + #line + 1
    end
    parts[#parts + 1] = table.concat(part, "\n")
    local n_sent, failed = 0, nil
    M.send_recent()   -- the recent voice goes beside it (its own upload and request), when the core says so
    with_relay(fail, function()
        for i, text in ipairs(parts) do
            call("log", { label = ("nvim_zulip %d/%d"):format(i, #parts), text = text }, function(err)
                n_sent, failed = n_sent + 1, failed or err
                if n_sent == #parts then
                    require("zulip.handsfree").step(19, "", failed and 0 or 1)   -- the core says a failure through its one sound queue
                    vim.notify(failed and "zulip voice: log not sent: " .. failed or ("zulip voice: log sent to %s (voice relay log, %d lines, %d parts)"):format(config.voice.channel, #log_ring, #parts))
                end
            end)
        end
    end)
end

--- Run `cmd` here, or through `config.voice.via` (e.g. `ssh` to the laptop) with each argument shell-quoted.
function M.spawn(cmd, opts, on_exit)
    local via = config.voice.via
    if #via > 0 then
        cmd = vim.list_extend(vim.deepcopy(via), { table.concat(vim.tbl_map(vim.fn.shellescape, cmd), " ") })
    end
    return vim.system(require("zulip.guard").wrap(cmd), opts, vim.schedule_wrap(on_exit))   -- never outlives this Neovim
end
local spawn = M.spawn

--- Speech for `texts` (a few chunks) in one request, as a bundle starting at chunk `first_idx`; `on_done(err, bundle)`.
function M.tts(texts, first_idx, on_done, opts)
    local local_tts = require("zulip.local_tts")
    local function from_server()
        log("tts: %d chunk(s) from the voice service", #texts)
        local started = vim.uv.now()
        with_relay(on_done, function()
            call("tts", { texts = texts }, function(err, result)
                if err then
                    log("tts: voice service failed: %s", tostring(err))
                    return on_done(err)
                end
                log("tts: voice service answered in %d ms", vim.uv.now() - started)
                result.firstIdx, result.arrived_ms = first_idx, os.time() * 1000
                on_done(nil, result)
            end)
        end)
    end
    if local_tts.enabled() then
        log("tts: %d chunk(s) from local speech (%s)", #texts, table.concat(config.voice.local_tts, " "))
        return local_tts.tts(texts, first_idx, function(err, bundle)
            if err == local_tts.SUPERSEDED then
                return on_done(err)
            end
            if err then
                -- local speech must never leave play silent: the service renders this clip instead
                log("tts: local speech failed (%s), falling back to the voice service", tostring(err))
                -- 🧑 "Nvim plugin does not run TTS locally??": a silent fallback hid a broken local engine until the service went down
                if not M.local_tts_warned then
                    M.local_tts_warned = true
                    vim.notify("zulip: local speech (" .. table.concat(config.voice.local_tts, " ") .. ") failed, using the voice service: " .. tostring(err), vim.log.levels.WARN)
                end
                return from_server()
            end
            on_done(nil, bundle)
        end, opts)
    end
    from_server()
end

--- How many chunks one on-demand speech request holds.

--- Download the audio of `bundle` into `bundle.bytes`, minting a new link when the old one is stale; `on_done(err)`.
function M.fetch(bundle, on_done)
    if bundle.bytes then
        return on_done()
    end
    local function download(url)
        url = url:match("^/") and api.account.site .. url or url
        vim.system({ "curl", "-sSf", "--max-time", "60", url }, { text = false }, vim.schedule_wrap(function(result)
            if result.code ~= 0 then
                return on_done(vim.trim(result.stderr or "download failed"))
            end
            bundle.bytes = result.stdout
            on_done()
        end))
    end
    if os.time() * 1000 - bundle.arrived_ms < URL_TTL_MS then
        return download(bundle.audioURL)
    end
    api.request("GET", bundle.uri, {}, function(err, reply)
        if err then
            return on_done("clip expired: " .. err)
        end
        download(reply.url)
    end)
end

--- Text said in the audio file `path`; `on_done(err, text)`.
--- `prompt` (optional) biases recognition toward control words.
function M.stt(path, on_done, prompt)
    local started_at = vim.uv.now()
    local inner_done = on_done
    on_done = function(err, text)
        if not err then
            -- moving average of how long one piece takes, to size pieces (`M.pace`)
            M.stt_ms = M.stt_ms and (M.stt_ms * 0.6 + (vim.uv.now() - started_at) * 0.4) or (vim.uv.now() - started_at)
        end
        inner_done(err, text)
    end
    -- local speech to text with works-stt (`voice.local_stt`), on this machine or through `via`: the audio goes over standard input, so it works across ssh too
    local local_stt = config.voice.local_stt
    if local_stt and #local_stt > 0 then
        local file = io.open(path, "rb")
        local bytes = file and file:read("*a")
        if file then
            file:close()
        end
        if not bytes then
            return on_done("cannot read " .. path)
        end
        local ext = path:match("%.(%w+)$") or "wav"
        local program = table.concat(vim.tbl_map(vim.fn.shellescape, local_stt), " ")
        -- hands-free standby listens only for the English control words: wstt's language detection heard "attention" as Chinese
        -- ("我听懂。") or nothing, so force English there; an open reply keeps detection (it may be Chinese)
        local lang = (prompt and not require("zulip.handsfree").reply) and " --language en" or ""
        local script = ('d="$(mktemp -d)"; f="$d/piece.%s"; cat > "$f"; %s transcribe "$f" --no-clipboard%s; s=$?; rm -rf "$d"; exit $s'):format(ext, program, lang)
        local started = vim.uv.now()
        return M.spawn({ "sh", "-c", script }, { stdin = bytes, text = true }, function(result)
            if result.code ~= 0 then
                return on_done("local speech to text failed: " .. vim.trim(result.stderr or ""))
            end
            log("local stt %d ms: %q", vim.uv.now() - started, vim.trim(result.stdout or ""))
            on_done(nil, vim.trim(result.stdout or ""))
        end)
    end
    with_relay(on_done, function()
        api.request("POST", "/user_uploads", { file = { file = path } }, function(err, upload)
            if err then
                return on_done(err)
            end
            local uri = upload.uri or upload.url
            call("stt", { uri = uri, attachment = ("[audio](%s)"):format(uri), prompt = prompt }, function(call_err, result)
                on_done(call_err, result and result.text)
            end)
        end)
    end)
end

--- Short status of the voice features for a status line: `recording`, `transcribing`, `offline` or `nil`.
function M.status()
    if M.session then
        return M.session.stopped and "transcribing" or "recording"
    end
    return M.offline and "offline" or nil
end

local FRAME_MS = 100
local PREROLL_FRAMES = 12
local MIN_PIECE_FRAMES = 20
local SILENT_MIC = "the microphone delivers only silence; on macOS grant Microphone permission to your terminal app in System Settings > Privacy & Security > Microphone and restart it, or pick another device with :ZulipVoiceDevice"

--- Root mean square of the 16-bit samples in `frame`.
local function rms(frame)
    local samples, sum = require("ffi").cast("const int16_t*", frame), 0
    local n = math.floor(#frame / 2)
    for i = 0, n - 1 do
        sum = sum + samples[i] * samples[i]
    end
    return math.sqrt(sum / math.max(n, 1))
end

local VIRTUAL_DEVICES = { "blackhole", "zoom", "loopback", "soundflower", "obs", "teams", "aggregate", "multi-output" }

--- The command that records: `voice.record_cmd`, else `ffmpeg` on `device` (`avfoundation` on macOS, else PulseAudio).
function M.record_cmd(device)
    if config.voice.record_cmd then
        return config.voice.record_cmd
    end
    local mac = vim.uv.os_uname().sysname == "Darwin"
    return { "ffmpeg", "-loglevel", "error", "-f", mac and "avfoundation" or "pulse", "-i", mac and ":" .. device or device, "-ac", "1", "-ar", "16000", "-f", "s16le", "-" }
end

--- Real microphones among `devices`, those named like a microphone first; virtual devices (BlackHole, Zoom...) are left out.
function M.candidates(devices)
    local real = vim.tbl_filter(function(device)
        local name = device.name:lower()
        return not vim.iter(VIRTUAL_DEVICES):any(function(virtual)
            return name:find(virtual, 1, true)
        end)
    end, devices)
    table.sort(real, function(a, b)
        local a_mic, b_mic = a.name:lower():find("microphone", 1, true) ~= nil, b.name:lower():find("microphone", 1, true) ~= nil
        return a_mic and not b_mic
    end)
    return vim.tbl_map(function(device)
        return device.name
    end, real)
end

--- The audio input devices avfoundation lists as `{ index, name }`; `on_done(err, devices)`.
function M.devices(on_done)
    spawn({ "ffmpeg", "-hide_banner", "-f", "avfoundation", "-list_devices", "true", "-i", "" }, { text = true }, function(result)
        local devices, audio = {}, false
        for line in (result.stderr or ""):gmatch("[^\n]+") do
            if line:find("AVFoundation audio devices", 1, true) then
                audio = true
            elseif audio then
                local index, name = line:match("%[(%d+)%]%s+(.-)%s*$")
                if index then
                    devices[#devices + 1] = { index = index, name = name }
                end
            end
        end
        if #devices == 0 then
            return on_done("no audio devices listed (not macOS, or `ffmpeg` missing): " .. vim.trim(result.stderr or ""):sub(-200))
        end
        on_done(nil, devices)
    end)
end

--- The microphone to record from, `on_done(device)`. `voice.device` names it, or is `auto`: on macOS
--- the first real candidate that delivers a signal (probed for 0.5 s once), else `default`.
function M.resolve_device(on_done)
    local device = config.voice.device
    if device ~= "auto" or config.voice.record_cmd or vim.uv.os_uname().sysname ~= "Darwin" then
        return on_done(device == "auto" and "default" or device)
    end
    if M.auto_device then
        return on_done(M.auto_device)
    end
    M.devices(function(err, devices)
        local names = err and {} or M.candidates(devices)
        log("microphone candidates: %s", table.concat(names, ", "))
        local function probe(i)
            if not names[i] then
                M.auto_device = names[1] or "default"
                return on_done(M.auto_device)
            end
            spawn({ "ffmpeg", "-loglevel", "error", "-f", "avfoundation", "-i", ":" .. names[i], "-t", "0.5", "-ac", "1", "-ar", "16000", "-f", "s16le", "-" }, { text = false }, function(result)
                local audio, peak = result.stdout or "", 0
                for at = 1, #audio - 3199, 3200 do
                    peak = math.max(peak, rms(audio:sub(at, at + 3199)))
                end
                log("probe %q: exit %d, %d bytes, peak %d", names[i], result.code, #audio, peak)
                if peak > 0 then
                    M.auto_device = names[i]
                    vim.notify("zulip voice: microphone " .. names[i])
                    return on_done(names[i])
                end
                probe(i + 1)
            end)
        end
        probe(1)
    end)
end

--- Choose the microphone: `device` is an index or `default`; without it, pick from the list.
function M.choose_device(device)
    if device and device ~= "" then
        config.voice.device = device
        require("zulip.state").save()
        return vim.notify("zulip voice: microphone " .. device)
    end
    M.devices(function(err, devices)
        if err then
            return fail(err)
        end
        vim.ui.select(devices, { prompt = "Microphone", format_item = function(d) return d.index .. " " .. d.name end }, function(choice)
            if choice then
                config.voice.device = choice.index
                require("zulip.state").save()
                vim.notify("zulip voice: microphone " .. choice.index .. " " .. choice.name)
            end
        end)
    end)
end

--- Say what is wrong when the capture is all zeros, listing the devices.
local function silent_mic()
    M.auto_device = nil
    M.devices(function(err, devices)
        local names = err and "" or "; devices: " .. table.concat(vim.tbl_map(function(d)
            return d.index .. " " .. d.name
        end, devices), ", ")
        log("silent microphone%s", names)
        fail(SILENT_MIC .. names)
    end)
end
local FRAME_BYTES = 16 * FRAME_MS * 2
local ns = vim.api.nvim_create_namespace("zulip_voice")
local darwin = vim.uv.os_uname().sysname == "Darwin"
local MIC_HINT = darwin and "; allow your terminal under System Settings > Privacy & Security > Microphone, and check the device with :ZulipVoiceCheck" or ""

--- Little-endian bytes of `n`.
local function le(n, bytes)
    local out = {}
    for i = 1, bytes do
        out[i] = string.char(bit.band(bit.rshift(n, 8 * (i - 1)), 255))
    end
    return table.concat(out)
end

--- The 16 kHz mono 16-bit samples `pcm` as a WAV file.
local function wav(pcm)
    return "RIFF" .. le(36 + #pcm, 4) .. "WAVEfmt " .. le(16, 4) .. le(1, 2) .. le(1, 2) .. le(16000, 4) .. le(32000, 4) .. le(2, 2) .. le(16, 2) .. "data" .. le(#pcm, 4) .. pcm
end

local function write_file(path, bytes)
    local file = io.open(path, "wb")
    file:write(bytes)
    file:close()
end

--- A message when the first word of `cmd` is not installed (only checkable when run here), else `nil`.
local function missing(cmd)
    if #config.voice.via == 0 and vim.fn.executable(cmd[1]) == 0 then
        return ("`%s` not found%s"):format(cmd[1], darwin and "; run `brew install ffmpeg`" or "")
    end
end

--- Idle hint in the compose window `win`.
function M.idle_bar(win)
    vim.wo[win].winbar = "%#Comment# <CR> send · <C-g> dictate · <C-c> stop playback"
end

--- Show the dictation state of `session` in the winbar of its compose window.
local function paint(session)
    local win = session.buf and vim.fn.bufwinid(session.buf) or -1
    if win == -1 then
        return
    end
    local bars = { "▁", "▂", "▃", "▄", "▅", "▆", "▇", "█" }
    local seconds = math.floor((vim.uv.now() - session.started_ms) / 1000)
    if not session.stopped then
        local bar = bars[math.min(8, math.floor(session.level / 400) + 1)]
        local heard = session.partial and (" " .. session.partial:sub(-60):gsub("%%", "%%%%") .. " ") or ""
        vim.wo[win].winbar = ("%%#ErrorMsg# ● Recording %d:%02d %s%s%%#Comment# <C-g> stop · <CR> stop and send · <Esc> cancel"):format(math.floor(seconds / 60), seconds % 60, bar, heard)
    else
        vim.wo[win].winbar = ("%%#WarningMsg# Transcribing… (%d left)"):format(session.n_sent - session.n_done)
    end
end

--- End the session: stop its timer, drop the cancel key, restore the idle hint.
local function close(session)
    if session.closed then
        return
    end
    session.closed = true
    session.timer:stop()
    session.timer:close()
    if session.on_text then
        M.listener = nil
        if M.on_listener_stop and not session.stopped_by_user then
            M.on_listener_stop()
        end
        return
    end
    M.session = nil
    require("zulip.player").release()
    pcall(vim.keymap.del, "n", "<Esc>", { buffer = session.buf })
    pcall(vim.keymap.del, "i", "<CR>", { buffer = session.buf })
    local win = vim.fn.bufwinid(session.buf)
    if win ~= -1 then
        M.idle_bar(win)
    end
    if session.send and not session.cancelled and vim.api.nvim_buf_is_valid(session.buf) then
        log("sending the message")
        vim.api.nvim_buf_call(session.buf, function()
            vim.cmd("silent write")
        end)
    end
end

--- Put each finished transcript, in recording order, at the session's mark.
local function drain(session)
    while session.results[session.next] do
        local text = session.results[session.next]
        session.results[session.next] = nil
        session.next, session.n_done = session.next + 1, session.n_done + 1
        local buf = session.buf
        if session.on_text then
            if text ~= "" and not session.cancelled then
                session.on_text(text)
            end
        elseif text ~= "" and not session.cancelled and vim.api.nvim_buf_is_valid(buf) then
            local row, col = unpack(vim.api.nvim_buf_get_extmark_by_id(buf, ns, session.mark, {}))
            local before = vim.api.nvim_buf_get_lines(buf, row, row + 1, false)[1]:sub(col, col)
            local lead = before ~= "" and not before:match("%s") and " " or ""
            vim.api.nvim_buf_set_text(buf, row, col, row, col, { lead .. text })
            log("inserted %q at %d:%d", text, row + 1, col)
            local win = vim.fn.bufwinid(buf)
            if win ~= -1 and vim.api.nvim_get_mode().mode == "n" then
                local end_row, end_col = unpack(vim.api.nvim_buf_get_extmark_by_id(buf, ns, session.mark, {}))
                vim.api.nvim_win_set_cursor(win, { end_row + 1, math.max(end_col - 1, 0) })
            end
        end
    end
    if session.stopped and session.n_done == session.n_sent then
        close(session)
    end
end

--- Transcribe the speech `pcm` of `session` as the next piece.
local VOICE_PROMPT = "Attention. Attention. Tomato." -- biases Whisper toward the hands-free control words

local function send_piece(session, pcm)
    if session.on_text and M.session then
        return log("listener piece dropped: dictating")
    end
    session.n_sent = session.n_sent + 1
    local index, path = session.n_sent, vim.fn.tempname() .. ".wav"
    write_file(path, wav(pcm))
    log("piece %d: %d bytes sent to speech to text", index, #pcm)
    M.stt(path, function(err, text)
        os.remove(path)
        if err then
            log("piece %d: error %s", index, err)
            fail("speech to text: " .. err)
        end
        log("piece %d: heard %q", index, text or "")
        session.results[index] = text or ""
        drain(session)
    end, session.on_text and VOICE_PROMPT or nil)
end

--- Cut the speech heard so far into a piece and send it.
local function cut(session)
    log("cut: %d frames", #session.piece)
    if #session.piece > 0 then
        -- a short word alone ("potato", 12 frames in the log) was transcribed as "Poor.": pad with silence to MIN_PIECE_FRAMES, a third before and the rest after
        local audio = table.concat(session.piece)
        local missing = MIN_PIECE_FRAMES - #session.piece
        if missing > 0 and session.on_text then
            local frame = ("\0"):rep(#session.piece[1])
            local before = math.floor(missing / 3)
            audio = frame:rep(before) .. audio .. frame:rep(missing - before)
            log("padded the short piece (%d frames) with %d frames of silence", #session.piece, missing)
        end
        send_piece(session, audio)
    end
    session.piece, session.silent_ms = {}, 0
end

--- Take one `FRAME_MS` frame of audio: track level, and cut a piece at a pause or at `max_piece_s`.
local function feed_frame(session, frame)
    if vim.uv.now() < M.mute_until_ms then
        -- Our own earcon or speech is playing and the microphone hears it. Zero the samples, not only the level:
        -- a loud tone at the start of a piece made the service's speech detector reject the whole piece, speech included.
        frame = ("\0"):rep(#frame)
    end
    session.level = rms(frame)
    session.n_frames = session.n_frames + 1
    session.all[#session.all + 1] = frame
    if session.n_frames == 1 then
        session.floor = session.level
    elseif session.level < session.floor then
        session.floor = session.level
    else
        session.floor = session.floor + (session.level - session.floor) * 0.003
    end
    session.hold = math.max(session.level, session.hold * 0.995)
    session.threshold = math.max(config.voice.silence_rms, 3 * session.floor, 0.1 * session.hold)
    session.peak = math.max(session.peak, session.level)
    session.max_level = math.max(session.max_level, session.level)
    session.sum_level = session.sum_level + session.level
    local samples = require("ffi").cast("const int16_t*", frame)
    for i = 0, math.floor(#frame / 2) - 1 do
        if samples[i] >= 32000 or samples[i] <= -32000 then
            session.clipped = session.clipped + 1
        end
    end
    if session.n_frames % 50 == 0 then
        log("frames=%d level=%d peak=%d floor=%d threshold=%d piece=%d", session.n_frames, session.level, session.peak, session.floor, session.threshold, #session.piece)
        session.peak = 0
    end
    if session.level >= session.threshold then
        if #session.piece == 0 then
            session.piece, session.preroll = session.preroll, {}
        end
        session.silent_ms = 0
        session.last_speech_ms = vim.uv.now()
        session.piece[#session.piece + 1] = frame
    elseif #session.piece > 0 then
        session.silent_ms = session.silent_ms + FRAME_MS
        session.piece[#session.piece + 1] = frame
        local pause_ms = session.on_text and M.pace and M.pace() or config.voice.pause_ms
        if session.silent_ms >= pause_ms then
            cut(session)
        end
    else
        session.preroll[#session.preroll + 1] = frame
        if #session.preroll > PREROLL_FRAMES then
            table.remove(session.preroll, 1)
        end
    end
    local max_s = config.voice.max_piece_s
    if session.on_text and M.pace then
        local _, pace_max = M.pace()
        max_s = pace_max or max_s
    end
    if #session.piece * FRAME_MS >= max_s * 1000 then
        cut(session)
    end
end

--- Stop recording, keeping what was said; the pieces still being transcribed arrive afterwards.
function M.stop_dictation()
    if M.session and not M.session.stopped then
        M.session.recorder:write("q")
    end
end

--- Stop recording, wait for every piece, then send the compose buffer once.
function M.send_when_done()
    if M.session then
        M.session.send = true
        M.stop_dictation()
    end
end

--- Stop recording and throw away everything.
local function cancel()
    local session = M.session
    if session then
        session.cancelled = true
        session.recorder:kill(15)
        vim.notify("zulip voice: dictation cancelled")
    end
end

--- Once the recorder has exited and its output is all read: transcribe the last piece and finish.
local function settle(session)
    if not (session.eof and session.exit) then
        return
    end
    local result = session.exit
    if session.n_frames == 0 and not session.cancelled then
        fail("recorder produced no audio (exit " .. result.code .. "): " .. vim.trim(result.stderr or "") .. MIC_HINT)
    end
    session.stopped = true
    if session.n_frames == 0 and result.code ~= 0 and darwin and config.voice.device == "default" and not config.voice.record_cmd then
        config.voice.device = "0"
        vim.notify("zulip voice: the default microphone did not open; switched to device 0, try again (:ZulipVoiceDevice picks another)", vim.log.levels.WARN)
    end
    log("capture stats: %d frames, mean level %d, max %d, floor %d, %d clipped samples", session.n_frames, session.sum_level / math.max(session.n_frames, 1), session.max_level, session.floor, session.clipped)
    if session.n_frames > 0 and not session.on_text then
        local keep = {}
        for i = math.max(1, #session.all - 1200 + 1), #session.all do
            keep[#keep + 1] = session.all[i]
        end
        local dir = vim.fs.joinpath(vim.fn.stdpath("cache"), "zulip")
        vim.fn.mkdir(dir, "p")
        write_file(vim.fs.joinpath(dir, "last_dictation.wav"), wav(table.concat(keep)))
        log("saved the last %d s of the capture to %s", #keep / 10, vim.fs.joinpath(dir, "last_dictation.wav"))
    end
    log("recorder exited %d after %d frames; %d bytes unparsed; stderr %q", result.code, session.n_frames, #session.rest, vim.trim(result.stderr or ""))
    if session.cancelled or session.n_frames == 0 or session.max_level == 0 then
        if session.max_level == 0 and session.n_frames > 0 and not session.cancelled then
            silent_mic()
        end
        session.n_sent = session.n_done
    else
        cut(session)
        if session.n_sent == 0 then
            log("no speech passed the threshold; sending the whole recording")
            send_piece(session, table.concat(session.all))
        end
    end
    drain(session)
end

--- Dictate with `wstt record`: it listens and transcribes while you speak; its final text on stop goes in at the cursor.
local function dictate_stream(buf)
    local win = vim.fn.bufwinid(buf)
    local row, col = unpack(vim.api.nvim_win_get_cursor(win == -1 and 0 or win))
    local line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1]
    local session = {
        buf = buf, started_ms = vim.uv.now(), level = 0, n_sent = 0, n_done = 0, next = 1, results = {}, timer = vim.uv.new_timer(),
        mark = vim.api.nvim_buf_set_extmark(buf, ns, row - 1, line == "" and 0 or math.min(col + 1, #line), { right_gravity = true }),
    }
    M.session = session
    require("zulip.player").hold()
    session.recorder = require("zulip.stream").start(nil, {
        on_ready = function(ms)
            log("stream dictation: recording after %d ms", ms)
        end,
        on_partial = function(text)
            session.partial = text
            log("stream dictation: partial %q", text)
        end,
        on_exit = function(result)
            local text = vim.trim(result.stdout or "")
            session.stopped = true
            if result.code ~= 0 and text == "" and not session.cancelled then
                fail("wstt record failed (exit " .. result.code .. "): " .. vim.trim(result.stderr or "") .. MIC_HINT)
            end
            session.n_sent = 1
            session.results[1] = text
            log("stream dictation: final %q", text)
            drain(session)
        end,
    })
    session.timer:start(0, 200, vim.schedule_wrap(function()
        paint(session)
    end))
    vim.keymap.set("n", "<Esc>", cancel, { buffer = buf, desc = "Zulip voice: cancel dictation" })
    vim.keymap.set("i", "<CR>", M.send_when_done, { buffer = buf, desc = "Zulip voice: stop dictating and send" })
end

--- Start recording into the compose buffer `buf`, or stop when already recording.
--- The recorder writes 16 kHz mono 16-bit samples to its standard output and stops on `q` on its standard input.
--- Speech is cut at pauses and each piece is transcribed into the buffer as it finishes.
function M.dictate(buf)
    if M.session then
        return M.stop_dictation()
    end
    if require("zulip.stream").enabled() then
        return dictate_stream(buf)
    end
    if M.resolving then
        return
    end
    M.resolving = true
    M.resolve_device(function(device)
        M.resolving = false
        local absent = missing(M.record_cmd(device))
        if absent then
            return fail(absent)
        end
        M.record(buf, M.record_cmd(device))
    end)
end

--- Record with the command `cmd`: into the compose buffer `buf`, or with `on_text(text)` (and no buffer)
--- hand each transcribed piece to the callback, as the hands-free listener does.
function M.record(buf, cmd, on_text)
    local row, col, line = 1, 0, ""
    if buf then
        local win = vim.fn.bufwinid(buf)
        row, col = unpack(vim.api.nvim_win_get_cursor(win == -1 and 0 or win))
        line = vim.api.nvim_buf_get_lines(buf, row - 1, row, false)[1]
    end
    local session = {
        buf = buf, on_text = on_text, started_ms = vim.uv.now(), level = 0, n_frames = 0, n_sent = 0, n_done = 0, next = 1,
        results = {}, all = {}, sum_level = 0, clipped = 0, max_level = 0, hold = 0, floor = 0, peak = 0, threshold = 0, piece = {}, preroll = {}, silent_ms = 0, timer = vim.uv.new_timer(), rest = "",
        mark = buf and vim.api.nvim_buf_set_extmark(buf, ns, row - 1, line == "" and 0 or math.min(col + 1, #line), { right_gravity = true }),
    }
    if on_text then
        M.listener = session
    else
        M.session = session
        require("zulip.player").hold()
    end
    log("%s starts: %s", on_text and "listening" or "dictation", table.concat(cmd, " "))
    log("playback at start (after hold): %s", require("zulip.player").describe())
    session.recorder = spawn(cmd, {
        stdin = true,
        text = false,
        stdout = function(_, data)
            vim.schedule(function()
                if not data then
                    session.eof = true
                    return settle(session)
                end
                session.rest = session.rest .. data
                while #session.rest >= FRAME_BYTES do
                    feed_frame(session, session.rest:sub(1, FRAME_BYTES))
                    session.rest = session.rest:sub(FRAME_BYTES + 1)
                end
            end)
        end,
    }, function(result)
        session.exit = result
        settle(session)
    end)
    session.timer:start(0, 200, vim.schedule_wrap(function()
        paint(session)
    end))
    if on_text then
        return session
    end
    vim.keymap.set("n", "<Esc>", cancel, { buffer = buf, desc = "Zulip voice: cancel dictation" })
    vim.keymap.set("i", "<CR>", M.send_when_done, { buffer = buf, desc = "Zulip voice: stop dictating and send" })
end

--- Play a short tone sequence: `ready`, `done` or `error`; the microphone ignores it meanwhile.
M.EARCON_NOTES = { ready = { 880, 1320 }, done = { 1320, 880 }, cancel = { 1319, 1047, 784 }, command = { 740, 0, 740 }, tick = { 1568 }, empty = { 1100, 0, 1100 },
    error = { 1400, 1000, 1400, 1000 }, pulseInput = { 220, 0, 330 }, pulseCommand = { 220, 0, 220 }, nothing = { 587, 440 }, reload = { 784, 1047, 0, 1568 }, notice = { 1047, 1319, 1568 },
    updated = { 988, 740, 988 }, interrupted = { 1000, 850, 720, 620 }, disconnected = { 880, 440, 220 }, limited = { 1568, 0, 1568, 0, 1568 }, ["end"] = { 587, 440 } }   -- end: the end-of-reading tone (the core's `QueueEnd`, the old `nothing` tone)

--- 🧑 2026-12-06 "the core owns every sound": a sound asked for here is an event of the core's one queue, which says when it plays (`handsfree.act.sound` then calls `play_earcon`).
--- With a core library from before that (no `vs_owns_sounds`) it plays at once, as it used to.
function M.earcon(kind, then_do)
    if require("zulip.handsfree").cue(kind) then return end
    return M.play_earcon(kind, then_do)
end

--- Plays the tone `kind` now (the core said so), then calls `then_do`.
function M.play_earcon(kind, then_do)
    -- the web app's sounds (recorder.mjs EARCON_NOTES, 0.14 s per note, 0 = a rest), so both clients sound the same
    local notes = M.EARCON_NOTES[kind] or M.EARCON_NOTES.error
    local pcm, rate, note_s = {}, 16000, 0.14
    for _, hz in ipairs(notes) do
        for i = 0, rate * note_s - 1 do
            local edge = math.min(1, i / 160, (rate * note_s - i) / 480)
            pcm[#pcm + 1] = le(math.floor(hz > 0 and 15000 * edge * math.sin(2 * math.pi * hz * i / rate) or 0) % 65536, 2)
        end
    end
    local ms = #notes * note_s * 1000
    require("zulip.audio").play({ max_ms = ms + 3000 }, function(done)
        M.mute_until_ms = vim.uv.now() + ms + 350   -- + the player's start-up delay; kept short so a command spoken right after the beep is not zeroed
        local proc = spawn(config.voice.play_cmd, { stdin = wav(table.concat(pcm)), text = false }, function()
            done()
            if then_do then then_do() end
        end)
        return function() pcall(function() proc:kill(15) end) end
    end)
end

--- 🧑 2026-12-01 "the loading notification sound must play IMMEDIATELY": a quiet phone ringback (440 + 480 Hz, 2 s on, 4 s off, as the web app's) through the audio actor,
--- so it never overlaps speech and does not pause the reading. When it plays is the voice core's alone (its `sound <id> waiting`, after `handsfree.loading(true)`).
local ringback
--- Plays the ringback now, looping until `stop()` (the core said so, or it has no waiting sound). `then_do`: it ended.
function M.play_loading(then_do)
    if not ringback then
        local pcm = {}
        for i = 0, 6 * 16000 - 1 do
            local t = i / 16000
            local env = t < 2 and math.min(1, t / 0.03, (2 - t) / 0.03) or 0
            pcm[#pcm + 1] = le(math.floor(0.06 * 32767 * env * (math.sin(2 * math.pi * 440 * t) + math.sin(2 * math.pi * 480 * t))) % 65536, 2)
        end
        ringback = wav(table.concat(pcm))
    end
    local state = { stopped = false }
    require("zulip.audio").play({ max_ms = 600000 }, function(done)
        local function cycle()
            if state.stopped then done(); if then_do then then_do() end return end
            M.mute_until_ms = vim.uv.now() + 2350
            state.proc = spawn(config.voice.play_cmd, { stdin = ringback, text = false }, cycle)
        end
        cycle()
        return function() state.stopped = true; if state.proc then pcall(function() state.proc:kill(15) end) end end
    end)
    return function()
        state.stopped = true
        if state.proc then pcall(function() state.proc:kill(15) end) end
    end
end

--- Say a short confirmation such as "back three", then call `then_do(ok)` (also when speech fails, at once, so a command never waits on it).
--- `ok` is false when nothing was spoken (no speech, or none within 4 s): the caller can play a tone instead, so a sound never silently disappears.
function M.say(text, then_do)
    then_do = then_do or function() end
    local done = false
    local function finish(ok)
        if not done then
            done = true
            then_do(ok == true)
        end
    end
    local timer = vim.defer_fn(finish, 4000)
    local asked = vim.uv.now()
    local function tts(texts, idx, cb, opts)
        local hit = M.say_cache[texts[1]]
        if hit then return cb(nil, hit) end
        M.tts(texts, idx, cb, opts)
    end
    tts({ text }, 0, function(err, bundle)
        if err or not bundle then
            log("say %q failed: %s", text, tostring(err))
            return finish()
        end
        M.fetch(bundle, function(fetch_err)
            if fetch_err or not bundle.bytes or done then
                -- the clip exists but is not played: say why
                log("say %q: speech made after %d ms but not played: %s", text, vim.uv.now() - asked,
                    fetch_err and ("fetch failed: " .. tostring(fetch_err)) or not bundle.bytes and "no audio bytes" or "its 4 s wait had ended (the command already ran)")
                return finish()
            end
            pcall(function() timer:stop() end)   -- it plays: its end (not the 4 s wait) finishes it
            require("zulip.audio").play({ max_ms = (bundle.durationMs or 1500) + 3000 }, function(play_done)
                log("say %q: playing (%d ms after asked)", text, vim.uv.now() - asked)
                M.mute_until_ms = vim.uv.now() + (bundle.durationMs or 1500) + 350
                local proc = spawn(config.voice.play_cmd, { stdin = bundle.bytes, text = false }, function()
                    finish(true)
                    play_done()
                end)
                return function() pcall(function() proc:kill(15) end) end
            end)
        end)
    end, { front = true })
end

M.say_cache = {} -- spoken text -> bundle with bytes: prompts made ahead by `warm_say` (the core's `Warm`), played with no rendering wait

--- Makes prompts ahead, one at a time and behind everything asked for (not `front`), so a switch plays them from memory.
function M.warm_say(texts)
    for _, text in ipairs(texts) do
        if not M.say_cache[text] then
            M.tts({ text }, 0, function(err, bundle)
                if not err and bundle and bundle.bytes then M.say_cache[text] = bundle end
            end)
        end
    end
end

M.warmed = {} -- message id -> bundle of its first chunks, made ahead by `warm_chunks`
M.WARM_CHUNKS, M.WARM_KEEP = 2, 6

--- Makes the first chunks of `message` ahead (local speech or the service, behind everything asked for), kept in memory for the player.
function M.warm_chunks(message)
    if M.warmed[message.id] ~= nil then return end
    M.warmed[message.id] = false
    local chunks, block_of = M.play_chunks(M.blocks(message.content))
    if #chunks == 0 then return end
    M.tts(M.with_paragraph_ends(chunks, block_of, 0, M.WARM_CHUNKS), 0, function(err, bundle)
        if err or not bundle or not bundle.bytes then M.warmed[message.id] = nil; return end
        M.warmed[message.id] = bundle
        M.warmed_order = M.warmed_order or {}
        table.insert(M.warmed_order, message.id)
        while #M.warmed_order > M.WARM_KEEP do M.warmed[table.remove(M.warmed_order, 1)] = nil end
        log("warm: first %d chunk(s) of message %s made ahead", #bundle.texts, tostring(message.id))
    end)
end

--- Start the hands-free listener: `on_text(text)` gets each transcribed piece; `on_done(err)` once it is recording or failed.
function M.listen(on_text, on_done, on_kws)
    if M.listener or M.resolving then
        return on_done()
    end
    if require("zulip.stream").enabled() then
        return M.listen_stream(on_text, on_done, on_kws)
    end
    M.resolving = true
    M.resolve_device(function(device)
        M.resolving = false
        local absent = missing(M.record_cmd(device))
        if absent then
            return on_done(absent)
        end
        M.record(nil, M.record_cmd(device), on_text)
        on_done()
    end)
end

M.STREAM_DEAD_MS = 10000
M.KWS_DEAF_MS = 8000
M.MIC_RETRY_MS, M.MIC_RETRY_MAX_MS = 2000, 30000

--- The hands-free listener on `wstt record`: `on_text(utterance, id, quiet)` gets the words said since the last quiet each
--- time they change (`quiet` false), then once more when the speech stopped (`quiet` true); a keyword shows up in the first form
--- about one partial interval (1.5 s) after it is said, the final wording in the second.
function M.listen_stream(on_text, on_done, on_kws)
    local stream = require("zulip.stream")
    -- 🧑 2026-12-04 "restart should not break the current session": a live reload leaves the running `wstt record` alone (`detach_listener`) and the new modules take it over,
    -- with its tracker, so the take goes on without a gap; a process killed mid-take left the next ones deaf.
    local adopted = rawget(_G, "__zulip_stream")
    _G.__zulip_stream = nil
    if adopted and not (adopted.pid and vim.uv.kill(adopted.pid, 0) == 0) then adopted = nil end
    local tr = adopted and stream.adopt(adopted.tracker, vim.uv.now(), adopted.core_path == require("zulip.core").loaded_path, adopted.take) or stream.tracker(vim.uv.now())
    local function feed(tag, text, a)
        for _, u in ipairs(stream.step(tr, tag, text, a, vim.uv.now())) do on_text(u.text, u.id, u.quiet) end
    end
    require("zulip.handsfree").done_id = nil   -- ids start again at 1
    local listener = { tracker = tr, started_ms = vim.uv.now(), timer = vim.uv.new_timer() }
    -- 🧑 2026-12-04 "voice control is dead, not one partial for 64 s": a stream that gives no output at all (not even its silence statistics) for STREAM_DEAD_MS
    -- is logged and restarted once.
    listener.last_output_ms = vim.uv.now()
    local function tick()
        local silent = vim.uv.now() - listener.last_output_ms
        -- a keyword heard and no partial after it within KWS_DEAF_MS: the stream hears but delivers no transcript (a takeover that lost it), so it counts as dead too
        local deaf = listener.kws_ms and vim.uv.now() - listener.kws_ms > M.KWS_DEAF_MS
        if not listener.stopped and not listener.restarting and (silent > M.STREAM_DEAD_MS or deaf) then
            -- 🧑 2026-12-04 "wstt stops working after a while ... I just quit it, and now it works" (three times): restarting only
            -- `wstt record` looped (the mic opened and closed every 10 s); a deaf stream always restarts the daemon too
            log("stream: %s; running `wstt quit` and restarting the stream", deaf and ("a keyword and no transcript for %d s"):format((vim.uv.now() - listener.kws_ms) / 1000) or ("no output from wstt for %d s while voice control is on"):format(silent / 1000))
            listener.restarting, listener.stopped_by_user = true, true
            listener.quit = true
            listener.recorder:kill(15)
            return
        end
        if not listener.stopped then feed("tick", "") end
    end
    -- A reply that ended (sent or discarded) ends the utterance: what the take says next, the rest of the same breath ("tomato,
    -- potato, switch next"), is a new utterance, not part of one `handsfree` has finished with.
    local function split_done()
        local id = require("zulip.handsfree").done_id
        if id then feed("done", "", id) end
    end
    local function partial(text)
        listener.kws_ms = nil
        listener.take_text = text
        split_done()
        feed("partial", text)
        split_done()
    end
    listener.timer:start(250, 250, vim.schedule_wrap(tick))
    listener.partial, listener.tick = partial, tick   -- the tests feed these directly
    M.listener = listener
    local handlers = {
        on_ready = function(ms)
            log("stream: recording after %d ms", ms)
            -- recording is not hearing: the loss ends with the first output after the start
        end,
        on_kws = config.voice.kws ~= false and on_kws and function(word, seconds)
            listener.kws_ms = listener.kws_ms or vim.uv.now()
            on_kws(word, tr, seconds)
        end or nil,
        on_partial = partial,
        on_segment = function(index, text, seconds)
            feed("commit", text, index)
            if config.voice.kws ~= false then require("zulip.handsfree").segment(text, seconds) end   -- the core cuts the reply at the end word by these times
        end,
        on_clip_end = function() if config.voice.kws ~= false then require("zulip.handsfree").clip_end(require("zulip.stream").id(tr)) end end,
        on_output = function()
            listener.last_output_ms = vim.uv.now()
            if M.mic_lost and M.on_mic_back then M.mic_lost = nil; M.on_mic_back() end
        end,
        on_exit = function(result)
            listener.stopped = true
            listener.timer:stop()
            listener.timer:close()
            if result.code ~= 0 and not listener.stopped_by_user then
                log("stream: wstt record failed: %s", vim.trim(result.stderr or ""))
            end
            M.listener = nil
            if listener.restarting then
                if listener.quit then
                    local cmd = vim.list_extend(vim.deepcopy(config.voice.local_stt), { "quit" })
                    pcall(function() M.spawn(cmd, { text = true }, function(r) log("stream: wstt quit exited %d", r.code) vim.defer_fn(function() M.listen_stream(on_text, function() end, on_kws) end, M.MIC_RETRY_MS) end) end)
                    return
                end
                return M.listen_stream(on_text, function() end, on_kws)
            end
            -- 🧑 2026-12-08 "Voice control randomly turns off, and the app says the microphone is off. The human did nothing to cause it.": a recorder that
            -- dies on its own is a lost microphone, not an off switch: say why once and start it again, 2 s, 4 s, ... 30 s apart, until it records or the human turns voice control off
            if not listener.stopped_by_user and M.on_listener_stop then
                local lost = M.mic_lost or { tries = 0 }
                lost.tries, M.mic_lost = lost.tries + 1, lost
                M.on_listener_stop(lost.tries == 1 and ("the recorder ended: " .. vim.trim(result.stderr or "")) or nil)
                local delay_ms = math.min(M.MIC_RETRY_MAX_MS, M.MIC_RETRY_MS * 2 ^ (lost.tries - 1))
                log("stream: recorder lost (try %d); starting it again in %d s", lost.tries, delay_ms / 1000)
                vim.defer_fn(function()
                    if M.mic_lost == lost and not M.listener and require("zulip.handsfree").on then M.listen_stream(on_text, function() end, on_kws) end
                end, delay_ms)
            end
        end,
    }
    if adopted then
        log("stream: taking over the running wstt (pid %d) from the code before the reload", adopted.pid)
        for k, v in pairs(handlers) do adopted.recorder.handlers[k] = v end
        listener.recorder = adopted.recorder
    else
        listener.recorder = stream.start(config.voice.stream_language or nil, handlers)
        listener.recorder.handlers = handlers
    end
    on_done()
end

--- Milliseconds since the hands-free listener last heard speech; 0 while a piece is being spoken, `math.huge` when nobody listens.
function M.quiet_ms()
    local l = M.listener
    if not l then
        return math.huge
    end
    if l.tracker then
        return require("zulip.stream").quiet_ms(l.tracker, vim.uv.now())
    end
    if #l.piece > 0 and l.silent_ms < 300 then
        return 0
    end
    return vim.uv.now() - (l.last_speech_ms or 0)
end

--- Whether speech is in progress or still being transcribed (a reply must not close or send then).
function M.busy()
    local l = M.listener
    if l and l.tracker then
        return require("zulip.stream").busy(l.tracker, vim.uv.now())
    end
    return l ~= nil and (#l.piece > 0 or l.n_sent > l.n_done)
end

--- Stop the listener, dictation and relay timer (a reload).
function M.shutdown()
    M.stop_dictation()
    M.unlisten()
    if M.watching then
        M.watching:stop()
        M.watching:close()
        M.watching = nil
    end
end

--- A live reload: leave the running stream process alone and keep it for the next modules (`listen_stream` takes it over). Returns whether it did.
function M.detach_listener()
    local l = M.listener
    if not (l and not l.stopped and l.tracker and l.recorder and l.recorder.handlers and l.recorder.pid) then
        return false
    end
    l.timer:stop()
    l.timer:close()
    l.stopped = true
    M.listener = nil
    -- an open reply holds (and the reload carries) the words of the utterance going on: end it here, so the reopened reply gets only what is said after
    -- (else the new reply takes the whole utterance again when it ends: "please" + "please fix the build" was posted as "please please fix the build")
    local hf = package.loaded["zulip.handsfree"]
    if hf and hf.reply and not hf.reply.command then
        local stream = require("zulip.stream")
        stream.step(l.tracker, "done", "", stream.id(l.tracker), vim.uv.now())
    end
    local noop = function() end
    local h = l.recorder.handlers
    h.on_partial, h.on_kws, h.on_ready, h.on_output, h.on_segment, h.on_clip_end = noop, noop, noop, noop, noop, noop
    h.on_exit = function() _G.__zulip_stream = nil end
    _G.__zulip_stream = { recorder = l.recorder, tracker = l.tracker, take = { text = l.take_text or "", id = require("zulip.stream").id(l.tracker) }, pid = l.recorder.pid, core_path = require("zulip.core").loaded_path }
    log("stream: left running for the reload (pid %d)", l.recorder.pid)
    return true
end

--- Stop the hands-free listener.
function M.unlisten()
    M.mic_lost = nil
    if M.listener and not M.listener.stopped then
        M.listener.stopped_by_user = true
        M.listener.recorder:write("q")
    end
end

M.priorities = {}
--- Topics of closed tasks (name -> true); hidden unless unread.
M.closed = {}
local priorities_at = 0

--- Ask the service for the human manager's topic priorities (at most every minute); `on_change()` runs when they arrive and differ.
function M.refresh_priorities(on_change)
    if vim.uv.now() - priorities_at < 60000 then
        return
    end
    priorities_at = vim.uv.now()
    with_relay(function() end, function()
        call("ping", { t = vim.uv.now() }, function(err, result)
            if err or type(result) ~= "table" or type(result.priorities) ~= "table" then
                return
            end
            local fresh = {}
            for topic, number in pairs(result.priorities) do
                if type(number) == "number" then
                    fresh[topic] = number
                end
            end
            -- 🧑 "I'm still seeing old threads ... agent switching also gives them as options": topics of closed tasks, named by the service
            local closed = {}
            for _, name in ipairs(type(result.closed) == "table" and result.closed or {}) do
                closed[name] = true
            end
            if vim.inspect(fresh) ~= vim.inspect(M.priorities) or vim.inspect(closed) ~= vim.inspect(M.closed) then
                M.priorities, M.closed = fresh, closed
                on_change()
            end
        end)
    end)
end

--- Report whether the player, the recorder (with its microphone level) and the service work.
function M.check()
    local lines = {}
    local function report(ok, text)
        lines[#lines + 1] = (ok and "ok    " or "FAIL  ") .. text
    end
    local function service()
        with_relay(function(err)
            report(false, "service: " .. err)
            vim.notify(table.concat(lines, "\n"))
        end, function()
            call("ping", { t = vim.uv.now() }, function(err, result)
                report(not err, err and "service: " .. err or ("service: relay %d ms, stt %s, tts %s"):format(result.relayMs, result.workers.stt, result.workers.tts))
                vim.notify(table.concat(lines, "\n"))
            end)
        end)
    end
    local function recorder_on(device)
        local absent = missing(M.record_cmd(device))
        if absent then
            report(false, "recorder: " .. absent)
            return service()
        end
        local chunks, exit, eof = {}, nil, false
        local function settle_check()
            if not (exit and eof) then
                return
            end
            local audio = table.concat(chunks)
            local peak = 0
            for at = 1, #audio - FRAME_BYTES + 1, FRAME_BYTES do
                peak = math.max(peak, rms(audio:sub(at, at + FRAME_BYTES - 1)))
            end
            log("check: recorder exited %d, %d bytes, peak %d, stderr %q", exit.code, #audio, peak, vim.trim(exit.stderr or ""))
            if #audio == 0 then
                report(false, "recorder: no audio (exit " .. exit.code .. "): " .. vim.trim(exit.stderr or "") .. MIC_HINT)
                return service()
            end
            if peak == 0 then
                report(false, "recorder: " .. SILENT_MIC)
                return M.devices(function(err, devices)
                    report(not err, err and "devices: " .. err or "devices: " .. table.concat(vim.tbl_map(function(d)
                        return d.index .. " " .. d.name
                    end, devices), ", "))
                    service()
                end)
            end
            report(true, ("recorder: %d bytes, peak level %d (above %d counts as speech)"):format(#audio, peak, config.voice.silence_rms))
            local path = vim.fn.tempname() .. ".wav"
            write_file(path, wav(audio))
            M.stt(path, function(err, text)
                os.remove(path)
                log("check: heard %q %s", text or "", err or "")
                report(not err, err and "speech to text: " .. err or ("speech to text heard: %q"):format(text))
                service()
            end)
        end
        local proc = spawn(M.record_cmd(device), {
            stdin = true,
            text = false,
            stdout = function(_, data)
                vim.schedule(function()
                    if data then
                        chunks[#chunks + 1] = data
                    else
                        eof = true
                        settle_check()
                    end
                end)
            end,
        }, function(result)
            exit = result
            settle_check()
        end)
        vim.defer_fn(function()
            pcall(proc.write, proc, "q")
        end, 4000)
        vim.notify("zulip voice: recording 4 s from " .. device .. "; say a sentence")
    end
    local function recorder()
        M.resolve_device(recorder_on)
    end
    local absent = missing(config.voice.play_cmd)
    if absent then
        report(false, "player: " .. absent)
        return recorder()
    end
    spawn(config.voice.play_cmd, { stdin = wav(("\0"):rep(FRAME_BYTES * 3)), text = false }, function(result)
        report(result.code == 0, "player: " .. (result.code == 0 and "ran" or vim.trim(result.stderr or "")))
        recorder()
    end)
end

return M
