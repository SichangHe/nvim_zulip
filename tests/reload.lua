vim.g.zulip_handsfree_legacy = true   -- these tests drive the old implementation (`handsfree_legacy`, the fallback for a voice core without `vs_new`); `tests/core_voice.lua` covers the shell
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
check("setup: timers of each kind (update, listener, its 3 s, pulse)", timers, 4)

version("conversation.lua", function(s) return (s:gsub("function M.compose%(conversation, quoted%)\n", "%0    vim.g.zulip_version = 2\n")) end)
local old_conv = conv
local login = { site = "https://z", email = "e", key = "k", user_id = 1 }
require("zulip.api").account = login   -- 2026-11-30: a fresh api module had no account, and reopened windows' requests failed at api.lua:31
local status, err = require("zulip.reload").now()
check("login kept across the reload", require("zulip.api").account, login)
check("reload status", { status, err }, { "ok", nil })
conv = require("zulip.conversation")
check("modules are the new ones", conv ~= old_conv, true)
flush()
vim.wait(5000, function() return require("zulip.handsfree").on end)
check("no duplicate timers", active_timers(), timers)
check("no duplicate autocmds", n_autocmds(), autocmds)
check("hands-free restored", require("zulip.handsfree").on, true)
check("hands-free ctx is the current conversation's", require("zulip.handsfree").ctx, conv.ctxs[A.key])
check("current conversation", conv.current.key, A.key)
check("previous conversation", conv.previous and conv.previous.key, B.key)
check("window shows the current conversation", vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(win_a)):match("^zulip://1/t") ~= nil, true)
check("cursor restored", vim.api.nvim_win_get_cursor(win_a)[1], 7)
check("other window kept its conversation", #vim.tbl_filter(function(w) return vim.api.nvim_buf_get_name(vim.api.nvim_win_get_buf(w)):match("^zulip://2/t") end, vim.api.nvim_list_wins()), 1)
check("sidebar reopened", #vim.tbl_filter(function(w) return vim.bo[vim.api.nvim_win_get_buf(w)].filetype == "zulip" end, vim.api.nvim_list_wins()), 1)
check("follow and autoplay kept", { require("zulip.config").voice.follow, require("zulip.config").voice.autoplay }, { false, false })
vim.api.nvim_set_current_win(win_a)
vim.g.zulip_version = nil
press_enter()
check("keymap calls the new code", vim.g.zulip_version, 2)

local compose = conv.composes[A.key]
vim.api.nvim_buf_set_lines(compose, 0, -1, false, { "draft" })
check("unsent compose text waits", { require("zulip.reload").now() }, { "busy", "unsent compose text" })
vim.api.nvim_buf_set_lines(compose, 0, -1, false, {})

version("sidebar.lua", function(s) return "error('boom')\n" .. s end)
local before_fail = require("zulip.conversation")
local fstatus, ferr = require("zulip.reload").now()
check("failed reload says so", { fstatus, tostring(ferr):find("boom", 1, true) ~= nil }, { "failed", true })
flush()
vim.wait(5000, function() return require("zulip.handsfree").on end)
check("old modules are back", require("zulip.conversation"), before_fail)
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
