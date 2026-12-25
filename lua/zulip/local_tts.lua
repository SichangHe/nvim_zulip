--- Speech made on the laptop by `config.voice.local_tts` (works-tts: Kokoro on the GPU), instead of the voice service.
-- 🧑 "on the laptop, we should just do text to speech on the laptop, so we don't have the latency"
-- One long-lived `wtts --lines DIR` (through `config.voice.via` when Neovim runs remotely) keeps the model loaded:
-- each text line in, one WAV path out. The WAVs of a batch are joined into one bundle shaped like the service's.
local config = require("zulip.config")
local ffi = require("ffi")
local M = {}

--- The engine answers one line at a time and cannot cancel, so jobs wait here and only one is on the engine (`inflight`):
--- a job not yet sent can be dropped (`supersede`) or put ahead (`front`).
local engine = nil -- {proc, pending = {job...}, inflight = job|nil, buf, ready}

--- The error of a job dropped because a new play, switch or stop made it stale.
M.SUPERSEDED = "superseded"

local function u32(s, i)
    local a, b, c, d = s:byte(i, i + 3)
    return a + b * 256 + c * 65536 + d * 16777216
end
local function u16(s, i)
    local a, b = s:byte(i, i + 1)
    return a + b * 256
end
local function le32(n)
    return string.char(n % 256, math.floor(n / 256) % 256, math.floor(n / 65536) % 256, math.floor(n / 16777216) % 256)
end

--- `{fmt = fmt chunk body, data = sample bytes, bytes_per_s}` of a RIFF WAV, or nil.
function M.parse_wav(bytes)
    if #bytes < 12 or bytes:sub(1, 4) ~= "RIFF" or bytes:sub(9, 12) ~= "WAVE" then
        return nil
    end
    local i, fmt, data = 13, nil, nil
    while i + 8 <= #bytes + 1 do
        local id, size = bytes:sub(i, i + 3), u32(bytes, i + 4)
        local body = bytes:sub(i + 8, i + 7 + size)
        if id == "fmt " then
            fmt = body
        elseif id == "data" then
            data = body
        end
        i = i + 8 + size + size % 2
    end
    if not fmt or not data then
        return nil
    end
    local channels, rate, bits = u16(fmt, 3), u32(fmt, 5), u16(fmt, 15)
    return { fmt = fmt, data = data, bytes_per_s = rate * channels * bits / 8 }
end

