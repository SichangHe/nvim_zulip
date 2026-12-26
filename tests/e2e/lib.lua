--- End-to-end playtest world: the real plugin and the real voice core library in this Neovim, against a fake Zulip server over HTTP (`fake_zulip.py`)
--- and fake `wstt`, `wtts` and player processes (`fake/`). Nothing in the plugin is replaced: what the human would see and hear is read from
--- the buffers and from the one timeline file `$E2E_LOG` that the fakes append to (`zulip`: post, flags; `wtts`: spoken; `play`: play_start/end/cut; `wstt`; `plugin`: earcon).
local M = {}
local root = vim.fn.getcwd()
local dir = vim.fn.tempname()
vim.fn.mkdir(dir, "p")
vim.env.XDG_STATE_HOME = dir .. "/state"
do   -- the voice core library files (downloaded once, `tests/e2e/all.sh`) are copied, so a scenario that adds a newer one does not change what the next one finds
    local from, to = vim.fn.stdpath("data") .. "/zulip", dir .. "/data"
    vim.env.XDG_DATA_HOME = to
    if vim.uv.fs_stat(from) then
        vim.fn.mkdir(vim.fn.stdpath("data"), "p")
        vim.system({ "cp", "-r", from, vim.fn.stdpath("data") .. "/zulip" }):wait()
    end
end
vim.env.E2E_LOG, vim.env.E2E_MIC = dir .. "/timeline.jsonl", dir .. "/mic.txt"
vim.fn.writefile({}, vim.env.E2E_LOG)
vim.fn.writefile({}, vim.env.E2E_MIC)
vim.opt.rtp:prepend(root)

local failures = 0
--- A check; a failure is printed as a line starting with `FAIL`.
function M.ck(name, ok, info)
    if not ok then
        failures = failures + 1
        print(("FAIL %s%s"):format(name, info ~= nil and (": " .. (type(info) == "string" and info or vim.inspect(info))) or ""))
    end
end

local server, base
local function epoch_ms() local s, us = vim.uv.gettimeofday() return s * 1000 + us / 1000 end
local function ctl(op, body)
    local r = vim.system({ "curl", "-sS", "--max-time", "10", "-X", "POST", "-H", "Content-Type: application/json", "-d", vim.json.encode(body or {}), base .. "/api/v1/_ctl/" .. op }, { text = true }):wait()
    return vim.json.decode(r.stdout)
end

--- Waits (the editor keeps running) until `cond()` is truthy or `ms` passed; a timeout is a failure named `what`.
function M.wait(what, cond, ms)
    local ok = vim.wait(ms or 8000, cond, 10)
    if not ok then M.ck("wait: " .. what, false, "timed out") end
    return ok
end

