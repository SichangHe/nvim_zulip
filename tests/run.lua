--- Run with `ZULIPRC=path nvim -l tests/run.lua` against a live Zulip server.
--- Sends one direct message from the account to itself. Marks nothing read.
--- Prints only failures; exits non-zero when any check fails.
vim.env.XDG_STATE_HOME = vim.fn.tempname() -- settings saved by the tests stay out of the real state
vim.opt.runtimepath:prepend(vim.fn.getcwd())
local api, sidebar, conversation = require("zulip.api"), require("zulip.sidebar"), require("zulip.conversation")
local failures = 0

local function check(name, got, want)
    if not vim.deep_equal(got, want) then
        failures = failures + 1
        print(("FAIL %s\n  got  %s\n  want %s"):format(name, vim.inspect(got), vim.inspect(want)))
    end
end

check("parse_zuliprc", { api.parse_zuliprc({ "[api]", "email=a@b.c", "key = k1", "site=https://x.zulipchat.com/" }) }, { { email = "a@b.c", key = "k1", site = "https://x.zulipchat.com" } })
do -- 🧑 "I'm still seeing old threads ... agent switching also gives them as options": closed tasks' topics leave the list unless unread
    local voice = require("zulip.voice")
    voice.closed = { done = true, done_unread = true }
    local m = function(id, subject, flags) return { type = "stream", stream_id = 1, display_recipient = "t", subject = subject, id = id, flags = flags, sender_id = 2 } end
    local list = sidebar.conversations({ m(1, "done", { "read" }), m(2, "live", { "read" }), m(3, "done_unread", {}) }, 9)
    check("closed topics retired unless unread", vim.tbl_map(function(c) return c.topic end, vim.tbl_filter(function(c) return not sidebar.is_retired(c) end, list)), { "done_unread", "live" })
    sidebar.muted = { [7] = true }
    local muted_msg = m(4, "noise", {})
    muted_msg.stream_id = 7
    check("muted channel hidden", #sidebar.conversations({ muted_msg }, 9), 0)
    sidebar.muted = {}
    voice.closed = {}
end
do -- 🧑 "the web app is able to highlight only the sentence being spoken": the sentence's columns inside its block, across Markdown and a line break
    local p, v = require("zulip.player"), require("zulip.voice")
    local c = "Body.\n\nFirst sentence here is long enough to be a chunk of its own, really it is. Second sentence has **bold** words and 6.0% of things\nin it, which is more text. Third one ends it all."
    local it = v.message(c)
    local blocks = it.blocks
    local lines = vim.list_slice(vim.split(c, "\n"), blocks[2].first, blocks[2].last)
    check("sentence ranges", { p.chunk_range(lines, it, 1, 1), p.chunk_range(lines, it, 1, 2), p.chunk_range(lines, it, 1, 3) }, { { 0, 0, 0, 74 }, { 0, 75, 1, 26 }, { 1, 27, 1, 49 } })
    check("sentence from elapsed share", { p.sentence_at(it.chunks[2], 0.1), p.sentence_at(it.chunks[2], 0.6), p.sentence_at(it.chunks[2], 0.95) }, { 1, 2, 3 })
end
do -- 🧑 "using buffer switching lands me at the top of each buffer instead of where I was": a reload while hidden must not lose the spot
    local real = api.request
    local n_msgs = 30
    local function msgs()
        local out = {}
        for i = 1, n_msgs do
            out[i] = { id = 1000 + i, sender_id = 2, sender_full_name = "Agent", content = ("Message %d.\n\nSecond paragraph of %d."):format(i, i), timestamp = 1700000000 + i, flags = { "read" }, type = "stream", subject = "t" }
        end
        return out
    end
    api.request = function(method, path, params, on_done)
        if method == "GET" and path == "/messages" then
            return vim.schedule(function() on_done(nil, { result = "success", messages = msgs() }) end)
        end
        return vim.schedule(function() on_done("offline in test", nil, true) end)
    end
    local planted = api.account
    api.account = api.account or { user_id = 9, site = "https://x" }
    local conv = { key = "77/switchtest", name = "s > switchtest", stream_id = 77, topic = "switchtest" }
    conversation.open(conv)
    local buf = conversation.bufs[conv.key]
    vim.wait(2000, function() return conversation.shown[buf] ~= nil end)
    vim.api.nvim_win_set_cursor(0, { 20, 0 })
    local other = vim.api.nvim_create_buf(true, true)
    vim.cmd("buffer " .. other)
    n_msgs = 31   -- a new message arrives and the hidden buffer reloads
    conversation.load(conv)
    vim.wait(2000, function() return #conversation.shown[buf].messages == 31 end)
    vim.cmd("buffer " .. buf)
    check("back on the same line after a hidden reload", vim.api.nvim_win_get_cursor(0)[1], 20)
    vim.cmd("bwipeout! " .. other)
    vim.cmd("bwipeout! " .. buf)
    api.request, api.account = real, planted
end
do -- offline outbox, as in the web app: a send with no connection is queued and sent when the server answers
    local account = api.account
    api.account = { user_id = 9, site = "https://x" }
    local real = api.request
    -- `lose`: the next post arrives but its answer is lost (as when the connection drops mid-request)
    local online, lose, posted = false, false, {}
    api.request = function(method, path, params, on_done)
        if path == "/messages" and (method == "POST" or params.narrow) then
            if not online then
                return vim.schedule(function() on_done("Could not resolve host", nil, true) end)
            end
            if method == "GET" then
                local messages = vim.tbl_map(function(content)
                    return { id = 1, sender_id = (api.account or {}).user_id, content = content, timestamp = os.time() }
                end, posted)
                return vim.schedule(function() on_done(nil, { result = "success", messages = messages }) end)
            end
            posted[#posted + 1] = params.content
            if lose then
                lose = false
                return vim.schedule(function() on_done("Operation timed out", nil, true) end)
            end
            return vim.schedule(function() on_done(nil, { result = "success", id = #posted }) end)
        end
        return real(method, path, params, on_done)
    end
    local notify = vim.notify
    vim.notify = function() end
    conversation.outbox_add({ params = { type = "stream", to = 1, topic = "t", content = "queued hello" }, name = "t", sent_at = os.time() })
    conversation.outbox_flush()
    vim.wait(200)
    check("still queued while offline", conversation.outbox_count(), 1)
    online = true
    conversation.outbox_flush()
    vim.wait(2000, function() return conversation.outbox_count() == 0 end)
    check("sent when back online", { conversation.outbox_count(), posted[1] }, { 0, "queued hello" })
    -- 🧑 "TeamTypeV and ltxp should be made bullet-proof / Also try to do so with amh web app and nvim_zulip": a post whose answer was lost is looked for, never posted twice
    lose = true
    conversation.outbox_add({ params = { type = "stream", to = 1, topic = "t", content = "lost answer" }, name = "t", sent_at = os.time() })
    conversation.outbox_flush()
    vim.wait(200)
    check("unknown outcome stays queued", conversation.outbox_count(), 1)
    conversation.outbox_flush()
    vim.wait(2000, function() return conversation.outbox_count() == 0 end)
    check("found instead of posted again", { conversation.outbox_count(), #vim.tbl_filter(function(c) return c == "lost answer" end, posted) }, { 0, 1 })
    vim.notify, api.request = notify, real
    conversation.shutdown()
    package.loaded["zulip.outbox"] = nil
    api.account = account
end
do -- 🧑 "The speech drops numbers. E.g. 6.0% gets pronounced as zero percent": same strings as the service's text.mjs, so the pre-rendered audio matches
    local speech = require("zulip.voice")._speech_text
    for _, case in ipairs({
        { "It allows ~2%/hour.", "It allows about 2 percent per hour." },
        { "Use ~6.0%.", "Use about 6%." },
        { "Roughly ≈6.0% of cases.", "Roughly about 6% of cases." },
        { "From 1–2% to 6.0–8.0%.", "From 1 to 2% to 6 to 8%." },
        { "Went 3%→8% today.", "Went 3% to 8% today." },
        { "It is <6% now, >4% then.", "It is less than 6% now, more than 4% then." },
        { "10k users, 2.5M events, ratio 3:1, at 12:30.", "10 thousand users, 2.5 million events, ratio 3 to 1, at 12:30." },
        { "On 2026-11-17, v2.0 had 6.5% and 3.5 seconds.", "On 2026-11-17, v2.0 had 6.5% and 3.5 seconds." },
        { "Use <br> tags and a>b, in ~/bin.", "Use <br> tags and a>b, in ~/bin." },
    }) do
        check("speech " .. case[1], speech(case[1]), case[2])
    end
end
check("parse_zuliprc incomplete", { api.parse_zuliprc({ "email=a@b.c" }) }, { nil, "no `key`" })
local me, other = { id = 1, full_name = "Me" }, { id = 2, full_name = "Other" }
check("conversations", sidebar.conversations({
    { id = 1, type = "stream", stream_id = 7, subject = "t", display_recipient = "s", flags = { "read" } },
    { id = 2, type = "private", display_recipient = { other, me }, flags = {} },
    { id = 4, type = "private", sender_id = 1, display_recipient = { other, me }, flags = {} },
    { id = 3, type = "stream", stream_id = 7, subject = "t", display_recipient = "s", flags = {} },
}, 1), {
    { key = "1,2", name = "Other", user_ids = { 1, 2 }, newest_id = 4, n_unread = 1 },
    { key = "7/t", name = "s > t", stream_id = 7, channel = "s", topic = "t", newest_id = 3, n_unread = 1 },
})
check("tag", { conversation.tag("[nvim_omnigent]"), conversation.tag("nvim_omnigent.md:"), conversation.tag("a/b"), conversation.tag("x.y") }, { "nvim_omnigent", "nvim_omnigent", nil, nil })
check("render prepends site", conversation.render({ { id = 1, sender_full_name = "Me", timestamp = 0, content = "[a.pdf](/user_uploads/2/a.pdf) [w](https://x.y/z)" } }, nil, "https://s.zulipchat.com")[3], "[a.pdf](https://s.zulipchat.com/user_uploads/2/a.pdf) [w](https://x.y/z)")
check("uploads with site", require("zulip.viz").uploads("[a.pdf](https://s.zulipchat.com/user_uploads/2/a.PDF)"), { { path = "/user_uploads/2/a.PDF", ext = "pdf" } })
check("quote", conversation.quote({ "a", "", "b" }), { "> a", ">", "> b", "" })
check("render marks new", { conversation.render({ { id = 1, sender_full_name = "Me", timestamp = 0, content = "a" }, { id = 2, sender_full_name = "Me", timestamp = 0, content = "b" } }, 2) }, {
    { "## Me · " .. os.date("%Y-%m-%d %H:%M", 0), "", "a", "", "════════ new messages ════════", "## Me · " .. os.date("%Y-%m-%d %H:%M", 0), "", "b", "" },
    5,
    { { id = 1, first = 1, last = 3 }, { id = 2, first = 6, last = 8 } },
})
check("render", vim.list_slice(conversation.render({ { id = 1, sender_full_name = "Me", timestamp = 0, content = "a\nb" } }), 2), { "", "a", "b", "" })

-- Offline: a stand-in server answers `/messages` from `served` and records read flags.
local served, flagged, real_request = {}, {}, api.request
api.request = function(method, path, params, callback)
    if path == "/messages" and method == "GET" then
        callback(nil, { messages = vim.deepcopy(served) })
    elseif path == "/messages/flags" then
        vim.list_extend(flagged, params.messages)
        callback(nil, {})
    end
end
local function message(id, read, content)
    return { id = id, sender_full_name = "P", timestamp = 0, content = content or "line1\nline2", flags = read and { "read" } or {} }
end
for id = 1, 30 do
    served[#served + 1] = message(id, id <= 20)
end
local offline = { key = "offline", name = "offline", user_ids = { 99 } }
conversation.open(offline)
local obuf, owin = conversation.bufs[offline.key], vim.fn.bufwinid(conversation.bufs[offline.key])
check("first load: cursor on the new mark", vim.api.nvim_get_current_line(), "════════ new messages ════════")
check("nothing read before the cursor reaches a message's end", flagged, {})
local spans = conversation.shown[obuf].spans
vim.api.nvim_win_set_cursor(owin, { spans[21].last, 0 })
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = obuf })
conversation.flush_read(obuf)
check("not read while on its last line", flagged, {})
vim.api.nvim_win_set_cursor(owin, { spans[22].last + 1, 0 })
vim.api.nvim_exec_autocmds("CursorMoved", { buffer = obuf })
conversation.flush_read(obuf)   -- 🧑 "mark messages as read after cursor go pass it": marks are batched (`READ_BATCH_MS`), so the test sends the batch itself
check("read up to the message the cursor went past", flagged, { 21, 22 })
local before_line = vim.api.nvim_get_current_line()
local before_row = vim.api.nvim_win_get_cursor(owin)[1]
table.remove(served, 1)
served[#served + 1] = message(31, false)
conversation.load(offline)
check("new message: cursor stays on the same text", vim.api.nvim_get_current_line(), before_line)
check("new message: no read without reaching it", vim.list_contains(flagged, 31), false)
check("first message dropped: cursor moves up with its message", vim.api.nvim_win_get_cursor(owin)[1], before_row - 5)
local kept_row = vim.api.nvim_win_get_cursor(owin)[1]
local elsewhere = vim.api.nvim_create_buf(true, true)
vim.api.nvim_set_current_win(owin)
vim.api.nvim_win_set_buf(owin, elsewhere)
conversation.open(offline)
check("reentering resumes at the cursor left there", vim.api.nvim_win_get_cursor(vim.fn.bufwinid(obuf))[1], kept_row)
vim.cmd("bwipeout! " .. obuf)
conversation.open(offline)
check("reopening a closed thread resumes there too", vim.api.nvim_win_get_cursor(vim.fn.bufwinid(conversation.bufs[offline.key]))[1], kept_row)
check("switch line is hidden", conversation.render({ message(1, true, "text\n[switch: Target.md]") }, nil)[3], "text")
local target = { key = "5/target", name = "s > Target", stream_id = 5, topic = "Target" }
local player, rows = require("zulip.player"), sidebar.rows
sidebar.rows = { target }
local received = { message(40, false, "bye\n[switch: Target.md]") }
player.run = {}
conversation.switch_to(conversation.bufs[offline.key], received)
check("switch waits for the reading", vim.api.nvim_get_current_buf(), conversation.bufs[offline.key])
player.run = nil
player.on_idle()
check("switch opens the task's conversation", vim.api.nvim_get_current_buf(), conversation.bufs[target.key])
sidebar.rows = rows
-- switching by name
local switch = require("zulip.switch")
local threads = {
    { key = "5/terminal_viz", name = "s > terminal_viz", stream_id = 5, topic = "terminal_viz", n_unread = 2 },
    { key = "5/nvim_zulip", name = "s > nvim_zulip", stream_id = 5, topic = "nvim_zulip", n_unread = 0 },
    { key = "5/nvim_omnigent", name = "s > nvim_omnigent", stream_id = 5, topic = "nvim_omnigent", n_unread = 0 },
}
check("spoken name matches a snake_case topic", switch.matches("terminal viz", threads)[1].topic, "terminal_viz")
check("misheard name still matches", switch.matches("terminal vis", threads)[1].topic, "terminal_viz")
check("ambiguous prefix lists both", vim.tbl_map(function(r) return r.topic end, switch.matches("nvim", threads)), { "nvim_zulip", "nvim_omnigent" })
check("no match", switch.matches("banana", threads), {})
local saved_rows = sidebar.rows
sidebar.rows = threads
local cfg = require("zulip.config").voice
check("default words", { cfg.start_word, cfg.end_word }, { "attention", "tomato" })
sidebar.rows = saved_rows
-- voice navigation and reply guarantees (with the words "pause" and "over")
-- settings persist; explicit options win
local state, vconfig = require("zulip.state"), require("zulip.config").voice
vconfig.speed, vconfig.autoplay, vconfig.device = 1.7, false, "Test Mic"
state.save(true)
vconfig.speed, vconfig.autoplay, vconfig.device = 1, true, "auto"
state.apply({ voice = { autoplay = true } })
-- voice control is never restored on (a crashed Neovim left it true and it then started by itself): `state.apply` resets it
check("saved settings load", { vconfig.speed, vconfig.device, state.handsfree }, { 1.7, "Test Mic", false })
vconfig.start_word, vconfig.end_word = "pause", "over"
state.save()
vconfig.start_word, vconfig.end_word = "attention", "tomato"
state.apply({})
check("a saved old default word pair is migrated", { vconfig.start_word, vconfig.end_word }, { "attention", "tomato" })
check("explicit option wins over saved", vconfig.autoplay, true)
vconfig.speed, vconfig.device, vconfig.autoplay = 1, "auto", true
state.handsfree = false
os.remove(state.path())
-- real key presses reach the voice actions; selection and motion keys stay unmapped
conversation.open(offline)
vim.api.nvim_set_current_buf(conversation.bufs[offline.key])
local calls, real = {}, {}
local planted_account = api.account == nil
api.account = api.account or { user_id = 0 }
for _, name in ipairs({ "change_speed", "stop", "toggle_pause", "read" }) do
    real[name] = player[name]
    player[name] = function(...) calls[#calls + 1] = name .. ":" .. tostring((...)) end
end
local function press(keys) vim.api.nvim_feedkeys(vim.keycode(keys), "x", false) end
-- skips go through the voice core (`nav.lua`); taps within its debounce only move the target, so each waits it out
for _, keys in ipairs({ "o", "O", "a", "A", "s", "S", "x", "i", "r" }) do press(keys) vim.wait(400) end
check("voice keys act", calls, { "read:" .. conversation.bufs[offline.key], "read:" .. conversation.bufs[offline.key], "read:" .. conversation.bufs[offline.key], "read:" .. conversation.bufs[offline.key], "change_speed:0.1", "change_speed:-0.1", "stop:nil", "read:" .. conversation.bufs[offline.key], "read:" .. conversation.bufs[offline.key] })
for _, key in ipairs({ "v", "V", "y", "[", "]", "{", "}", "f", "d" }) do
    check("key " .. key .. " stays a motion/selection key", vim.fn.maparg(key, "n", false, true).buffer ~= 1, true)
end
-- the previous buffer works between conversations
conversation.open(offline)
conversation.open(target)
vim.api.nvim_feedkeys(vim.keycode("<C-^>"), "x", false)
check("Ctrl-^ returns to the previous conversation", vim.api.nvim_get_current_buf(), conversation.bufs[offline.key])
vim.cmd("buffer #")
check(":b# goes forth again", vim.api.nvim_get_current_buf(), conversation.bufs[target.key])
vim.api.nvim_set_current_buf(conversation.bufs[offline.key])
-- footers show, dimmed
local dim_buf = vim.api.nvim_create_buf(false, true)
local dim_lines = { "Done.", "", "pending item created:", "- Fix it", "", "After." }
vim.api.nvim_buf_set_lines(dim_buf, 0, -1, false, dim_lines)
conversation.dim_footers(dim_buf, dim_lines)
local marks = vim.api.nvim_buf_get_extmarks(dim_buf, vim.api.nvim_create_namespace("zulip_footers"), 0, -1, {})
check("footer lines dimmed, others not", vim.tbl_map(function(m) return m[2] end, marks), { 2, 3 })
-- the key hints stay in the winbar: on open, after playback ends, and after a thread switch
local function winbar() return vim.wo[vim.api.nvim_get_current_win()].winbar end
check("hints in the winbar after open", winbar():find("play", 1, true) ~= nil, true)
player.stop()
check("hints after playback ends", winbar():find("play", 1, true) ~= nil, true)
conversation.open(target)
check("hints after switching thread in the same window", winbar():find("play", 1, true) ~= nil, true)
vim.api.nvim_set_current_buf(conversation.bufs[offline.key])
check("hints when returning to the first thread", winbar():find("play", 1, true) ~= nil, true)
vim.cmd("enew")
check("hints leave with the conversation", winbar(), "")
vim.api.nvim_set_current_buf(conversation.bufs[offline.key])
-- with nothing playing, previous/next start reading around the last heard position
local started = {}
player.read = function(_, _, messages, idx) started[#started + 1] = { messages[1].id, idx } end
player.run = nil
-- the position is the voice core's (`nav.lua`): a fresh keeper has heard nothing in this thread
local nav = require("zulip.nav")
nav.restore("")
press("O")
vim.wait(400)
check("previous chunk with nothing heard plays the cursor message's last chunk", started[1] ~= nil and started[1][2], 0)
nav.event(offline.key, ("S %d 0"):format(started[1][1]))   -- heard, then stopped
nav.event(offline.key, "H")
press("A")
vim.wait(400)
check("previous message replays the last heard message", started[2], { started[1][1], 0 })
local shown_msgs = conversation.shown[conversation.bufs[offline.key]].messages
local later = vim.iter(shown_msgs):find(function(m) return m.id > started[1][1] and m.sender_id ~= api.account.user_id end)
press("a")
vim.wait(400)
check("next message starts after the last heard (the first unread, the web's rule, `plan.rs`)", started[3] ~= nil and later ~= nil and started[3][1] == later.id, true)
press("o")
vim.wait(400)
check("next chunk goes on to the first unread chunk", started[4] ~= nil and started[4][1] > started[1][1], true)
local real_run, picked = switch.run, 0
switch.run = function() picked = picked + 1 end
press("t")
switch.run = real_run
check("t opens the thread picker", picked, 1)
for name, fn in pairs(real) do player[name] = fn end
vim.cmd("bwipeout! " .. conversation.bufs[target.key])
vim.cmd("bwipeout! " .. conversation.bufs[offline.key])
api.request = real_request
if planted_account then
    api.account = nil
end
if not vim.env.ZULIPRC then
    os.exit(failures == 0 and 0 or 1)
end

require("zulip").setup({ zuliprc = vim.env.ZULIPRC, mark_read = false })
vim.cmd("Zulip")
check("sidebar fills", vim.wait(20000, function()
    return #sidebar.rows > 0
end), true)
check("sidebar line", vim.api.nvim_buf_get_lines(sidebar.buf, 0, 1, false)[1]:sub(5), sidebar.rows[1] and sidebar.rows[1].name)

local function text(buf)
    return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end
local id = api.account.user_id
local myself = { key = tostring(id), name = "myself", user_ids = { id } }
local marker = "nvim_zulip test " .. vim.uv.hrtime()
conversation.open(myself)
check("conversation beside sidebar", #vim.api.nvim_tabpage_list_wins(0), 2)
vim.cmd("normal \r")
check("compose opens", vim.bo.buftype, "acwrite")
vim.api.nvim_buf_set_lines(0, 0, -1, false, { marker, "", "second paragraph" })
vim.cmd("normal \r")
check("sent message shows", vim.wait(20000, function()
    return text(conversation.bufs[myself.key]):find(marker .. "\n\nsecond paragraph", 1, true) ~= nil
end), true)
check("compose closes", vim.api.nvim_buf_is_valid(conversation.composes[myself.key]), false)
vim.api.nvim_set_current_win(vim.fn.bufwinid(conversation.bufs[myself.key]))
vim.cmd("normal gg")
vim.fn.search("^## ", "cW")
vim.cmd("normal Vj\r")
check("selection is quoted", vim.api.nvim_buf_get_lines(0, 0, 1, false)[1]:match("^> ## .+ · %d+%-%d+%-%d+ %d+:%d+$") ~= nil, true)
local upload_file = vim.fn.tempname() .. "_nvim_zulip_upload.txt"
vim.fn.writefile({ "upload test" }, upload_file)
vim.cmd("ZulipUpload " .. upload_file)
check("upload link inserted", vim.wait(30000, function()
    return text(0):find("](/user_uploads/", 1, true) ~= nil
end), true)
vim.cmd("bwipeout!")
sidebar.refresh()
check("sidebar lists the conversation", vim.wait(20000, function()
    -- listed, not necessarily first: conversations with a task priority sort ahead of direct messages
    return vim.iter(sidebar.rows):any(function(r) return r.key == myself.key end)
end), true)
vim.api.nvim_set_current_win(vim.fn.bufwinid(sidebar.buf))
vim.cmd("Zulip")
check("sidebar hides", vim.fn.bufwinid(sidebar.buf), -1)
os.exit(failures == 0 and 0 or 1)
