-- Live reload after a self-update, offline: `nvim --headless -u NONE -l tests/reload.lua`.
-- The "new code" is a copy of the plugin on the runtime path with a marker in `compose`; the failing one has a module that raises.
-- Stubs the Zulip API (a preload, so it survives the unload) and uses the fake wstt for the hands-free listener.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.env.WSTT_FAKE_SCRIPT = vim.fn.tempname()
vim.fn.writefile({}, vim.env.WSTT_FAKE_SCRIPT)
local root = vim.fn.getcwd()
vim.opt.rtp:prepend(root)
vim.notify = function() end
local fails = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then fails = fails + 1 print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want))) end
end
local queue = {}
package.preload["zulip.api"] = function()
    return { connect = function() end, request = function(method, path, params, cb)
        if path == "/messages" and method == "GET" then
            local msgs = {}
            for i = 1, 20 do msgs[i] = { id = i, sender_full_name = "P", timestamp = 0, content = "a\nb\nc", flags = { "read" } } end
            queue[#queue + 1] = function() cb(nil, { messages = msgs }) end
        else cb(nil, {}) end
    end }
end
local function flush() vim.wait(50) while #queue > 0 do table.remove(queue, 1)() end end
local function active_timers()
    local audio = package.loaded["zulip.audio"]   -- a sound playing holds a timer of its own until it ends
    if audio then vim.wait(3000, function() return audio.current() == nil end, 20) end
    local n = 0
    vim.uv.walk(function(h) if vim.uv.handle_get_type(h) == "timer" and h:is_active() then n = n + 1 end end)
    return n
end
local function n_autocmds() return #vim.api.nvim_get_autocmds({ event = "VimLeavePre" }) end
--- A copy of the plugin on the runtime path whose file `name` is changed by `edit`.
local function version(name, edit)
    local dir = vim.fn.tempname()
    vim.fn.mkdir(dir .. "/lua", "p")
    vim.system({ "cp", "-r", root .. "/lua/zulip", dir .. "/lua/zulip" }):wait()
    local path = dir .. "/lua/zulip/" .. name
    vim.fn.writefile(vim.split(edit(table.concat(vim.fn.readfile(path), "\n")), "\n"), path)
    vim.opt.rtp:prepend(dir)
end
local function press_enter() vim.api.nvim_feedkeys(vim.keycode("<CR>"), "x", false) end

require("zulip").setup({ zuliprc = "/nonexistent", voice = { local_stt = { root .. "/tests/fake/wstt" }, local_tts = {}, follow = false, autoplay = false } })
vim.o.columns = 200
local conv, sidebar, handsfree = require("zulip.conversation"), require("zulip.sidebar"), require("zulip.handsfree")
local A, B = { key = "1/t", name = "c > 1", stream_id = 1, topic = "t" }, { key = "2/t", name = "c > 2", stream_id = 2, topic = "t" }
conv.open(B) flush()
vim.cmd("vsplit")
conv.open(A) flush()
local win_a = vim.api.nvim_get_current_win()
vim.api.nvim_win_set_cursor(win_a, { 7, 0 })
sidebar.toggle()
vim.api.nvim_set_current_win(win_a)
handsfree.toggle(conv.ctxs[A.key])
vim.wait(5000, function() return handsfree.on end)
check("setup: hands-free on", handsfree.on, true)
local timers, autocmds = active_timers(), n_autocmds()
check("setup: timers of each kind (update, listener, its 3 s, pulse, watchdog)", timers, 5)

local function mark_compose(s)
    local marked, n = s:gsub("function M%.compose%b()\n", "%0    vim.g.zulip_version = 2\n")
    assert(n == 1, "expected one compose definition")
    return marked
end
version("conversation.lua", mark_compose)
local old_conv = conv
local login = { site = "https://z", email = "e", key = "k", user_id = 1 }
require("zulip.api").account = login   -- 2026-11-30: a fresh api module had no account, and reopened windows' requests failed at api.lua:31
local function layout()
    local sizes = {}
    for _, w in ipairs(vim.api.nvim_list_wins()) do
        if vim.api.nvim_win_get_config(w).relative == "" then
            local name = vim.bo[vim.api.nvim_win_get_buf(w)].filetype == "zulip" and "sidebar" or vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w)):match("^zulip://(%S+)") or "?"
            sizes[name] = { vim.api.nvim_win_get_width(w), vim.api.nvim_win_get_height(w) }
        end
    end
    return sizes