--- Every timeline entry so far, each with `at` (ms since `M.start`).
function M.timeline()
    local out = {}
    for _, line in ipairs(vim.fn.readfile(vim.env.E2E_LOG)) do
        local e = vim.json.decode(line)
        e.at = e.t - M.t0
        out[#out + 1] = e
    end
    return out
end
--- The entries of source `src` and event `ev` (any when nil) that satisfy `pred`.
function M.events(src, ev, pred)
    return vim.tbl_filter(function(e) return (not src or e.src == src) and (not ev or e.ev == ev) and (not pred or pred(e)) end, M.timeline())
end
--- Texts spoken (given to the speech engine) since entry number `since` of the timeline.
function M.spoken(since) return vim.tbl_map(function(e) return e.text end, vim.list_slice(M.events("wtts", "spoken"), (since or 0) + 1)) end
--- Whether a line of the plugin's own log (what `:ZulipVoiceLog` sends) matches the Lua pattern `pat`.
function M.log_has(pat)
    return vim.iter(require("zulip.voice").log_lines()):any(function(l) return l:find(pat) ~= nil end)
end
--- Now, in the ms of the timeline.
function M.now() return vim.uv.now() - M.t0_uv end

--- Milliseconds that the fake speech takes per character of text.
M.MS_PER_CHAR = 20

--- Logs every tone the plugin plays (to the timeline), as a spy that calls through. Call again after a live reload: the new modules are not watched yet.
function M.watch_earcons()
    local voice = require("zulip.voice")
    local play_earcon = voice.play_earcon
    voice.play_earcon = function(kind, then_do)
        local f = io.open(vim.env.E2E_LOG, "a")
        f:write(vim.json.encode({ t = epoch_ms(), src = "plugin", ev = "earcon", kind = kind }), "\n")
        f:close()
        return play_earcon(kind, then_do)
    end
end

--- Starts the fake server and the plugin; `opts.seed(w)` runs before the plugin. Returns the world `w`.
function M.start(opts)
    opts = opts or {}
    vim.env.E2E_MS_PER_CHAR = tostring(opts.ms_per_char or M.MS_PER_CHAR)
    local port_file = dir .. "/port"
    server = vim.system({ "python3", root .. "/tests/e2e/fake_zulip.py", port_file, tostring(vim.fn.getpid()) }, { text = true })
    vim.wait(5000, function() return vim.uv.fs_stat(port_file) and #vim.fn.readfile(port_file) > 0 end, 10)
    base = "http://127.0.0.1:" .. vim.fn.readfile(port_file)[1]
    M.t0, M.t0_uv = epoch_ms(), vim.uv.now()
    local w = {}
    function w.post(topic, content, o)
        o = o or {}
        return ctl("post", { topic = topic, content = content, sender = o.sender, stream = o.stream, unread = o.unread, days_ago = o.days_ago }).id
    end
    --- The voice relay (the service behind the private channel) is `"up"`, `"refuse"` (connections dropped at once) or `"hang"` (never answers).
    function w.relay(mode) ctl("relay", { mode = mode }) end
    --- The whole server is out of reach (`up` false), or back.
    function w.net(up) ctl("net", { up = up }) end
    function w.reject(hold) ctl("reject", { hold = hold }) end
    function w.delete(id) ctl("delete", { id = id }) end
    function w.edit(id, content) ctl("edit", { id = id, content = content }) end
    function w.messages() return ctl("state").messages end
    --- What the human says into the microphone: `kind` is `partial` (the take so far), `kws` (a spotted word), `seg` (a committed segment) or `die` (the microphone is gone).
    function w.mic(kind, rest)
        local f = io.open(vim.env.E2E_MIC, "a")
        f:write(kind, rest and (" " .. rest) or "", "\n")
        f:close()
    end
    local take = ""
    --- The human says `words`: the take so far grows by them and the recognizer prints all of it (the real `wstt record` prints the whole take, not the last words).
    function w.say(words)
        take = vim.trim(take .. " " .. words)
        w.mic("partial", take)
    end
    --- A committed segment of the take, as the recognizer prints it a moment after the speech stopped.
    function w.commit(index, words) w.mic("seg", ("%d 0.0 %s"):format(index, words)) end
    --- Command mode, as the human speaks it: the command word spots first, then the transcript carries it and the command.
    function w.command(text)
        w.mic("kws", "TORNADO")
        vim.wait(250)
        w.say("tornado " .. text)
    end
    --- A dictated reply: the start word opens it, `text` and the end word end it. Returns once the send went out.
    function w.reply(text)
        w.mic("kws", "ATTENTION")
        M.wait("the reply opens", function() return require("zulip.handsfree").reply ~= nil end)
        vim.wait(300)
        w.say("attention " .. text .. " tomato")
        w.mic("kws", "TOMATO")
        vim.wait(500)
        w.commit(0, text .. " tomato")
    end
    --- The text shown in the buffer of the open conversation.
    function w.shown() return table.concat(vim.api.nvim_buf_get_lines(require("zulip.conversation").bufs[require("zulip.conversation").current.key], 0, -1, false), "\n") end
    vim.fn.writefile({ "[api]", "email=human@test", "key=fake-key", "site=" .. base }, dir .. "/zuliprc")
    if opts.seed then opts.seed(w) end
    local fake = root .. "/tests/e2e/fake"
    require("zulip").setup({
        zuliprc = dir .. "/zuliprc",
        update = { auto = false },
        refresh_ms = 300,
        -- the host's lid is not the world's: an M1 run with its lid closed (external display) skipped every urgent notice
        notify = { lid_cmd = { fake .. "/lid" } },
        voice = { autoplay = true, local_tts = { fake .. "/wtts" }, local_stt = { fake .. "/wstt" }, play_cmd = { fake .. "/play" }, long_silence_s = 6, empty_s = 8, via = {}, speed = 1.0 },
    })
    vim.notify = function() end
    M.watch_earcons()
    return w
end

--- Shows the list of conversations and opens the one of `topic` in the `AMH` channel, as the human does.
function M.open(topic)
    local sidebar = require("zulip.sidebar")
    sidebar.toggle()
    M.wait("conversations listed", function() return sidebar.rows and #sidebar.rows > 0 end)
    local row = vim.iter(sidebar.rows):find(function(r) return r.topic == topic end)
    M.ck("the thread " .. topic .. " is listed", row ~= nil, vim.tbl_map(function(r) return r.name end, sidebar.rows or {}))
    if row then require("zulip.conversation").open(row) end
    local conv = require("zulip.conversation")
    M.wait("conversation shown", function() local b = conv.bufs[row.key]; return b and conv.shown[b] end)
end

--- Switches hands-free voice control on in the open conversation, as the human does with its key.
function M.voice_on()
    local hf, conv = require("zulip.handsfree"), require("zulip.conversation")
    hf.toggle(conv.context())
    M.wait("voice control on", function() return hf.on end)
    M.wait("the microphone records", function() return #M.events("wstt", "record_start") > 0 end)
end

--- Ends the run: kills the fake server, prints the verdict and quits with its exit code.
function M.finish(name)
    -- Every child (player, recorder, speech engine, curl, the fake server) ends before Neovim does: a write still pending to a child's stdin at the exit is
    -- flushed by `os_exit` -> `loop_close` after Neovim gave SIGPIPE back its default action, and a run whose checks all passed exited 141 (SIGPIPE)
    -- ("mic_loss_and_recovery ok", exit 141). What runs is stopped first (a stopped engine is started again by a sound still asked for), then the children are ended.
    for _, stop in ipairs({ function() require("zulip.handsfree").shutdown() end, function() require("zulip.player").stop() end, function() require("zulip.voice").shutdown() end,
        function() require("zulip.events").stop_all() end, function() require("zulip.local_tts").stop() end, function() require("zulip.recent").shutdown() end }) do pcall(stop) end
    server:kill(15)
    local me = vim.fn.getpid()
    local function ended()
        local left = vim.api.nvim_get_proc_children(me)
        for _, pid in ipairs(left) do pcall(vim.uv.kill, pid, 15) end
        return #left == 0
    end
    if not vim.wait(5000, ended, 50) then
        M.ck("every child process ends at the end of the run", false, vim.tbl_map(function(pid) return vim.fn.system({ "ps", "-o", "pid,stat,command", "-p", tostring(pid) }) end, vim.api.nvim_get_proc_children(me)))
    end
    if failures > 0 then
        -- Neovim deletes its tempname() directory on exit, so the timeline is copied out to stay inspectable
        local kept = ("/tmp/e2e-%s-%d.jsonl"):format(name, vim.uv.os_getpid())
        vim.uv.fs_copyfile(vim.env.E2E_LOG, kept)
        pcall(vim.fn.writefile, vim.list_extend(vim.list_extend(vim.list_slice(M.log_before_reload or {}), M.log_before_reload and { "--- live reload ---" } or {}), require("zulip.voice").log_lines()), (kept:gsub("%.jsonl$", ".voice.log")))
        print(("FAILED %s: %d check(s); timeline kept in %s"):format(name, failures, kept))
        os.exit(1)
    end
    if vim.env.E2E_KEEP then   -- a passing run's timeline and voice log, to compare with a failing one
        local kept = ("/tmp/e2e-%s-%d-ok.jsonl"):format(name, vim.uv.os_getpid())
        vim.uv.fs_copyfile(vim.env.E2E_LOG, kept)
        pcall(vim.fn.writefile, require("zulip.voice").log_lines(), (kept:gsub("%.jsonl$", ".voice.log")))
    end
    print(name .. " ok")
    vim.fn.delete(dir, "rf")
    os.exit(0)
end

return M