local function samples_of(wav)
    if wav.fmt:byte(15) ~= 16 or u16(wav.fmt, 3) ~= 1 then return nil end   -- 16-bit mono, as the engine writes
    local n = math.floor(#wav.data / 2)
    local x = ffi.new("int16_t[?]", math.max(n, 1))
    ffi.copy(x, wav.data, n * 2)
    return x, n
end
local PCM16_MONO = "\1\0\1\0"
--- A 32-bit float clip (what `wtts` writes) as 16-bit samples, held within full level (not a number: silence); any other clip as it is.
--- The guard, the lead-in and the fade below, and the joining, all work on 16-bit samples: on the float clips they did nothing (found 2026-12-23 by m1_terminal_viz.md on the M1's files).
function M.to_16bit(wav)
    local f = wav.fmt
    local tag = u16(f, 1)
    if tag == 0xFFFE and #f >= 26 then tag = u16(f, 25) end   -- "extensible": the real format is the first two bytes of its sub-format
    if tag ~= 3 or u16(f, 3) ~= 1 or u16(f, 15) ~= 32 then return wav end
    local n = math.floor(#wav.data / 4)
    local from, to = ffi.new("float[?]", math.max(n, 1)), ffi.new("int16_t[?]", math.max(n, 1))
    ffi.copy(from, wav.data, n * 4)
    for i = 0, n - 1 do
        local v = from[i]
        if v ~= v then v = 0 elseif v > 1 then v = 1 elseif v < -1 then v = -1 end
        to[i] = v * 32767
    end
    local rate = u32(f, 5)
    return { fmt = PCM16_MONO .. le32(rate) .. le32(rate * 2) .. "\2\0\16\0", data = ffi.string(to, n * 2), bytes_per_s = rate * 2 }
end

--- 🧑 2026-12-23 "text to speech ... It makes these explosive sounds": a clip is looked at before it plays. Noise at full level (neighbouring samples `BURST` apart on average over 20 ms, which
--- no speech reaches) is silenced, half a sample at the end (it would turn all that is joined after it into noise) is dropped; both are logged, with the clip's peak.
M.BURST = 12000
function M.defuse(wav, what)
    local x, n = samples_of(wav)
    if not x then return wav end
    local odd = #wav.data % 2 == 1
    local size, peak, bursts, clipped = math.max(1, math.floor(wav.bytes_per_s / 2 / 50)), 0, 0, 0
    for from = 0, n - 1, size do
        local to, sum = math.min(n, from + size), 0
        for i = from, to - 1 do
            local a = math.abs(x[i])
            if a > peak then peak = a end
            if a >= 32767 then clipped = clipped + 1 end
            if i > from then sum = sum + math.abs(x[i] - x[i - 1]) end
        end
        if to - from > 1 and sum / (to - from - 1) > M.BURST then
            bursts = bursts + 1
            ffi.fill(x + from, (to - from) * 2)
        end
    end
    if bursts > 0 or odd or clipped > 50 then
        require("zulip.voice").log("local tts: %s: %d ms of full-level noise silenced%s, peak %d, %d samples at the limit", what, bursts * 20, odd and ", half a sample dropped" or "", peak, clipped)
    end
    if bursts == 0 and not odd then return wav end
    return { fmt = wav.fmt, data = ffi.string(x, n * 2), bytes_per_s = wav.bytes_per_s }
end
--- `wav` with the 5 ms after byte `skip` of its samples rising from silence: playback starts there.
function M.ramp_in(wav, skip)
    local x, n = samples_of(wav)
    if not x then return wav end
    local from, len = math.floor(skip / 2), math.floor(wav.bytes_per_s / 2 / 200)
    for i = 0, math.min(len, n - from) - 1 do x[from + i] = x[from + i] * i / len end
    return { fmt = wav.fmt, data = ffi.string(x, n * 2), bytes_per_s = wav.bytes_per_s }
end

--- One WAV from several of the same format, with each part's start in milliseconds.
function M.join_wavs(wavs)
    local parts, offsets, t = {}, {}, 0
    for _, w in ipairs(wavs) do
        table.insert(offsets, math.floor(t + 0.5))
        table.insert(parts, w.data)
        t = t + #w.data / w.bytes_per_s * 1000
    end
    local data = table.concat(parts)
    local fmt = wavs[1].fmt
    local head = "RIFF" .. le32(4 + 8 + #fmt + 8 + #data) .. "WAVE" .. "fmt " .. le32(#fmt) .. fmt .. "data" .. le32(#data)
    return head .. data, offsets, math.floor(t + 0.5)
end

local function spawn(cmd, opts, on_exit)
    return require("zulip.voice").spawn(cmd, opts, on_exit)
end

--- A job (or the engine loading) taking longer than this makes the clip fall back to the voice service;
--- jobs wait for the ones ahead of them, so each gets this long once its turn comes.
M.TIMEOUT_MS = 8000

local function log(...)
    require("zulip.voice").log(...)
end

local function fail_all(why)
    local e = engine
    engine = nil
    log("local tts: %s", why)
    if e then
        local all = vim.list_extend(e.inflight and { e.inflight } or {}, e.pending)
        for _, job in ipairs(all) do
            job.on_path(why)
        end
    end
end

local function dir()
    return "/tmp/nvim_zulip_tts_" .. vim.fn.getpid()
end
vim.api.nvim_create_autocmd("VimLeavePre", { group = vim.api.nvim_create_augroup("zulip_local_tts", {}), callback = function() vim.fn.delete(dir(), "rf") end })

local trace = require("zulip.trace")

--- Stopgap for wtts up to v0.4.8, which has no words for these (🧑 2026-12-25 "The double equal sign ... is still pronounced as x", "`n - 1` does not have the minus sign pronounced").
--- The full rules are the shared library's (agent_manager zulip-voice/wtts-config.default.toml), in wtts from the next release on: remove this then. Text already in words passes unchanged.
function M.sayable(text)
    local t = text:gsub("%s*====+%s*", " ")
    t = t:gsub("%s*!==?%s*", " not equal to "):gsub("%s*===?%s*", " equals "):gsub("%s*<=%s*", " at most "):gsub("%s*>=%s*", " at least ")
    t = t:gsub("%s*%+=%s*", " plus equals "):gsub("%s*%-=%s*", " minus equals ")
    t = t:gsub("%s*=%f[^=>]%s*", " equals ")
    for _, mu in ipairs({ "\194\181", "\206\188" }) do t = t:gsub("(%d)%s*" .. mu .. "s%f[^%w]", "%1 microseconds"):gsub(mu .. "s%f[^%w]", "microseconds") end
    t = t:gsub("%s*\226\136\146%s*", " minus ")
    -- a hyphen with spaces is a minus after a single letter or a bracket and before a number, or between single letters ("a" and "I" are words)
    t = t:gsub("%f[%w'](%d*%a) %- (%d)", "%1 minus %2"):gsub("(%w[%(%[][^%(%)%[%]]*[%)%]]) ?%- ?(%d)", "%1 minus %2")
    t = t:gsub("%f[%w'](%d*%a) %- ([b-zB-HJ-Z])%f[^%w']", "%1 minus %2")
    t = t:gsub("%f[%w'%-/%.]([a-uw-zN])%-(%d+)%f[^%w%-]", "%1 minus %2")
    return t
end

--- Send the next waiting job to the engine when it is idle.
local function pump(e)
    if e.inflight or not e.pending[1] or engine ~= e then
        return
    end
    local job = table.remove(e.pending, 1)
    e.inflight = job
    job.sent_ms = vim.uv.now()
    if job.traced then
        trace.mark("started", "tts started", "job " .. job.n)
    end
    e.proc:write(M.sayable(job.text:gsub("[\r\n]+", " ")) .. "\n")
end

local function start()
    if engine then
        return engine
    end
    local e = { pending = {}, buf = "", ready = false, started = vim.uv.now() }
    engine = e
    local cmd = vim.list_extend(vim.deepcopy(config.voice.local_tts), { "--lines", dir() })
    log("local tts: starting engine: %s", table.concat(cmd, " "))
    e.proc = spawn(cmd, {
        stdin = true,
        stdout = function(_, chunk)
            if not chunk then
                return
            end
            vim.schedule(function()
                e.buf = e.buf .. chunk
                for line in function() local l, rest = e.buf:match("^(.-)\n(.*)$"); if l then e.buf = rest end; return l end do
                    if line == "ready" then
                        e.ready = true
                        log("local tts: engine ready after %d ms", vim.uv.now() - e.started)
                    elseif vim.startswith(line, dir() .. "/") then
                        -- Only output paths answer jobs; the engine's libraries also print (e.g. "Using cached model at: ...").
                        local job = e.inflight
                        e.inflight = nil
                        if job and job.traced then
                            trace.mark("finished", "tts finished", ("job %d, %d ms"):format(job.n, vim.uv.now() - (job.sent_ms or 0)))
                        end
                        log("local tts: %s -> %s%s", job and ("job " .. job.n) or "no job waiting", line, job and job.late and " (late, dropped)" or "")
                        if job and (job.late or job.dead) then
                            if #config.voice.via == 0 then
                                vim.uv.fs_unlink(line)
                            else
                                spawn({ "rm", "-f", line }, {}, function() end)
                            end
                        elseif job then
                            job.on_path(nil, line)
                        end
                        pump(e)
                    else
                        log("local tts: engine says %q", line)
                    end
                end
            end)
        end,
    }, function(result)
        if engine == e then
            fail_all(("local speech engine exited (code %d): %s"):format(result.code, vim.trim(result.stderr or "")))
        end
    end)
    return e
end

--- The bytes of the local file `path`, which is then removed; nil when it cannot be read.
function M.read_file(path)
    local fd = vim.uv.fs_open(path, "r", 438)
    if not fd then
        return nil
    end
    local stat = vim.uv.fs_fstat(fd)
    local bytes = stat and vim.uv.fs_read(fd, stat.size, 0)
    vim.uv.fs_close(fd)
    vim.uv.fs_unlink(path)
    return bytes
end

--- Render one line of text on the laptop; `on_done(err, wav)`.
local jobs = 0
--- 🧑 2026-12-17 "the Mac is warm": the engine keeps its model loaded (and some CPU) while idle; with voice control off it is stopped after
--- `M.IDLE_MS` without a request (the next one starts it again). With voice control on it stays, so reading never waits for a model load.
M.IDLE_MS = 10 * 60 * 1000
local idle
local function arm_idle()
    idle = idle or vim.uv.new_timer()
    idle:stop()
    idle:start(M.IDLE_MS, 0, vim.schedule_wrap(function()
        local e = engine
        if not e then return end
        if #e.pending > 0 or e.inflight or require("zulip.handsfree").on then return arm_idle() end
        log("local tts: engine idle for %d s with voice control off, stopping it", M.IDLE_MS / 1000)
        M.stop()
    end))
end
local function render(text, on_done, traced, front)
    local e = start()
    arm_idle()
    jobs = jobs + 1
    local job
    local timer = vim.uv.new_timer()
    timer:start(M.TIMEOUT_MS * (#e.pending + (e.inflight and 1 or 0) + 1), 0, vim.schedule_wrap(function()
        timer:close()
        job.late = true
        local why = e.ready and "the engine did not answer" or "the engine is still loading"
        log("local tts: job %d timed out after %d ms (%s)", job.n, M.TIMEOUT_MS, why)
        job.on_path(why .. " within " .. M.TIMEOUT_MS / 1000 .. " s")
        if e.ready then
            M.stop() -- hung: the next request starts a fresh engine
        end
    end))
    job = {
        n = jobs,
        text = text,
        traced = traced,
        front = front,
        on_path = function(err, path)
            if not timer:is_closing() then
                timer:stop()
                timer:close()
            elseif not job.late then
                log("local tts: job %d answered again after it was settled, ignored", job.n)
                return
            end
            job.on_path = function() end
            if err then
                return on_done(err)
            end
            local function got(bytes)
                if traced then
                    trace.mark("read", "WAV read", #bytes .. " bytes")
                end
                local wav = M.parse_wav(bytes)
                if not wav then
                    return on_done("not a WAV file: " .. path)
                end
                on_done(nil, M.defuse(M.to_16bit(wav), ("job %d"):format(job.n)))
            end
            if #config.voice.via == 0 then
                -- the file is local: read and remove it here, no `cat`/`rm` processes
                local bytes = M.read_file(path)
                if not bytes then
                    return on_done("could not read " .. path)
                end
                return got(bytes)
            end
            spawn({ "cat", path }, { text = false }, function(result)
                if result.code ~= 0 then
                    return on_done("could not read " .. path)
                end
                spawn({ "rm", "-f", path }, {}, function() end)
                got(result.stdout)
            end)
        end,
    }
    -- a job that is waited for goes ahead of look-ahead jobs (but behind earlier waited-for ones)
    local at = #e.pending + 1
    if job.front then
        at = 1
        while e.pending[at] and e.pending[at].front do
            at = at + 1
        end
    end
    table.insert(e.pending, at, job)
    -- 🧑 2026-12-20 "playing the waiting or loading sound while nothing is really loading" (log 18:49:15: a jump waited 3.2 s behind speech for the old spot):
    -- the engine cannot cancel the job it is rendering, so when the one it renders is stale and a job is waited for, a fresh engine (ready in ~0.2 s) takes the queue
    if job.front and e.inflight and e.inflight.dead then
        log("local tts: job %d is waited for behind a stale job: restarting the engine", job.n)
        local old = e
        engine, old.inflight = nil, nil
        pcall(function() old.proc:kill(15) end)
        e = start()
        e.pending = old.pending
        at = 1
    end
    local depth = #e.pending - 1 + (e.inflight and 1 or 0)
    log("local tts: job %d (%d chars, engine %s, %d ahead%s)", job.n, #text, e.ready and "ready" or "loading", at - 1 + (e.inflight and 1 or 0), job.front and ", front" or "")
    if traced then
        trace.mark("queued", "tts queued", ("%d job(s) ahead, %d queued, engine %s"):format(at - 1 + (e.inflight and 1 or 0), depth, e.ready and "ready" or "loading"))
    end
    pump(e)
end

--- A new play, switch or stop: the look-ahead jobs (not waited for) are stale. Those not yet sent are dropped; the one on the
--- engine cannot be cancelled (`wtts --lines` answers in order and has no cancel), but nobody waits for it any more.
--- Their callers get `M.SUPERSEDED`.
function M.supersede()
    local e = engine
    if not e then
        return
    end
    local stale, keep = {}, {}
    for _, job in ipairs(e.pending) do
        table.insert(job.front and keep or stale, job)
    end
    e.pending = keep
    if e.inflight and not e.inflight.front then
        e.inflight.dead = true
        table.insert(stale, e.inflight)
    end
    if #stale > 0 then
        log("local tts: superseded %d look-ahead job(s)", #stale)
    end
    for _, job in ipairs(stale) do
        job.on_path(M.SUPERSEDED)
    end
end

--- Speech for `texts` as one bundle starting at chunk `first_idx`, like `voice.tts` but made locally; `on_done(err, bundle)`.
function M.tts(texts, first_idx, on_done, opts)
    local traced = opts and opts.trace
    local front = opts and (opts.front or opts.trace)
    local wavs, left, failed = {}, #texts, nil
    for i, text in ipairs(texts) do
        render(text, function(err, wav)
            failed = failed or err
            wavs[i] = wav
            left = left - 1
            if left > 0 then
                return
            end
            if failed then
                return on_done(failed)
            end
            local bytes, offsets, duration = M.join_wavs(wavs)
            on_done(nil, { texts = texts, offsetsMs = offsets, durationMs = duration, bytes = bytes, firstIdx = first_idx, arrived_ms = os.time() * 1000, id = "local" })
        end, traced, front)
    end
end

--- Start the engine now (when speech is local and it is not running), so the first clip does not wait for it to load.
function M.warm()
    if M.enabled() then
        start()
    end
end

--- Whether speech is made locally.
function M.enabled()
    return config.voice.local_tts ~= nil and #config.voice.local_tts > 0
end

--- Stop the engine (it is restarted on the next request).
function M.stop()
    if idle then idle:stop() end
    local e = engine
    engine = nil
    if e and e.proc then
        pcall(function() e.proc:kill(15) end)
        spawn({ "rm", "-rf", dir() }, {}, function() end)
    end
end

return M
