-- Recent voice (`recent.lua`): segments recorded while the microphone is open, the oldest deleted as the core says (`rc_add`), the tar for a log
-- with `timeline.txt` (log lines against the segments), and the core's upload rule: `nvim --headless -u NONE -l tests/recent_voice.lua`.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local failures = 0
local function ck(name, ok, info) if not ok then failures = failures + 1 print(("FAIL %s %s"):format(name, vim.inspect(info))) end end
local config, recent, voice = require("zulip.config"), require("zulip.recent"), require("zulip.voice")
local core_lib = require("zulip.core").lib()
if not pcall(function() return core_lib.rc_new end) then print("recent_voice skipped: this voice core library has no rc_* (released before recent voice)") os.exit(0) end
ck("segment names are UTC HHMMSS.mmmZ", recent.seg_name(1797336020005) == os.date("!%H%M%S", 1797336020) .. ".005Z", recent.seg_name(1797336020005))
recent.SEGMENT_S, recent.max_bytes = 1, 1   -- every new segment pushes the older out (the hard cap is twice the budget)
ck("off: nothing to upload", recent.decide() == 1, recent.decide())
config.voice.recent = true
ck("on, nothing recorded", recent.decide() == 2, recent.decide())
config.voice.recent_input = { "-re", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=16000" }
recent.mic_open = function() return true end
recent.tick()
vim.wait(4500, function() return false end)
voice.log("heard: marker")
local t_marker = recent.now_ms()
vim.wait(1500, function() recent.tick() return false end)
local files = vim.tbl_filter(function(n) return n:match("^%d.*%.m4a$") end, vim.fn.readdir(recent.dir()))
ck("only the newest segment stays on disk", #files == 1 and #recent.segments() == 1, files)
ck("segment file is the kept one", files[1] == (recent.segments()[1] or {}).name, { files, recent.segments() })
recent.max_bytes = nil
local done
recent.bundle(function(err, tar, n) done = { err = err, tar = tar, n = n } end)
vim.wait(5000, function() return done ~= nil end)
ck("bundle made", done and not done.err and done.n >= 1, done)
if done and done.tar then
    local names = vim.split(vim.trim(vim.system({ "tar", "-tf", done.tar }, { text = true }):wait().stdout), "\n")
    ck("tar has segments and the timeline", vim.tbl_contains(names, "timeline.txt") and #names == done.n + 1, names)
    local tl = table.concat(vim.fn.readfile(vim.fs.joinpath(recent.dir(), "timeline.txt")), "\n")
    local seg = recent.segments()[1]
    ck("timeline starts at the oldest kept segment", not tl:find("heard: marker", 1, true) or t_marker >= seg.start, tl)
    ck("timeline lines point into a segment", tl == "" or tl:match("^%d%d%d%d%d%d%.%d%d%dZ%.m4a %+0:%d") ~= nil or tl:match("^%(") ~= nil, tl)
end
ck("on and recorded: upload", recent.decide() == 0, recent.decide())
config.voice.recent_metered = true
ck("metered: no upload", recent.decide() == 3, recent.decide())
config.voice.recent = false
recent.mic_open = function() return false end
recent.tick()
vim.wait(2000, function() recent.tick() return #recent.segments() == 0 end)
ck("turned off: deleted", #recent.segments() == 0 and #vim.tbl_filter(function(n) return n:match("%.m4a$") end, vim.fn.readdir(recent.dir())) == 0, recent.segments())
ck("no segments: empty timeline", #recent.timeline({ { t = 1, text = "x" } }) == 0)
if failures > 0 then print("FAILED " .. failures) os.exit(1) end
print("recent_voice ok")
os.exit(0)
