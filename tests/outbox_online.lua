-- 2026-12-15 (web scenario sendTheRelayNeverAnswersEndsFailedWithRetry, same bug here): every refresh the server answered told the voice core "the connection is back",
-- which turns a failed send back to sending at once, so it never stayed failed with its retry. Only a refresh after one that failed (or the first) says so.
vim.opt.rtp:prepend(".")
local api, conv = require("zulip.api"), require("zulip.conversation")
local flushes, get_fails = 0, false
conv.outbox_count = function() return 1 end
conv.outbox_flush = function() flushes = flushes + 1 end
conv.reload_changed = function() end
api.connect = function(_, cb) api.account = { user_id = 1 } cb(nil) end
api.request = function(_, path, _, cb)
    if path == "/messages" and get_fails then return cb("down") end
    cb(nil, path == "/messages" and { messages = {} } or { subscriptions = {} })
end
package.loaded["zulip.voice"] = setmetatable({ refresh_priorities = function() end, log = function() end }, { __index = function() return function() end end })
vim.notify = function() end
local sidebar = require("zulip.sidebar")
sidebar.buf = vim.api.nvim_create_buf(false, true)
local function refresh() sidebar.refreshing = false sidebar.refresh() vim.wait(50) end
refresh()
assert(flushes == 1, ("the first answer sends what waited: %d flushes"):format(flushes))
refresh() refresh()
assert(flushes == 1, ("a refresh with the connection up is not a reconnect: %d flushes"):format(flushes))
get_fails = true refresh() get_fails = false refresh()
assert(flushes == 2, ("the answer after a failed refresh is a reconnect: %d flushes"):format(flushes))
print("outbox_online ok")
