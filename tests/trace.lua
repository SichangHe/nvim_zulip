-- play-start trace: `nvim --headless -u NONE -l tests/trace.lua`
vim.opt.rtp:prepend(vim.fn.getcwd())
local trace, voice = require("zulip.trace"), require("zulip.voice")
local failures = 0
local function check(name, ok, detail)
    if not ok then failures = failures + 1; print(("FAIL %s %s"):format(name, detail or "")) end
end
trace.begin("test")
trace.mark("queued", "tts queued", "queue depth 2 ahead")
trace.mark("started", "tts started")
trace.mark("finished", "tts finished")
trace.mark("first_audio", "first audio (approximate)")
trace.finish()
local lines = vim.tbl_filter(function(l) return l:find("play-start", 1, true) end, voice.log_lines())
check("one line per step plus summary", #lines == 6, vim.inspect(lines))
check("summary", lines[#lines] and lines[#lines]:match("play%-start: total %d+ ms %(.*queue %d+.*tts %d+") ~= nil, lines[#lines])
check("finished play is inactive", not trace.active())
print(failures == 0 and "trace ok" or ("%d failures"):format(failures))
os.exit(failures == 0 and 0 or 1)
