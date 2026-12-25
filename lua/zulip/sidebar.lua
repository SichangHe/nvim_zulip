--- The conversation list: recent conversations, newest first, with unread counts.
local api = require("zulip.api")
local config = require("zulip.config")

local M = {
    buf = nil,
    --- Conversation shown on each sidebar line.
    rows = {},
    --- Coalesce events arriving during a snapshot into one subsequent refresh.
    refreshing = false,
    pending = false,
}
local generation = 0
--- Channels the account muted (stream_id -> true), read from its subscriptions every 5 minutes.
M.muted = {}
local muted_at = 0
-- declared before `refresh_muted`, which fills them: declared after it, its assignment went to globals and never reached the cache
local subs_cache, subs_at = nil, 0
local function apply_muted(reply, on_change)
    local fresh = {}
    for _, sub in ipairs(reply.subscriptions) do
        if sub.is_muted then
            fresh[sub.stream_id] = true
        end
    end
    if vim.inspect(fresh) ~= vim.inspect(M.muted) then
        M.muted = fresh
        vim.schedule(on_change)
    end
end
local function refresh_muted(on_change)
    if vim.uv.now() - muted_at < 300000 and muted_at > 0 then
        return
    end
    muted_at = vim.uv.now()
    -- the refresh that calls this has just read the subscriptions (or its cache is fresh): no second request racing the first
    if subs_cache and muted_at - subs_at < 300000 then
        return apply_muted(subs_cache, on_change)
    end
    api.request("GET", "/users/me/subscriptions", {}, function(err, reply)
        if err or type(reply.subscriptions) ~= "table" then
            return
        end
        subs_cache, subs_at = reply, vim.uv.now()
        apply_muted(reply, on_change)
    end, nil, "background")
end
local retry_timer
local function log(...) require("zulip.voice").log(...) end

--- The subscriptions, from the last fetch when it is under 5 minutes old (mutes change rarely; `refresh_muted` rereads them):
--- one fewer serial request in front of every refresh.
local function with_subscriptions(on_done)
    if subs_cache and vim.uv.now() - subs_at < 300000 then
        return on_done(subs_cache)
    end
    api.request("GET", "/users/me/subscriptions", {}, function(_, subs)
        if subs and subs.subscriptions then
            subs_cache, subs_at = subs, vim.uv.now()
        end
        on_done(subs)
    end, nil, "background")
end

local function stop()
    generation = generation + 1
    M.refreshing, M.pending = false, false
    if retry_timer then
        retry_timer:stop()
        retry_timer:close()
        retry_timer = nil
    end
    -- an open conversation keeps its live updates without the sidebar
    if not M.conversation_open() then
        require("zulip.events").stop()
    end
end

--- Whether a window shows a conversation buffer.
function M.conversation_open()
    for _, buf in pairs(require("zulip.conversation").bufs) do
        if vim.api.nvim_buf_is_valid(buf) and #vim.fn.win_findbuf(buf) > 0 then
            return true
        end
    end
    return false
end

