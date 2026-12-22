-- 2026-12-22: every recent-voice log got "recent voice: not kept (Audio request failed: HTTP 403)": Zulip lets the relay's bot fetch an upload only when a
-- message it can see links it in its rendered Markdown, and the log request carried the upload only as the bare `audio` path (not a link).
-- The request must carry `attachment = "[voice](<uri>)"` verbatim in its content: `nvim --headless -u NONE -l tests/recent_upload_link.lua`.
vim.opt.rtp:prepend(vim.fn.getcwd())
vim.env.XDG_STATE_HOME = vim.fn.tempname()
local api, events, recent = require("zulip.api"), require("zulip.events"), require("zulip.recent")
local URI = "/user_uploads/9/ab_cd/zulip_recent.tar"
local posted
api.connect = function(_, cb) api.account = { user_id = 1 } cb(nil) end
api.request = function(method, path, fields, cb)
    if path == "/get_stream_id" then return cb(nil, { stream_id = 7 }) end
    if path == "/user_uploads" then return cb(nil, { uri = URI }) end
    if method == "POST" and path == "/messages" then posted = fields return end
    cb(nil, { messages = {} })
end
events.start = function(on_events) on_events(nil) end
recent.decide = function() return 0 end
recent.segments = function() return { { start = 1797336020000 } } end
local tar = vim.fn.tempname()
vim.fn.writefile({ "x" }, tar)
recent.bundle = function(cb) cb(nil, tar, 1) end
vim.notify = function() end
require("zulip.voice").send_recent()
vim.wait(2000, function() return posted ~= nil end)
local ok = posted and posted.topic == "log" and posted.content:find("[voice](" .. URI .. ")", 1, true) ~= nil
local body = posted and vim.json.decode(posted.content)
ok = ok and body.audio == URI and body.attachment == "[voice](" .. URI .. ")"
if not ok then print("FAIL the log request links its upload " .. vim.inspect(posted)) os.exit(1) end
print("recent_upload_link ok")
os.exit(0)
