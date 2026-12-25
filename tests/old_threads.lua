--- The two lists (🧑 2026-12-25 "some old sessions are not retired. I think, we should have two separate lists"): `nvim --headless -u NONE -l tests/old_threads.lua`.
--- Needs a voice core with `vs_retire`; without it nothing is old, which is checked instead.
vim.opt.rtp:prepend(vim.fn.getcwd())
local api, sidebar, voice, conv = require("zulip.api"), require("zulip.sidebar"), require("zulip.voice"), require("zulip.conversation")
local bad = false
local function ck(name, got, want)
    local ok = vim.deep_equal(got, want)
    bad = bad or not ok
    print((ok and "ok   " or "FAIL ") .. name .. (ok and "" or ": " .. vim.inspect(got)))
end
local day = 86400
local age = { [9] = 0, [8] = 1, [5] = 4, [4] = 5, [3] = 30 }
local topics = { { name = "today", max_id = 9 }, { name = "yesterday", max_id = 8 }, { name = "quiet", max_id = 5 }, { name = "unread", max_id = 4 }, { name = "ancient", max_id = 3 } }
local asked = 0
api.connect = function(_, on_done) api.account = { user_id = 1 }; on_done() end
api.request = function(method, path, params, on_done)
    if path == "/users/me/subscriptions" then return on_done(nil, { subscriptions = { { name = "AMH", stream_id = 5 } } }) end
    if path == "/users/me/5/topics" then return on_done(nil, { topics = vim.deepcopy(topics) }) end
    if path == "/messages" and method == "GET" then
        if type(params.anchor) == "number" then
            asked = asked + 1
            return on_done(nil, { messages = { { id = params.anchor, timestamp = os.time() - age[params.anchor] * day } } })
        end
        return on_done(nil, { messages = { { type = "stream", stream_id = 5, display_recipient = "AMH", subject = "unread", id = 4, flags = {}, sender_id = 2, sender_full_name = "a", content = "x", timestamp = 1 } } })
    end
    on_done(nil, {})
end
voice.refresh_priorities = function() end
sidebar.buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_win_set_buf(0, sidebar.buf)
sidebar.refresh()
local function lines() return vim.tbl_map(function(l) return vim.trim(l:gsub("AMH > ", "")) end, vim.api.nvim_buf_get_lines(sidebar.buf, 0, -1, false)) end
if not pcall(function() return require("zulip.core").lib().vs_retire end) then
    ck("an older core: every conversation is listed", #lines(), 5)
    os.exit(bad and 1 or 0)
end
ck("the recent ones and the unread one, then the count of the others", lines(), { "1 unread", "today", "yesterday", "2 older (o)" })
ck("few questions", asked <= 3, true)
ck("the last line is no conversation", sidebar.row_at(4), nil)
sidebar.toggle_old()
ck("all of them", lines(), { "1 unread", "today", "yesterday", "quiet", "ancient" })
ck("each line opens its own", sidebar.row_at(5).topic, "ancient")
sidebar.toggle_old()
conv.current = { key = "5/ancient" }
sidebar.render(sidebar.rows)
ck("the one shown stays listed", vim.list_contains(lines(), "ancient"), true)
if bad then os.exit(1) end
print("old threads ok")