--- Group `messages`, oldest first, into conversations, newest first.
--- A conversation is a channel topic `{ stream_id, topic }` or a direct message `{ user_ids }`,
--- plus `key`, `name`, `newest_id` and `n_unread`.
--- Topics differing only in case are one conversation, as on the server.
--- 🧑 "I think I should talk to Stock Loss Swap, but there's no such thread on my side": the list came only from the newest `n_recent` messages,
--- so an open task that had been quiet for days had no row. Every topic the service lists as an open task (its priorities) gets a row in AMH.
function M.add_open_tasks(conversations, subscriptions)
    local amh = vim.iter(subscriptions):find(function(sub) return sub.name == "AMH" end)
    if not amh then
        return
    end
    local have = {}
    for _, c in ipairs(conversations) do
        have[c.key] = true
    end
    local max_id = {}
    for _, topic in ipairs(M.topics) do max_id[topic.name:lower()] = topic.max_id end
    for topic in pairs(require("zulip.voice").priorities) do
        local key = amh.stream_id .. "/" .. topic:lower()
        if not have[key] then
            conversations[#conversations + 1] = { key = key, name = "AMH > " .. topic, stream_id = amh.stream_id, channel = "AMH", topic = topic, n_unread = 0, newest_id = max_id[topic:lower()] }   -- none of its messages is among the recent ones
            have[key] = true
        end
    end
    -- 🧑 "In Neovim and agent command to switch to those agents should work, regardless. Of whether there is exists messages from that agent":
    -- every topic of AMH (amh opens one for each agent) gets a row, newest first, except a closed task's
    if amh.is_muted then
        return
    end
    local closed = require("zulip.voice").closed
    for _, topic in ipairs(M.topics) do
        local key = amh.stream_id .. "/" .. topic.name:lower()
        if not have[key] and not closed[topic.name] then
            conversations[#conversations + 1] = { key = key, name = "AMH > " .. topic.name, stream_id = amh.stream_id, channel = "AMH", topic = topic.name, n_unread = 0, newest_id = topic.max_id }
            have[key] = true
        end
    end
end

--- 🧑 2026-12-25 "some old sessions are not retired. I think, we should have two separate lists": a conversation whose newest message id is below `old_before` is old (the core's
--- `retire.rs`: nothing for 3 days). Old ones are at the end of `rows`; the sidebar shows them after `o`, and voice commands reach them only by name.
M.old_before = 0
M.show_old = false
local OLD_CHECK_MS, old_at = 6 * 3600 * 1000, nil

function M.is_old(c)
    return c.newest_id ~= nil and c.newest_id < M.old_before
end
--- Whether `c` is left out of the recent list: old, nothing unread, and not the conversation shown.
function M.is_retired(c)
    local current = require("zulip.conversation").current
    return M.is_old(c) and (c.n_unread or 0) == 0 and not (current and current.key == c.key)
end

--- Find `old_before` (every 6 hours, about 8 small requests), then call `on_done()`; nothing is old with a core that cannot tell.
local function find_old(conversations, on_done)
    if old_at and vim.uv.now() - old_at < OLD_CHECK_MS then return end
    local ffi, core = require("ffi"), require("zulip.core")
    local lib = core.lib()
    if not (lib and pcall(function() return lib.vs_retire end)) then return end
    old_at = vim.uv.now()
    local lines = {}
    for _, c in ipairs(conversations) do
        if c.newest_id then lines[#lines + 1] = "I\t" .. c.newest_id end
    end
    local function step()
        local text = table.concat(lines, "\n")
        local n = lib.vs_retire(text, #text, os.time())   -- first the call: it may move what `vs_out` points at
        local what, id = ffi.string(lib.vs_out(), n):match("^(%u)\t(%d+)")
        if what == "B" then
            M.old_before = tonumber(id)
            return on_done()
        end
        api.request("GET", "/messages", { anchor = tonumber(id), num_before = 0, num_after = 1, apply_markdown = false }, function(err, reply)
            if err then
                old_at = vim.uv.now() - OLD_CHECK_MS + 60000   -- again in a minute
                return log("sidebar: which conversations are old could not be found: %s", tostring(err))
            end
            local message = reply and reply.messages and reply.messages[1]
            lines[#lines + 1] = ("T\t%s\t%s"):format(id, message and message.timestamp or "x")
            step()
        end, nil, "background")
    end
    step()
end

--- All topics of the AMH channel, newest first: `{ name, max_id }`.
M.topics = {}
local topics_at

--- Fetch `M.topics` when the last fetch is over `max_age_ms` old, then call `on_done()`; a failed fetch keeps the old ones.
local function with_topics(subscriptions, max_age_ms, on_done)
    local amh = vim.iter(subscriptions):find(function(sub) return sub.name == "AMH" end)
    if not amh or topics_at and vim.uv.now() - topics_at < max_age_ms then
        return on_done()
    end
    api.request("GET", ("/users/me/%d/topics"):format(amh.stream_id), {}, function(_, reply)
        if reply and reply.topics then
            M.topics, topics_at = reply.topics, vim.uv.now()
        end
        on_done()
    end, nil, "background")
end

--- Call `find()`; when it returns false, fetch the topics anew, add their rows and call it once more. `on_missing()` runs when that fails too.
function M.find_or_fetch(find, on_missing)
    if find() then
        return
    end
    api.connect(config.zuliprc, function(err)
        if err then
            return on_missing()
        end
        with_subscriptions(function(subs)
            subs = subs and subs.subscriptions or {}
            with_topics(subs, 0, function()
                M.add_open_tasks(M.rows, subs)
                if M.buf and vim.api.nvim_buf_is_valid(M.buf) then
                    M.render(M.rows)
                end
                if not find() then
                    on_missing()
                end
            end)
        end)
    end)
end

function M.conversations(messages, my_id)
    local by_key, list = {}, {}
    for _, message in ipairs(messages) do
        local fresh
        if message.type == "stream" then
            fresh = {
                key = message.stream_id .. "/" .. message.subject:lower(),
                name = message.display_recipient .. " > " .. message.subject,
                stream_id = message.stream_id,
                channel = message.display_recipient,
                topic = message.subject,
            }
        else
            local user_ids, names = {}, {}
            for _, user in ipairs(message.display_recipient) do
                user_ids[#user_ids + 1] = user.id
                if user.id ~= my_id then
                    names[#names + 1] = user.full_name
                end
            end
            table.sort(user_ids)
            table.sort(names)
            fresh = {
                key = table.concat(user_ids, ","),
                name = #names > 0 and table.concat(names, ", ") or message.sender_full_name,
                user_ids = user_ids,
            }
        end
        local conversation = by_key[fresh.key]
        if not conversation then
            conversation = fresh
            conversation.n_unread = 0
            by_key[fresh.key] = conversation
            list[#list + 1] = conversation
        end
        conversation.newest_id = message.id
        -- 🧑 "Don't show messages I sent as unread"
        if not vim.list_contains(message.flags, "read") and message.sender_id ~= my_id then
            conversation.n_unread = conversation.n_unread + 1
        end
    end
    M.sort(list)
    local closed = require("zulip.voice").closed
    return vim.tbl_filter(function(c)
        if c.stream_id and M.muted[c.stream_id] then   -- muted channels are left out, as in the web app
            return false
        end
        return not (c.topic and closed[c.topic]) or c.n_unread > 0
    end, list)
end

--- Unread conversations in the urgent channels (`notify.channels`) first (🧑 "How come the unread urgent channels not
--- have higher priority?"), then other unread ones (🧑 "clients should sort unread threads above read ones"), then human-manager
--- priorities (topic -> number; lower first, unset last), then newest first.
function M.precedes(a, b)
    local prio = require("zulip.voice").priorities
    local urgent = require("zulip.config").notify.channels
    local function rank(c)
        return c.topic and prio[c.topic] or math.huge
    end
    local function group(c)
        if (c.n_unread or 0) == 0 then
            return 2
        end
        return vim.tbl_contains(urgent, c.channel) and 0 or 1
    end
    local ra_, rb_ = M.is_retired(a), M.is_retired(b)
    if ra_ ~= rb_ then
        return rb_   -- old ones last
    end
    local ga, gb = group(a), group(b)
    if ga ~= gb then
        return ga < gb
    end
    local ra, rb = rank(a), rank(b)
    if ra ~= rb then
        return ra < rb
    end
    return (a.newest_id or 0) > (b.newest_id or 0)
end

function M.sort(list)
    table.sort(list, M.precedes)
end

--- Whether the last refresh could not reach the server (true at the start: the first answer sends what waited from an earlier run).
M.server_down = true
local function fail(err)
    M.server_down = true
    vim.notify("zulip: " .. err, vim.log.levels.ERROR)
end

local function window()
    local win = M.buf and vim.fn.bufwinid(M.buf) or -1
    return win ~= -1 and win or nil
end

--- Redraw the list, keeping the cursor on the conversation it was on.
--- The conversation on line `line` of the sidebar; nil on the line that counts the old ones.
function M.row_at(line)
    return line <= (M.n_listed or #M.rows) and M.rows[line] or nil
end
--- Show or hide the old conversations.
function M.toggle_old()
    M.show_old = not M.show_old
    M.render(M.rows)
end

local function render(conversations)
    local win = window()
    local at_cursor = win and M.row_at(vim.api.nvim_win_get_cursor(win)[1])
    -- 🧑 2026-12-04 "nvim scrolls the sidebar without reasons": the view (top line, cursor column) is kept across every redraw; the cursor follows its conversation.
    local view = win and vim.api.nvim_win_call(win, vim.fn.winsaveview)
    local top_row = win and M.rows[view.topline]
    local lines = {}
    local listed, old = {}, {}
    for _, c in ipairs(conversations) do table.insert(M.is_retired(c) and old or listed, c) end
    conversations = vim.list_extend(listed, old)
    M.rows = conversations
    M.n_listed = #conversations
    for row, conversation in ipairs(conversations) do
        if M.is_retired(conversation) and not M.show_old then
            M.n_listed = row - 1
            lines[row] = ("    %d older (o)"):format(#conversations - row + 1)
            break
        end
        lines[row] = ("%3s %s"):format(conversation.n_unread > 0 and conversation.n_unread or "", conversation.name)
    end
    vim.bo[M.buf].modifiable = true
    vim.api.nvim_buf_set_lines(M.buf, 0, -1, false, lines)
    vim.bo[M.buf].modifiable = false
    if win then
        local function row_of(c)
            for row, conversation in ipairs(conversations) do
                if c and conversation.key == c.key and row <= M.n_listed then return row end
            end
        end
        local cur = row_of(at_cursor) or math.min(view.lnum, math.max(#lines, 1))
        view.lnum = math.max(cur, 1)
        -- the top line stays the same row number (the user's scroll), unless the cursor would fall out of the window
        view.topline = math.min(view.topline, math.max(#lines, 1))
        vim.api.nvim_win_call(win, function() vim.fn.winrestview(view) end)
    end
end

M.render = render

--- Fetch priorities from the voice service (once, and every 5 minutes) and reorder the list.
local function refresh_priorities()
    require("zulip.voice").refresh_priorities(function()
        if #M.rows > 0 then
            M.schedule_refresh() -- refetches (debounced like any other), so closed topics leave the list (and come back if reopened)
        end
    end)
end

--- Fetch the newest messages, redraw the list,
--- and reload each displayed conversation that got a new message.
function M.refresh()
    if M.refreshing then
        M.pending = true
        return
    end
    local started = generation
    M.refreshing = true
    api.connect(config.zuliprc, function(err)
        if started ~= generation then
            return
        end
        if err then
            M.refreshing = false
            return fail(err)
        end
        -- 🧑 "I am seeing a lot of these voice channels in Neo Vim Zullip, and I don't like that."
        local began = vim.uv.now()
        with_subscriptions(function(subs)
        local narrow = {}
        for _, sub in ipairs(subs and subs.subscriptions or {}) do
            if sub.is_muted then
                narrow[#narrow + 1] = { operator = "channel", operand = sub.stream_id, negated = true }
            end
        end
        local params = { narrow = #narrow > 0 and narrow or nil, anchor = "newest", num_before = config.n_recent, num_after = 0, apply_markdown = false }
        api.request("GET", "/messages", params, function(get_err, reply)
            if started ~= generation then
                return
            end
            if not vim.api.nvim_buf_is_valid(M.buf) then
                M.refreshing = false
                return stop()
            end
            if get_err then
                M.refreshing = false
                if not retry_timer then
                    retry_timer = vim.defer_fn(function()
                        retry_timer = nil
                        if started == generation and window() then
                            M.refresh()
                        end
                    end, config.refresh_ms)
                end
                return fail(get_err)
            end
            local fetched = vim.uv.now()
            M.last_full = fetched
            with_topics(subs and subs.subscriptions or {}, 60000, function()
            if started ~= generation then
                return
            end
            M.refreshing = false
            if not vim.api.nvim_buf_is_valid(M.buf) then
                return stop()
            end
            local conversations = M.conversations(reply.messages, api.account.user_id)
            M.add_open_tasks(conversations, subs and subs.subscriptions or {})
            render(conversations)
            find_old(conversations, function() if M.buf and vim.api.nvim_buf_is_valid(M.buf) then M.render(M.rows) end end)
            refresh_priorities()
            refresh_muted(M.refresh)
            local conv = require("zulip.conversation")
            -- the server answers again after an outage: send what waited offline. Only then: every refresh telling the core "the connection is back"
            -- turned a failed send back to sending at once, so it never showed as failed with its retry (the web had the same bug, 2026-12-15)
            if M.server_down and conv.outbox_count() > 0 then
                conv.outbox_flush()
            end
            M.server_down = false
            require("zulip.conversation").reload_changed(conversations)
            local took = vim.uv.now() - began
            local events = require("zulip.events")
            log("sidebar: refreshed %d conversations in %d ms (fetch %d ms)%s", #conversations, took, fetched - began,
                events.arrived_at and (", %d ms after the last event"):format(vim.uv.now() - events.arrived_at) or "")
            if took > 500 then
                log("sidebar: SLOW refresh %d ms (fetch %d ms)", took, fetched - began)
            end
            if M.pending then
                M.pending = false
                M.refresh()
            end
            end)
        end, nil, "background")
        end)
    end)
end

local function create_buffer()
    M.buf = vim.api.nvim_create_buf(false, true)
    vim.bo[M.buf].filetype = "zulip"
    vim.bo[M.buf].modifiable = false
    vim.api.nvim_buf_call(M.buf, function()
        vim.cmd([[syntax match Title /^ *\d\+ .*$/]])
    end)
    vim.keymap.set("n", "<CR>", function()
        local conversation = M.row_at(vim.api.nvim_win_get_cursor(0)[1])
        if not conversation then
            M.toggle_old()
        else
            require("zulip.conversation").open(conversation)
        end
    end, { buffer = M.buf, desc = "Open the conversation" })
    vim.keymap.set("n", "o", M.toggle_old, { buffer = M.buf, desc = "Show or hide the older conversations" })
    vim.keymap.set("n", "r", M.refresh, { buffer = M.buf, desc = "Refresh" })
    vim.keymap.set("n", "q", M.toggle, { buffer = M.buf, desc = "Hide the sidebar" })
    vim.api.nvim_create_autocmd({ "BufHidden", "BufWipeout" }, { buffer = M.buf, callback = stop })
end

--- Show the sidebar, or hide it when shown.
function M.toggle()
    local win = window()
    if win then
        stop()
        if #vim.api.nvim_tabpage_list_wins(0) == 1 then
            vim.cmd("vertical new")
        end
        return vim.api.nvim_win_close(win, false)
    end
    if not (M.buf and vim.api.nvim_buf_is_valid(M.buf)) then
        create_buffer()
    end
    vim.cmd(("topleft vertical %dsplit"):format(config.sidebar_width))
    win = vim.api.nvim_get_current_win()
    vim.api.nvim_win_set_buf(win, M.buf)
    for option, value in pairs({ winfixwidth = true, number = false, relativenumber = false, cursorline = true, wrap = false }) do
        vim.wo[win][0][option] = value
    end
    vim.api.nvim_win_set_width(win, config.sidebar_width)
    M.start_events(true)
end

-- 🧑 2026-12-04 "after :restart the windows are equal, the sidebar should be narrow": `:restart` brings the windows back from a session. The sidebar's buffer is a scratch one,
-- so the session holds it as a blank window (and a session without `winsize`/`localoptions` loses its width and `winfixwidth`). The sidebar's presence is kept in
-- `stdpath("state")/zulip_layout.json` and, after the session loads, that blank window becomes the sidebar again (never a second one) at its configured width.
local function layout_path()
    return vim.fs.joinpath(vim.fn.stdpath("state"), "zulip_layout.json")
end

--- Remember whether the sidebar is open (at exit).
function M.save_layout()
    vim.fn.mkdir(vim.fs.dirname(layout_path()), "p")
    vim.fn.writefile({ vim.json.encode({ sidebar = window() ~= nil, width = window() and vim.api.nvim_win_get_width(window()) or nil }) }, layout_path())
end

--- After a session was loaded: put the sidebar back where the session left its blank window, or open it.
function M.after_session()
    local ok, lines = pcall(vim.fn.readfile, layout_path())
    local decoded_ok, saved = pcall(vim.json.decode, ok and table.concat(lines, "\n") or "")
    if not (decoded_ok and type(saved) == "table" and saved.sidebar) or window() then
        return false
    end
    local candidate
    for _, win in ipairs(vim.api.nvim_tabpage_list_wins(0)) do
        local buf = vim.api.nvim_win_get_buf(win)
        local pos = vim.api.nvim_win_get_position(win)
        if vim.api.nvim_win_get_config(win).relative == "" and pos[2] == 0 and vim.api.nvim_buf_get_name(buf) == "" and vim.bo[buf].buftype == "" and vim.api.nvim_buf_line_count(buf) == 1
            and vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == "" and #vim.api.nvim_tabpage_list_wins(0) > 1 then
            candidate = win
            break
        end
    end
    if not candidate then
        M.toggle()
        return true
    end
    if not (M.buf and vim.api.nvim_buf_is_valid(M.buf)) then
        create_buffer()
    end
    vim.api.nvim_win_set_buf(candidate, M.buf)
    for option, value in pairs({ winfixwidth = true, number = false, relativenumber = false, cursorline = true, wrap = false }) do
        vim.wo[candidate][option] = value
    end
    vim.api.nvim_win_set_width(candidate, config.sidebar_width)
    M.start_events(true)
    return true
end

-- 🧑 2026-12-03 "why nvim send so slow": after every event the sidebar refetched all conversations (1.5-2 s each, several per second), all through the 60 calls a minute.
-- A message event carries the whole message, so the row is updated from it; only what an event cannot tell (flags of messages not cached) asks for a full refresh,
-- debounced to at most one every `M.full_refresh_ms`.
M.full_refresh_ms = 30000
M.last_full = 0
local full_timer

--- A full refresh soon, but never more often than every `M.full_refresh_ms`.
function M.schedule_refresh()
    if full_timer or not window() then
        return
    end
    full_timer = vim.uv.new_timer()
    full_timer:start(math.max(200, M.last_full + M.full_refresh_ms - vim.uv.now()), 0, vim.schedule_wrap(function()
        full_timer:close()
        full_timer = nil
        if window() then
            M.refresh()
        end
    end))
end

--- Put the message of a `message` event into its row (a new row when the conversation is new). Returns false when the row cannot be told from it.
function M.apply_event(event)
    local message = event.message
    if not (api.account and type(message) == "table" and type(message.id) == "number" and message.type) or #M.rows == 0 then
        return false
    end
    local ok, list = pcall(M.conversations, { vim.tbl_extend("force", message, { flags = event.flags or message.flags or {} }) }, api.account.user_id)
    local fresh = ok and list[1]
    if not fresh then
        return false
    end
    if fresh.stream_id and M.muted[fresh.stream_id] then
        return true
    end
    local unread = message.sender_id ~= api.account.user_id and not vim.list_contains(event.flags or {}, "read")
    local row
    for _, have in ipairs(M.rows) do
        if have.key == fresh.key then
            row = have
        end
    end
    if row then
        if message.id <= (row.newest_id or 0) then
            return true
        end
        row.newest_id = message.id
        row.n_unread = (row.n_unread or 0) + (unread and 1 or 0)
    else
        row = fresh
        row.n_unread = unread and 1 or 0
        M.rows[#M.rows + 1] = row
    end
    local rows = vim.list_slice(M.rows)
    M.sort(rows)
    render(rows)
    return true
end

--- Messages marked read or unread: the rows whose cached conversation holds them are updated; `false` when some are not cached.
function M.apply_flags(event)
    if event.flag ~= "read" or type(event.messages) ~= "table" then
        return event.flag ~= "read"
    end
    local conv = require("zulip.conversation")
    local delta, left = {}, {}
    for _, id in ipairs(event.messages) do
        left[id] = true
    end
    for key, buf in pairs(conv.bufs) do
        local shown = vim.api.nvim_buf_is_valid(buf) and conv.shown[buf]
        for _, message in ipairs(shown and shown.messages or {}) do
            if left[message.id] then
                left[message.id] = nil
                if event.op == "add" and shown.unread[message.id] then
                    shown.unread[message.id] = nil
                    delta[key] = (delta[key] or 0) - 1
                elseif event.op == "remove" and not shown.unread[message.id] and message.sender_id ~= (api.account or {}).user_id then
                    shown.unread[message.id] = true
                    delta[key] = (delta[key] or 0) + 1
                end
            end
        end
    end
    local changed = false
    for _, row in ipairs(M.rows) do
        if delta[row.key] then
            row.n_unread = math.max(0, (row.n_unread or 0) + delta[row.key])
            changed = true
        end
    end
    if changed then
        local rows = vim.list_slice(M.rows)
        M.sort(rows)
        render(rows)
    end
    return next(left) == nil
end

--- Run the main event queue (when it is not running, or `restart`): events reload the open conversations at once
--- (in parallel with the snapshot) and refresh the sidebar when it is visible.
function M.start_events(restart)
    local events = require("zulip.events")
    if not restart and events.active() then
        return
    end
    events.start(function(received)
        local conv = require("zulip.conversation")
        local need_full = not received
        for _, event in ipairs(received or {}) do
            local message = event.type == "message" and event.message
            if message then
                if not conv.on_message(event) then
                    conv.load_for(message)
                end
                if window() and not M.apply_event(event) then
                    need_full = true
                end
            elseif event.type == "delete_message" then
                local ids = event.message_ids or { event.message_id }
                conv.on_delete(ids)
                need_full = true   -- the row's newest message and unread count are what the server now says
                M.last_full = 0   -- soon, not after the debounce
            elseif event.type == "update_message" then
                if conv.on_update(event) then need_full = true end
            elseif event.type == "update_message_flags" then
                if window() and not M.apply_flags(event) then
                    need_full = true
                end
            else -- an event this cannot read: the snapshot decides
                need_full = true
            end
        end
        if window() then
            if not received then
                M.refresh()
            elseif need_full then
                M.schedule_refresh()
            end
        elseif not received then -- a new queue: what arrived in between is only in a fresh load
            for _, conversation in pairs(conv.convs) do
                if vim.api.nvim_buf_is_valid(conv.bufs[conversation.key]) and #vim.fn.win_findbuf(conv.bufs[conversation.key]) > 0 then
                    conv.load(conversation)
                end
            end
        end
    end)
end

M.stop = stop
M.window = window

return M