end
for _, w in ipairs(vim.api.nvim_list_wins()) do
    if w == win_a then vim.api.nvim_win_set_width(w, 47) end
end
local layout_before = layout()
check("setup: the sidebar has its configured width", layout_before.sidebar and layout_before.sidebar[1], require("zulip.config").sidebar_width)
local old_pid = require("zulip.voice").listener.recorder.proc.pid
check("setup: the old wstt runs", vim.uv.kill(old_pid, 0), 0)
local status, err = require("zulip.reload").now()
check("the running wstt is left alone by the reload", vim.uv.kill(old_pid, 0), 0)
check("login kept across the reload", require("zulip.api").account, login)
check("reload status", { status, err }, { "ok", nil })
conv = require("zulip.conversation")
check("modules are the new ones", conv ~= old_conv, true)
flush()
vim.wait(5000, function() return require("zulip.handsfree").on end)
check("no duplicate timers", active_timers(), timers)
check("no duplicate autocmds", n_autocmds(), autocmds)
check("hands-free restored", require("zulip.handsfree").on, true)
-- voice control's stream belongs to the new modules: the new wstt's output reaches the new listener's callbacks
local nv = require("zulip.voice")
vim.wait(3000, function() return nv.listener ~= nil end, 20)
check("the new listener owns the same process", nv.listener and nv.listener.recorder.pid, old_pid)
-- what the process writes reaches the handlers the stream reads at call time: they are the new modules'
nv.listener.recorder.handlers.on_partial("Hello after the reload")
local function heard(text)   -- the core logs each partial it takes
    for _, l in ipairs(nv.log_lines()) do if l:find('partial "' .. text .. '"', 1, true) then return true end end
    return false
