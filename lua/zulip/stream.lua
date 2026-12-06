--- Streaming speech to text with `wstt record` (github.com/SichangHe/works-stt): one long-running process that captures the
--- microphone itself and keeps its models warm, instead of one `wstt transcribe FILE` per piece.
---
--- What `record` prints (works-stt `Sources/wstt/WSTTMain.swift` lines 82-115, `Qwen3Session.swift` lines 52-64 and 160-173):
--- - stderr: `recording; press Control-C to finish\n`, then every 1.5 s or more `\r\27[2K` and the text of the whole take so far
---   (finished segments, then the unfinished one); no newline between partials, and the same text again when nothing new was said.
--- - on SIGINT: stderr `\nspeech_seconds=S finalize_seconds=F\n`, stdout the final text of the whole take.
--- It reports no segment boundaries, so an utterance is cut here: text unchanged for one more partial means quiet.
--- Since wstt's on-device keyword spotter (the web app's model and words), a heard keyword is its own stderr line
--- `kws: WORD t=SECONDS` (WORD is ATTENTION, POTATO, TOMATO or TORNADO, SECONDS the audio clock of the take) within about 0.3 s of
--- the word; older wstt never prints it, and everything then works from the partials alone.
local config = require("zulip.config")
local M = {}

--- Levenshtein distance of two strings.
function M.edit_distance(a, b)
    local d = {}
    for i = 0, #a do
        d[i] = { [0] = i }
    end
    for j = 1, #b do
        d[0][j] = j
    end
    for i = 1, #a do
        for j = 1, #b do
            d[i][j] = math.min(d[i - 1][j] + 1, d[i][j - 1] + 1, d[i - 1][j - 1] + (a:sub(i, i) == b:sub(j, j) and 0 or 1))
        end
    end
    return d[#a][#b]
end

--- Words of `text` as `{ raw, norm }` pairs; `norm` is lower case without punctuation (CJK bytes kept) and never empty.
local function tokens(text)
    local out = {}
    for raw in text:gmatch("%S+") do
        local norm = raw:lower():gsub("[^%w\128-\255]+", "")
        if norm ~= "" then
            out[#out + 1] = { raw = raw, norm = norm }
        end
    end
    return out
end

local WINDOW = 80
-- 🧑 2026-12-04 "it ate my input and repeated my previous one": the words of the take searched for the end of the last utterance were the last WINDOW too, so an utterance
-- longer than that pushed the anchor out of the window and the old tail came back as the start of the new reply. The base keeps its last WINDOW words; the take is searched far wider.
local TAKE_WINDOW = 600
local function tail(words, n)
    n = n or WINDOW
    return #words > n and vim.list_slice(words, #words - n + 1) or words
end

--- The words of the take `text` that come after those of `base` (the tokens of the take when the last utterance ended),
--- as one string. Aligned by longest common subsequence over the last `WINDOW` words, so that a segment finishing with
--- slightly different words, or one briefly missing while it is transcribed (`Qwen3Session.startPartial` lists only
--- finished segments), does not count as new speech.
function M.utterance(base, text)
    local words, base_tail = tail(tokens(text), TAKE_WINDOW), tail(base)
    local n, m = #base_tail, #words
    -- `len[i][j]`: the longest common subsequence of `base_tail[i..]` and `words[j..]`
    local len = {}
    for i = 1, n + 1 do
        len[i] = {}
        for j = 1, m + 1 do
            len[i][j] = 0
        end
    end
    for i = n, 1, -1 do
        for j = m, 1, -1 do
            len[i][j] = base_tail[i].norm == words[j].norm and len[i + 1][j + 1] + 1 or math.max(len[i + 1][j], len[i][j + 1])
        end
    end
    -- Walk from the start so that a repeated word (a command word said twice) matches its first occurrence and the repeat stays new.
    -- A match that stands alone (neither neighbour matched) far from the end of the base is a coincidence of an old word, not an anchor.
    local last_i, last_j, run, i, j, kept = 0, 0, 0, 1, 1, 0
    local function close_run(end_i, end_j)
        if run >= 2 or (run == 1 and (n <= 3 or end_i > n - 3)) then
            -- The words of the take before this anchor must be mostly the old text. If not, the take moved on by more than the window
            -- while nothing was heard, and the anchor is the human repeating a phrase ("tomato, potato, switch next" twice): everything
            -- before it is new speech, not to be dropped.
            if (kept + run) * 2 >= end_j then
                last_i, last_j, kept = end_i, end_j, kept + run
            else
                last_i, last_j, kept = 0, 0, 0
            end
        end
        run = 0
    end
    while i <= n and j <= m do
        if base_tail[i].norm == words[j].norm then
            run, i, j = run + 1, i + 1, j + 1
        else
            if run > 0 then
                close_run(i - 1, j - 1)
            end
            if len[i + 1][j] >= len[i][j + 1] then
                i = i + 1
            else
                j = j + 1
            end
        end
    end
    if run > 0 then
        close_run(i - 1, j - 1)
    end
    local from, edit = last_j + 1, M.edit_distance
    -- a word right after the last match that only differs from the old text's word there is that word revised
    local k = 1
    while last_i > 0 and words[from] and base_tail[last_i + k] and edit(words[from].norm, base_tail[last_i + k].norm) <= 2 do
        from, k = from + 1, k + 1
    end
    return table.concat(vim.tbl_map(function(w) return w.raw end, vim.list_slice(words, from)), " ")
end

--- A tracker of the take: `{ base, text, utt, id, same, changed_ms }`. `segs` holds the committed segments by index once the
--- recognizer reports them (`seg:` lines, `M.commit`); the tracker then follows the take by word position (`pos`), with no phrase search.
function M.tracker(now_ms)
    return { base = {}, text = "", utt = "", id = 1, same = 0, changed_ms = now_ms or 0, segs = {}, nseg = 0, pos = 0, words = {}, tail_n = 0, n_committed = 0, segmented = false }
end

--- The words of the committed segments that follow one another from the start of the take, and how many segments that is.
local function committed(tr)
    local words, k = {}, 0
    while tr.segs[k] ~= nil do
        for _, w in ipairs(tokens(tr.segs[k])) do words[#words + 1] = w end
        k = k + 1
    end
    return words, k
end

--- A segment was committed (`seg: INDEX START TEXT` of a recognizer that has them): its text can no longer change. What was consumed stays consumed:
--- a position inside the unfinished tail moves with that tail into the committed segment.
function M.commit(tr, index, text)
    local before, k = committed(tr)
    tr.segmented = true
    if tr.segs[index] ~= nil then return end
    tr.segs[index] = text
    if index == k and tr.pos > #before then
        local seg_n = #tokens(text)
        tr.pos = #before + math.min(tr.pos - #before, seg_n)
    end
end

--- The words of the take: the committed segments, then what the partial `text` holds after them. `nil` when the partial lacks a committed segment
--- (one still being transcribed is missing from the partials for a moment): the last words stay.
local function take_words(tr, text)
    local head = committed(tr)
    local all = tokens(text)
    if #all < #head then return nil end
    local words = head
    for i = #head + 1, #all do words[#words + 1] = all[i] end
    tr.n_committed, tr.tail_n = #head, #all - #head
    return words
end

--- A tracker handed over by the code before a reload: fields it lacks are added, and when no utterance is going on, everything the take says now counts as consumed
--- (so nothing said before the reload is delivered again, whatever the old tracker held).
function M.adopt(tr, now_ms)
    tr.segs, tr.nseg, tr.pos, tr.words = tr.segs or {}, tr.nseg or 0, tr.pos or 0, tr.words or {}
    tr.n_committed, tr.tail_n, tr.segmented = tr.n_committed or 0, tr.tail_n or 0, tr.segmented or false
    if tr.utt == "" then
        tr.base = tail(tokens(tr.text or ""))
        tr.same, tr.changed_ms = 0, now_ms
    end
    return tr
end

--- Take one partial. Returns the utterance so far and its id, and whether it changed.
function M.feed(tr, text, now_ms)
    local utt
    if tr.segmented then
        local words = take_words(tr, text)
        if words then tr.words = words end
        words = tr.words
        local from = math.min(tr.pos, #words) + 1
        utt = table.concat(vim.tbl_map(function(w) return w.raw end, vim.list_slice(words, from)), " ")
    else
        utt = M.utterance(tr.base, text)
    end
    tr.text = text
    local changed = utt ~= tr.utt
    if changed then
        tr.utt, tr.same, tr.changed_ms = utt, 0, now_ms
    else
        tr.same = tr.same + 1
    end
    return tr.utt, tr.id, changed
end

--- Whether the utterance has ended: some words, then a repeated partial, or no change for `stall_ms`.
function M.is_quiet(tr, now_ms, stall_ms)
    return tr.utt ~= "" and (tr.same >= 1 or now_ms - tr.changed_ms >= stall_ms)
end

--- Close the utterance: what the take says now is the base of the next one (by position when the recognizer reports segments).
function M.close(tr, now_ms)
    local utt, id = tr.utt, tr.id
    if tr.segmented then tr.pos = #tr.words end
    tr.base, tr.utt, tr.id, tr.same, tr.changed_ms = tail(tokens(tr.text)), "", tr.id + 1, 0, now_ms
    return utt, id
end

--- Milliseconds since the human last changed what was heard; 0 while an utterance is going on, `math.huge` before any.
function M.quiet_ms(tr, now_ms, stall_ms)
    if tr.utt ~= "" and not M.is_quiet(tr, now_ms, stall_ms) then
        return 0
    end
    return now_ms - tr.changed_ms
end

--- A parser for what `record` writes to stderr, one `feed(data)` call per chunk read. Returns the items of the chunk:
--- `{ kind = "ready" | "stats" | "kws" | "error" | "partial", text }` (a `kws` item also has `word` and `seconds`). A partial has no terminator (the next one, or `\n`, ends it) and
--- is one write, so it normally arrives in one chunk: it is reported at once, again with its rest when a long one is split.
function M.parser()
    local MARK, mode, buf = "\r\27[2K", "note", ""
    return function(data)
        local items, pos = {}, 1
        while pos <= #data do
            local mark, newline = data:find(MARK, pos, true), data:find("\n", pos, true)
            local at, len = newline, 1
            if mark and (not newline or mark < newline) then
                at, len = mark, #MARK
            end
            local piece = data:sub(pos, (at or #data + 1) - 1)
            buf = buf .. piece
            if mode == "partial" and piece ~= "" then
                items[#items + 1] = { kind = "partial", text = buf }
            end
            if not at then
                break
            end
            if mode == "note" and buf ~= "" then
                local word, seconds = buf:match("^kws: (%S+) t=([%d.]+)$")
                local index, start, text = buf:match("^seg: (%d+) ([%d.]+) ?(.*)$")
                if index then
                    items[#items + 1] = { kind = "seg", index = tonumber(index), seconds = tonumber(start), text = text }
                    goto continue
                end
                local kind = word and "kws" or buf:match("^recording;") and "ready" or buf:match("^streaming input") and "ready" or buf:match("^speech_seconds=") and "stats" or "error"
                items[#items + 1] = { kind = kind, text = buf, word = word, seconds = seconds and tonumber(seconds) }
            end
            ::continue::
            buf, mode, pos = "", len == #MARK and "partial" or "note", at + len
        end
        return items
    end
end

--- Whether `voice.local_stt` is `wstt` and streaming is not turned off with `voice.stream = false`.
function M.enabled()
    local program = config.voice.local_stt and config.voice.local_stt[1]
    -- through `via` (ssh) a signal would not reach `record`, so the pieces stay there
    return config.voice.stream ~= false and #config.voice.via == 0 and program ~= nil and vim.fs.basename(program) == "wstt"
end

--- Start `record`; `on_partial(text)` gets each partial, `on_exit(result)` the end (`result.stdout` is the final text).
--- The returned object takes `write("q")` (SIGINT: finish and print the final text) and `kill(signal)` like the recorder of
--- the ffmpeg path, so the callers stop it the same way.
function M.start(language, handlers)
    local cmd = vim.list_extend(vim.deepcopy(config.voice.local_stt), { "record", "--no-clipboard" })
    if language then
        vim.list_extend(cmd, { "--language", language })
    end
    local log = require("zulip.voice").log
    log("stream: starting %s", table.concat(cmd, " "))
    local started, parse = vim.uv.now(), M.parser()
    local proc = require("zulip.voice").spawn(cmd, {
        text = true,
        stderr = function(_, data)
            if not data then
                return
            end
            vim.schedule(function()
                if handlers.on_output then handlers.on_output() end
                for _, item in ipairs(parse(data)) do
                    if item.kind == "partial" then
                        handlers.on_partial(item.text)
                    elseif item.kind == "seg" then
                        if handlers.on_segment then handlers.on_segment(item.index, item.text, item.seconds) end
                    elseif item.kind == "kws" then
                        log("stream: keyword %s at %.2f s of the take", item.word, item.seconds)
                        if handlers.on_kws then
                            handlers.on_kws(item.word, item.seconds)
                        end
                    else
                        log("stream: %s: %s", item.kind, item.text)
                        if item.kind == "ready" then
                            handlers.on_ready(vim.uv.now() - started)
                        end
                    end
                end
            end)
        end,
    }, function(result)
        log("stream: exited %d; final text %q; stderr tail %q", result.code, vim.trim(result.stdout or ""), (result.stderr or ""):sub(-200))
        handlers.on_exit(result)
    end)
    return {
        proc = proc,
        handlers = handlers,   -- read at call time: a reload hands the running process to the new modules by replacing these
        pid = proc.pid,
        write = function(self, text)
            if text == "q" then
                self.proc:kill(2)
            end
        end,
        kill = function(self, signal)
            self.proc:kill(signal)
        end,
    }
end

return M
