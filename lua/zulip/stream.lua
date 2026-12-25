--- Streaming speech to text with `wstt record` (github.com/SichangHe/works-stt): one long-running process that captures the
--- microphone itself and keeps its models warm, instead of one `wstt transcribe FILE` per piece.
---
--- What `record` prints (works-stt `Sources/wstt/WSTTMain.swift` lines 82-115, `Qwen3Session.swift` lines 52-64 and 160-173):
--- - stderr: `recording; press Control-C to finish\n`, then every 1.5 s or more `\r\27[2K` and the text of the whole take so far
---   (finished segments, then the unfinished one); no newline between partials, and the same text again when nothing new was said.
--- - on SIGINT: stderr `\nspeech_seconds=S finalize_seconds=F\n`, stdout the final text of the whole take.
--- It reports no segment boundaries of speech, so the core cuts an utterance: text unchanged for one more partial means quiet.
--- Since wstt's on-device keyword spotter (the web app's model and words), a heard keyword is its own stderr line
--- `kws: WORD t=SECONDS` (WORD is ATTENTION, POTATO, TOMATO or TORNADO, SECONDS the audio clock of the take) within about 0.3 s of
--- the word; older wstt never prints it, and everything then works from the partials alone.
--- With `--join` (a wstt whose `help` names it) `join: FIRST LAST TEXT`, while the human talks on: the committed segments FIRST to LAST (`seg:`) heard again as one recording,
--- without the full stop the recognizer puts at each pause. The partials keep the old text.
local config = require("zulip.config")
local core = require("zulip.core")
local ffi = require("ffi")
local M = {}

--- The tracker of the take lives in the voice core (`core/src/stream.rs`: which words are new speech, where an utterance ends); a tracker here is its handle.
--- Tags of `st_step`: partial (text: the whole take), commit (a segment the recognizer will no longer change), tick, done (the reply of utterance `a` ended), seed (a take already running).
local TAG = { partial = 0, commit = 1, tick = 2, done = 3, seed = 4 }

function M.tracker(now_ms) return core.lib().st_new(now_ms) end

--- One event for the tracker `tr`; returns the utterances it gives, `{ id, text, quiet }` each (`quiet`: the speech stopped; with `old`: that utterance ended before and said `old`), and logs what the core says.
function M.step(tr, tag, text, a, now_ms)
    local lib = core.lib()
    local n = lib.st_step(tr, TAG[tag], text, #text, a or 0, now_ms)
    local items = {}
    for rec in vim.gsplit(ffi.string(lib.st_out(), n), "\30", { plain = true }) do
        local kind, x, y, z = unpack(vim.split(rec, "\31", { plain = true }))
        if kind == "u" then items[#items + 1] = { id = tonumber(x), quiet = y == "1", text = z }
        elseif kind == "r" then items[#items + 1] = { id = tonumber(x), old = y, text = z }   -- an utterance that ended is worded differently now
        elseif kind == "l" then require("zulip.voice").log("stream: %s", x) end
    end
    return items
end

--- A tracker handed over by the code before a reload: a handle goes on as it is; the table of the code before the core had one is replaced, its take counting as consumed.
--- A handle of another core file is replaced the same way, from `take` (`{ text, id }`: the last partial and the utterance id the old tracker was at): a fresh tracker would
--- hear the whole take as new speech and give again the words already in the reply.
function M.adopt(old, now_ms, same_core, take)
    -- a handle is an index into the tables of the core library that made it: a reload onto a newer core file has other tables, and every step on the old handle gives nothing
    if type(old) == "number" and same_core ~= false then return old end
    if type(old) == "number" then old = take or {} end
    local tr = M.tracker(now_ms)
    M.step(tr, "seed", old.text or "", old.id or 1, now_ms)
    return tr
end

function M.busy(tr, now_ms) return core.lib().st_busy(tr, now_ms) == 1 end
function M.quiet_ms(tr, now_ms) return core.lib().st_quiet_ms(tr, now_ms) end
function M.id(tr) return core.lib().st_id(tr) end

--- A parser for what `record` writes to stderr, one `feed(data)` call per chunk read. Returns the items of the chunk:
--- `{ kind = "ready" | "stats" | "kws" | "error" | "partial", text }` (a `kws` item also has `word` and `seconds`). A partial has no terminator (the next one, or `\n`, ends it) and
--- is one write, so it normally arrives in one chunk: it is reported at once, again with its rest when a long one is split.
function M.parser()
    local MARK, mode, buf, held = "\r\27[2K", "note", "", ""
    return function(data)
        local items, pos = {}, 1
        data, held = held .. data, ""
        for n = math.min(#MARK - 1, #data), 1, -1 do   -- a mark cut by the read: its rest comes with the next chunk
            if data:sub(-n) == MARK:sub(1, n) then data, held = data:sub(1, -n - 1), MARK:sub(1, n) break end
        end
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
                local first, last, joined = buf:match("^join: (%d+) (%d+) (.*)$")
                if first then
                    items[#items + 1] = { kind = "join", first = tonumber(first), last = tonumber(last), text = joined }
                    goto continue
                end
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

local can_join, asked = {}, {}   -- program -> whether its `help` names `--join` (an older wstt ends at an option it does not know)
--- Asks once per program and waits at most 0.3 s: a take that starts before the answer goes without `--join`.
function M.probe_join()
    local cmd = config.voice.local_stt
    local key = table.concat(cmd, " ")
    if asked[key] then return can_join[key] == true end
    asked[key] = true
    pcall(vim.system, vim.list_extend(vim.deepcopy(cmd), { "help" }), { text = true, timeout = 5000 }, function(r)
        can_join[key] = ((r.stdout or "") .. (r.stderr or "")):find("--join", 1, true) ~= nil
    end)
    vim.wait(300, function() return can_join[key] ~= nil end, 5)
    return can_join[key] == true
end

--- Start `record`; `on_partial(text)` gets each partial, `on_exit(result)` the end (`result.stdout` is the final text).
--- The returned object takes `write("q")` (SIGINT: finish and print the final text) and `kill(signal)` like the recorder of
--- the ffmpeg path, so the callers stop it the same way.
function M.start(language, handlers)
    local cmd = vim.list_extend(vim.deepcopy(config.voice.local_stt), { "record", "--no-clipboard" })
    if language then
        vim.list_extend(cmd, { "--language", language })
    end
    if config.voice.join and M.probe_join() then cmd[#cmd + 1] = "--join" end
    local said = {}   -- the text of each committed segment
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
                    elseif item.kind == "join" then
                        local old = {}
                        for i = item.first, item.last do if (said[i] or "") ~= "" then old[#old + 1] = said[i] end end
                        log("stream: segments %d-%d heard again as one: %q", item.first, item.last, item.text)
                        if handlers.on_join then handlers.on_join(table.concat(old, " "), item.text) end
                    elseif item.kind == "seg" then
                        said[item.index] = item.text
                        log("stream: segment %d from %.2f s of the take", item.index, item.seconds)   -- no words: shows where the recognizer cuts
                        if handlers.on_segment then handlers.on_segment(item.index, item.text, item.seconds) end
                        -- wstt committed a segment: its speech is over (the transcript of the take keeps coming); the core's `ClipEnd` (tag 23) stops it holding reading
                        if handlers.on_clip_end then handlers.on_clip_end(item.index) end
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
