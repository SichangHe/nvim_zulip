--- The two lists (🧑 2026-12-25 "we should have two separate lists", "A thread should only be retired if we explicitly retire it"): `nvim --headless -u NONE -l tests/retired_threads.lua`.
vim.opt.rtp:prepend(vim.fn.getcwd())
local api, sidebar, voice, conv = require("zulip.api"), require("zulip.sidebar"), require("zulip.voice"), require("zulip.conversation")
local bad = false
local function ck(name, got, want)
    local ok = vim.deep_equal(got, want)
    bad = bad or not ok
    print((ok and "ok   " or "FAIL ") .. name .. (ok and "" or ": " .. vim.inspect(got)))
end
local topics = { { name = "today", max_id = 9 }, { name = "quiet for a month", max_id = 5 }, { name = "unread", max_id = 4 }, { name = "closed", max_id = 8 }, { name = "ancient", max_id = 3 } }
api.connect = function(_, on_done) api.account = { user_id = 1, site = "https://x" }; on_done() end
api.request = function(method, path, _, on_done)
    if path == "/users/me/subscriptions" then return on_done(nil, { subscriptions = { { name = "AMH", stream_id = 5 } } }) end
    if path == "/users/me/5/topics" then return on_done(nil, { topics = vim.deepcopy(topics) }) end
    if path == "/messages" and method == "GET" then
        return on_done(nil, { messages = { { type = "stream", stream_id = 5, display_recipient = "AMH", subject = "unread", id = 4, flags = {}, sender_id = 2, sender_full_name = "a", content = "x", timestamp = 1 } } })
    end
    on_done(nil, {})
end
voice.refresh_priorities = function() end
voice.closed = { closed = true, ancient = true, unread = true }
sidebar.buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_win_set_buf(0, sidebar.buf)
sidebar.refresh()
local function lines() return vim.tbl_map(function(l) return vim.trim(l:gsub("AMH > ", "")) end, vim.api.nvim_buf_get_lines(sidebar.buf, 0, -1, false)) end
ck("the open ones, however quiet, and the unread one, then the count of the others", lines(), { "1 unread", "today", "quiet for a month", "2 retired (o)" })
ck("the last line is no conversation", sidebar.row_at(4), nil)
sidebar.toggle_retired()
ck("all of them", lines(), { "1 unread", "today", "quiet for a month", "closed", "ancient" })
ck("each line opens its own", sidebar.row_at(5).topic, "ancient")
sidebar.toggle_retired()
conv.current = { key = "5/ancient" }
sidebar.render(sidebar.rows)
ck("the one shown stays listed", vim.list_contains(lines(), "ancient"), true)
if bad then os.exit(1) end
print("retired threads ok")
