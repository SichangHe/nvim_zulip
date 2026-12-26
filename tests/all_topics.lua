--- Agents without recent messages: `nvim --headless -u NONE -l tests/all_topics.lua`. Their topics are listed, and `gf`, `[switch: ]` and `:ZulipSwitch` find one opened a moment ago.
vim.opt.rtp:prepend(vim.fn.getcwd())
local api, sidebar, conv, voice = require("zulip.api"), require("zulip.sidebar"), require("zulip.conversation"), require("zulip.voice")
local bad = false
local function ck(name, got, want)
    local ok = vim.deep_equal(got, want)
    bad = bad or not ok
    print((ok and "ok   " or "FAIL ") .. name .. (ok and "" or ": " .. vim.inspect(got)))
end
local topics, asked = { { name = "recent", max_id = 9 }, { name = "quiet", max_id = 3 }, { name = "done", max_id = 2 } }, 0
api.connect = function(_, on_done) api.account = { user_id = 1, site = "https://x" }; on_done() end
api.request = function(method, path, _, on_done)
    if path == "/users/me/subscriptions" then
        return on_done(nil, { subscriptions = { { name = "AMH", stream_id = 5 } } })
    elseif path == "/users/me/5/topics" then
        asked = asked + 1
        return on_done(nil, { topics = vim.deepcopy(topics) })
    elseif path == "/messages" and method == "GET" then
        return on_done(nil, { messages = { { type = "stream", stream_id = 5, display_recipient = "AMH", subject = "recent", id = 9, flags = { "read" }, sender_id = 2, sender_full_name = "a", content = "x", timestamp = 1 } } })
    end
    on_done(nil, {})
end
voice.refresh_priorities = function() end
voice.closed = { done = true }
local opened = {}
conv.open = function(c) opened[#opened + 1] = c.topic end
local warned = {}
vim.notify = function(text) warned[#warned + 1] = text end
sidebar.buf = vim.api.nvim_create_buf(false, true)
sidebar.refresh()
ck("quiet agents are listed after the recent ones, closed ones are retired: last, and left out of the list", vim.tbl_map(function(c) return c.topic end, sidebar.rows), { "recent", "quiet", "done" })
ck("only the closed one is retired", vim.tbl_map(sidebar.is_retired, sidebar.rows), { false, false, true })
sidebar.refresh()
ck("the topics are not fetched at every refresh", asked, 1)

local function gf(word)
    vim.cmd("enew!")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { word })
    opened = {}
    conv.goto_tag()
    return opened
end
ck("gf on a quiet agent", gf("[quiet]"), { "quiet" })
table.insert(topics, 1, { name = "brand_new", max_id = 10 })
ck("gf on an agent opened a moment ago", gf("`brand_new.md`"), { "brand_new" })
ck("nothing warned so far", warned, {})
ck("gf on an unknown name opens nothing", gf("no_such_agent"), {})
ck("and warns once", #warned, 1)

table.insert(topics, 1, { name = "by_agent", max_id = 11 })
opened = {}
conv.switch_to(vim.api.nvim_get_current_buf(), { { content = "see\n[switch: by_agent]" } })
ck("[switch: ] finds it", opened, { "by_agent" })
table.insert(topics, 1, { name = "by_command", max_id = 12 })
opened = {}
require("zulip.switch").run("by command")
ck(":ZulipSwitch finds it", opened, { "by_command" })
if bad then os.exit(1) end
print("all topics ok")
