-- 🧑 2026-12-12 "[Neovim] would play the loading sound when switching threads even when voice control is off": fetching a thread on a switch is not loading audio
-- (nothing may be read). A switch whose fetch is slow shows "loading…" but plays no waiting sound and tells the core nothing is loading (no tag 27), with voice control off,
-- with autoplay off and with autoplay on. `ZULIP_VOICE_CORE_LIB=... nvim --headless -u NONE -l tests/switch_no_loading_sound.lua`
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local bin = vim.fn.tempname()
vim.fn.mkdir(bin, "p")
local msgs = {}
for i = 1, 5 do msgs[i] = { id = i, sender_id = 2, sender_full_name = "P", timestamp = 0, content = "m " .. i, flags = { "read" }, type = "stream", stream_id = 1, subject = "t" } end
vim.fn.writefile({ vim.json.encode({ result = "success", messages = msgs, subscriptions = {}, queue_id = "q", last_event_id = 0, events = {} }) }, bin .. "/reply.json")
vim.fn.writefile({ "#!/bin/sh", "cat >/dev/null", "sleep 0.8", "cat " .. bin .. "/reply.json" }, bin .. "/curl")
vim.fn.system({ "chmod", "+x", bin .. "/curl" })
vim.env.PATH = bin .. ":" .. vim.env.PATH
local config = require("zulip.config")
local api, conv, voice, hf = require("zulip.api"), require("zulip.conversation"), require("zulip.voice"), require("zulip.handsfree")
api.no_count_log = true
api.account = { user_id = 1, email = "a@b", key = "k", site = "https://x.y" }
config.mark_read = false
require("zulip.sidebar").start_events = function() end
vim.notify = function() end
voice.say, voice.play_earcon = function(_, f) if f then f(true) end end, function(_, f) if f then f() end end
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then
        failures = failures + 1
        print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want)))
    end
end
check("conversation has no wait sound threshold", conv.WAIT_SOUND_MS, nil)
local sounds, loading_reports = 0, 0
voice.play_loading = function(done) sounds = sounds + 1; if done then done() end end
local real_step = hf.step
hf.step = function(tag, ...) if tag == 27 then loading_reports = loading_reports + 1 end return real_step(tag, ...) end
check("voice control is off", hf.on, false)

for i, autoplay in ipairs({ false, true }) do
    config.voice.autoplay = autoplay
    local A = { key = i .. "/t", name = "c > t" .. i, stream_id = 1, topic = "t" .. i, newest_id = 5, n_unread = 0 }
    conv.convs[A.key] = A
    conv.open(A)
    local buf = conv.bufs[A.key]
    local what = "autoplay " .. (autoplay and "on" or "off")
    check(what .. ": the visual placeholder stays", vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1], "loading…")
    check(what .. ": the fetch answers", vim.wait(5000, function() return conv.shown[buf] ~= nil end, 10), true)
    vim.wait(300, function() return false end, 10)
    check(what .. ": no loading sound while the slow fetch waited", sounds, 0)
    check(what .. ": nothing reported loading to the core", loading_reports, 0)
end
require("zulip.player").stop()
if failures > 0 then print("FAILED " .. failures); os.exit(1) end
print("switch no loading sound ok")
os.exit(0)
