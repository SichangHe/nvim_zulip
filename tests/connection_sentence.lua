-- 🧑 2026-12-12 "lost connection when no message is playing gives the same sound [as loading]. That's confusing.": the connection to Zulip is a fact the plugin reports (tag 28);
-- the core says "Connection lost." once, then silence (no waiting sound while offline, even when audio loads), and "Reconnected." when it is live again.
-- Part 1 drives `handsfree.conn`; part 2 the `main` event queue against a fake curl that fails, then answers.
-- `ZULIP_VOICE_CORE_LIB=... nvim --headless -u NONE -l tests/connection_sentence.lua`
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local bin = vim.fn.tempname()
vim.fn.mkdir(bin, "p")
vim.fn.writefile({ vim.json.encode({ result = "success", queue_id = "q", last_event_id = 0, events = {}, event_queue_longpoll_timeout_seconds = 1 }) }, bin .. "/reply.json")
vim.fn.writefile({ "#!/bin/sh", "cat >/dev/null", "[ -f " .. bin .. "/down ] && exit 7", "sleep 0.2", "cat " .. bin .. "/reply.json" }, bin .. "/curl")
vim.fn.system({ "chmod", "+x", bin .. "/curl" })
vim.env.PATH = bin .. ":" .. vim.env.PATH
local voice, hf, api, events = require("zulip.voice"), require("zulip.handsfree"), require("zulip.api"), require("zulip.events")
api.no_count_log = true
vim.notify = function() end
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then
        failures = failures + 1
        print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want)))
    end
end
local said, waiting = {}, 0
voice.say = function(text, then_do) said[#said + 1] = text; vim.schedule(function() then_do(true) end) end
voice.play_earcon = function(_, then_do) if then_do then vim.schedule(then_do) end end
voice.play_loading = function(done) waiting = waiting + 1; require("zulip.audio").play({ max_ms = 100000 }, function(fin) return function() fin(); done() end end) end
local function settle(ms) vim.wait(ms or 100, function() return false end, 10) end

-- 1. the core's rule, through handsfree.conn
hf.conn(2); settle()
check("offline: Connection lost. said once", said, { "Connection lost." })
hf.conn(1); hf.conn(2); settle()
check("still offline / retrying: nothing more", said, { "Connection lost." })
hf.loading(true); settle(400)
check("offline: no waiting sound while audio loads", waiting, 0)
hf.loading(false)
hf.conn(0); settle()
check("live: Reconnected.", said, { "Connection lost.", "Reconnected." })
hf.conn(0); settle()
check("live again: nothing more", #said, 2)

-- 2. the main event queue reports it: two failures in a row are offline, an answer is live
said = {}
local states = {}
local real_conn = hf.conn
hf.conn = function(s) states[#states + 1] = s; return real_conn(s) end
api.account = { user_id = 1, email = "a@b", key = "k", site = "https://x.y" }
vim.fn.writefile({}, bin .. "/down")
events.start(function() end, { name = "main" })
check("down: offline reported", vim.wait(15000, function() return vim.tbl_contains(states, 2) end, 20), true)
check("down: retrying, then offline", { states[1], states[2] }, { 1, 2 })
settle(200)
check("down: Connection lost. said once", said, { "Connection lost." })
vim.fn.delete(bin .. "/down")
check("up: live reported", vim.wait(30000, function() return states[#states] == 0 end, 20), true)
settle(200)
check("up: Reconnected.", said, { "Connection lost.", "Reconnected." })
check("the connection state is the events' main queue", events.conn_state, 0)
events.stop_all()
if failures > 0 then print("FAILED " .. failures); os.exit(1) end
print("connection sentence ok")
os.exit(0)