end
check("the new modules heard the running wstt", heard("Hello after the reload"), true)
-- a stream that gives no output is restarted once
nv.STREAM_DEAD_MS = 600
local first_listener = nv.listener
-- 🧑 2026-12-21 "cutting me off again": the restarted stream's ids go on after the last one the core saw (stubbed: 42), never from 1 again
local hf = require("zulip.handsfree")
local real_next = hf.next_utt
hf.next_utt = function() return 42 end
first_listener.last_output_ms = vim.uv.now() - 5000
vim.fn.writefile({ "Hello after the restart" }, vim.env.WSTT_FAKE_SCRIPT)
vim.wait(5000, function() return nv.listener and nv.listener ~= first_listener end, 50)
check("silent stream restarted", nv.listener ~= nil and nv.listener ~= first_listener, true)
vim.wait(5000, function() return heard("Hello after the restart") end, 20)
check("the restarted stream delivers partials", heard("Hello after the restart"), true)
check("the restarted stream numbers on from the last id seen", require("zulip.stream").id(nv.listener.tracker) >= 42, true)
hf.next_utt = real_next
vim.fn.writefile({}, vim.env.WSTT_FAKE_SCRIPT)
-- still deaf after the restart: `wstt quit` runs once, then the stream starts again
nv.STREAM_DEAD_MS = 600
nv.restarted_stream, nv.quit_tried = true, false
local deaf = nv.listener
deaf.last_output_ms = vim.uv.now() - 5000
vim.wait(5000, function() return nv.listener and nv.listener ~= deaf end, 50)
local quit_logged = false
for _, l in ipairs(nv.log_lines()) do if l:find("wstt quit exited", 1, true) then quit_logged = true end end
check("a still-silent stream runs wstt quit and restarts", quit_logged and nv.listener ~= nil and nv.listener ~= deaf, true)
nv.STREAM_DEAD_MS = 10000
-- a keyword and no transcript after it (the stream hears but delivers nothing) is a dead stream too
local kws_deaf = nv.listener
kws_deaf.recorder.handlers.on_kws("TORNADO", 1)
nv.KWS_DEAF_MS = 200
vim.wait(5000, function() return nv.listener and nv.listener ~= kws_deaf end, 50)
check("a keyword with no partial restarts the stream", nv.listener ~= nil and nv.listener ~= kws_deaf, true)
nv.KWS_DEAF_MS = 8000
check("hands-free ctx is the current conversation's", require("zulip.handsfree").ctx, conv.ctxs[A.key])
check("current conversation", conv.current.key, A.key)
check("previous conversation", conv.previous and conv.previous.key, B.key)
check("window shows the current conversation", vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win_a)):match("^zulip://1/t") ~= nil, true)
check("cursor restored", vim.api.nvim_win_get_cursor(win_a)[1], 7)
check("other window kept its conversation", #vim.tbl_filter(function(w) return vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w)):match("^zulip://2/t") end, vim.api.nvim_list_wins()), 1)
check("sidebar reopened", #vim.tbl_filter(function(w) return vim.bo[vim.api.nvim_win_get_buf(w)].filetype == "zulip" end, vim.api.nvim_list_wins()), 1)
check("window sizes kept, the sidebar at its configured width", layout(), layout_before)
check("follow and autoplay kept", { require("zulip.config").voice.follow, require("zulip.config").voice.autoplay }, { false, false })
vim.api.nvim_set_current_win(win_a)
vim.g.zulip_version = nil
press_enter()
check("keymap calls the new code", vim.g.zulip_version, 2)

-- 🧑 2026-12-02 "reload at any time": unsent compose text, a reading and an open session no longer make the reload wait; they come back.
local compose = conv.composes[A.key]
vim.api.nvim_buf_set_lines(compose, 0, -1, false, { "draft" })
local player = require("zulip.player")
local hf = require("zulip.handsfree")
require("zulip.nav").messages(A.key, conv.shown[conv.bufs[A.key]])
require("zulip.nav").event(A.key, "S 1 0")   -- the core's position: reading message 1 (carried across the reload by `nav.dump`)
player.run = { buf = conv.bufs[A.key], key = A.key, state = "playing", items = {}, i = 1, idx = 0, gen = 0 }   -- a reading under way
hf.kws("TORNADO", { id = 0 }, 0)   -- command mode open (in the core)
player.run.held, player.run.holders = false, nil   -- the command session holds the reading; the reload snapshot counts a reading that is not held
version("conversation.lua", function(s) return mark_compose(s) .. "\n-- v3" end)
do   -- no sounds (and so no timers of theirs) in this step: the same copy, voice.lua with earcon and say silenced
    local path = vim.opt.rtp:get()[1] .. "/lua/zulip/voice.lua"
    local text = table.concat(vim.fn.readfile(path), "\n"):gsub("function M.earcon%(kind%)\n", "%0    if true then return end\n"):gsub("function M.say%(text, then_do%)\n", "%0    if true then return end\n")
    vim.fn.writefile(vim.split(text, "\n"), path)
    local ppath = vim.opt.rtp:get()[1] .. "/lua/zulip/player.lua"   -- `read` only notes that the reading was resumed (a real one starts speech and its timers)
    local ptext = table.concat(vim.fn.readfile(ppath), "\n"):gsub("function M.read%(buf, key, messages, idx, mark, started%)\n", "%0    vim.g.zulip_resumed = { key, idx }\n    if true then return end\n")
    vim.fn.writefile(vim.split(ptext, "\n"), ppath)
end
local status2 = require("zulip.reload").now()
check("reload with a reading, a session and unsent text goes ahead", status2, "ok")
conv = require("zulip.conversation")
flush()
vim.wait(5000, function() return require("zulip.handsfree").on end)
check("unsent compose text is back", conv.composes[A.key] and vim.api.nvim_buf_get_lines(conv.composes[A.key], 0, -1, false), { "draft" })
local hf2 = require("zulip.handsfree")
vim.wait(5000, function() return hf2.in_command() end, 50)
check("the command session is open again", hf2.in_command(), true)
vim.api.nvim_buf_set_lines(conv.composes[A.key], 0, -1, false, {})
if require("zulip.player").run then require("zulip.player").stop() end
vim.wait(300)

version("sidebar.lua", function(s) return "error('boom')\n" .. s end)
local before_fail = require("zulip.conversation")
local fstatus, ferr = require("zulip.reload").now()
check("failed reload says so", { fstatus, tostring(ferr):find("boom", 1, true) ~= nil }, { "failed", true })
flush()
vim.wait(5000, function() return require("zulip.handsfree").on end)
check("old modules are back", require("zulip.conversation"), before_fail)
vim.wait(6000, function() return active_timers() == timers end, 200)   -- the discarded copy's sound in flight runs out
check("failure: no duplicate timers", active_timers(), timers)
check("failure: no duplicate autocmds", n_autocmds(), autocmds)
check("failure: hands-free still on", require("zulip.handsfree").on, true)
check("failure: current conversation", require("zulip.conversation").current.key, A.key)
vim.api.nvim_set_current_win(win_a)
vim.g.zulip_version = nil
press_enter()
check("failure: plugin still works (keymap)", vim.g.zulip_version, 2)

print(fails == 0 and "reload ok" or ("reload: " .. fails .. " failure(s)"))
vim.cmd(fails == 0 and "qa!" or "cq!")
