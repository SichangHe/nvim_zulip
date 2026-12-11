--- One conversation: a Markdown buffer of its messages, and a compose buffer for the reply.
local api = require("zulip.api")
local config = require("zulip.config")
local loading, pending, retries = {}, {}, {}
local viz = require("zulip.viz")
local voice = require("zulip.voice")
local player = require("zulip.player")
local reads = require("zulip.reads")
local plan = require("zulip.plan")
local flags = require("zulip.flags")

local M = {
    --- Message buffer of each conversation key.
    bufs = {},
    --- Conversation of each buffer in `bufs`, by key.
    convs = {},
    --- Compose buffer of each conversation key.
    composes = {},
    --- The conversation of each compose buffer, kept in Lua because the buffer variable was seen nil.
    compose_of = {},
    --- Per message buffer: `spans`, each shown message's `{ id, first, last }` rows, `messages`, and `unread`, a set of message IDs.
    shown = {},
    --- Per conversation key, the last message sent: `{ content, at_ms }`.
}

local function fail(err)
    vim.notify("zulip: " .. err, vim.log.levels.ERROR)
end

local function valid(buf)
    return buf and vim.api.nvim_buf_is_valid(buf)
end

--- Buffer lines for `messages`: a heading with sender and local time, then the Markdown as written.
--- A marker line goes above the message `new_id`; its line number is the second result.
--- The third result is each message's `{ id, first, last }`: its heading row and its last text row.
--- Links relative to the server, such as `](/user_uploads/...)`, get the server address `site` prepended.
function M.render(messages, new_id, site)
    local lines, new_row, spans = {}, nil, {}
    for _, message in ipairs(messages) do
        if message.id == new_id then
            lines[#lines + 1] = "════════ new messages ════════"
            new_row = #lines
        end
        local first = #lines + 1
        lines[#lines + 1] = ("## %s · %s"):format(message.sender_full_name, os.date("%Y-%m-%d %H:%M", message.timestamp))
        lines[#lines + 1] = ""
        -- 🧑 "Automatically prepend the server domain name in the links"
        local content = message.content:gsub("\n?%[switch: [^\n]*%]", "")
        content = site and content:gsub("%]%(/", "](" .. site .. "/") or content
        vim.list_extend(lines, vim.split(content, "\n"))
        spans[#spans + 1] = { id = message.id, first = first, last = #lines }
        lines[#lines + 1] = ""
    end
    return lines, new_row, spans
end

--- Dim the pending-item footers (`pending item created:` and their bullets) with the `Comment` highlight.
function M.dim_footers(buf, lines, offset)
    local ns = vim.api.nvim_create_namespace("zulip_footers")
    if not offset then
        vim.api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    end
    offset = offset or 0
    local footer = false
    for row, line in ipairs(lines) do
        row = row + offset
        if voice.is_footer_heading(line) then
            footer = true
        elseif footer and vim.trim(line) ~= "" and not line:match("^%s*[-*]%s+") then
            footer = false
        end
        if footer and vim.trim(line) ~= "" then
            vim.api.nvim_buf_set_extmark(buf, ns, row - 1, 0, { end_row = row, hl_group = "Comment", hl_eol = true })
        end
    end
end

--- Messages sent and not yet confirmed, per conversation key: `{ content, status = "sending" | "failed" | "queued", error }`.
-- 🧑 2026-12-03 "I press send and it just hangs": the sent text appears in the conversation at once, marked while it goes out.
M.echoes = {}

--- Draw the unconfirmed messages below the rendered ones (the rendered rows are `shown.nlines`).
function M.draw_echo(buf, key)
    local shown = M.shown[buf]
    if not (shown and valid(buf)) then
        return
    end
    local lines = {}
    for _, echo in ipairs(M.echoes[key] or {}) do
        local mark = echo.status == "sending" and "sending…" or echo.status == "queued" and "queued, no connection" or ("NOT SENT: " .. tostring(echo.error))
        lines[#lines + 1] = ("## you · %s"):format(mark)
        lines[#lines + 1] = ""
        vim.list_extend(lines, vim.split(echo.content, "\n"))
        lines[#lines + 1] = ""
    end
    -- 🧑 2026-12-03 "nvim teleports the cursor after sending": only a window whose cursor sat on the last line follows the end; every other view stays put.
    local views = {}
    local old_count = vim.api.nvim_buf_line_count(buf)
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        local view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
        views[win] = { view = view, at_end = view.lnum >= old_count }
    end
    vim.bo[buf].modifiable = true
    vim.api.nvim_buf_set_lines(buf, shown.nlines or 0, -1, false, lines)
    vim.bo[buf].modifiable = false
    for win, kept in pairs(views) do
        if kept.at_end and #lines > 0 then
            pcall(vim.api.nvim_win_set_cursor, win, { vim.api.nvim_buf_line_count(buf), 0 })
        else
            kept.view.lnum = math.min(kept.view.lnum, vim.api.nvim_buf_line_count(buf))
            pcall(vim.api.nvim_win_call, win, function() vim.fn.winrestview(kept.view) end)
        end
    end
end

--- Remove the unconfirmed message `echo` of `key` and redraw.
function M.drop_echo(key, echo)
    local list = M.echoes[key] or {}
    for i, have in ipairs(list) do
        if have == echo then
            table.remove(list, i)
            break
        end
    end
    local buf = M.bufs[key]
    if buf then
        M.draw_echo(buf, key)
    end
end

--- The span in `spans` holding `row`, or the last one starting above it.
-- 🧑 "remember the last cursor position in each thread and resume there after reentering the thread"
--- Per conversation key, where the cursor and top line were when the thread was left, by message.
M.left = {}
--- Buffers whose next load restores `M.left` into a window just switched to them.
M.entering = {}
--- Buffers first loaded while no window showed them, mapped to where a window should start (the new mark or the end).
--- Without this, switching to them later (:b, <C-^>, a picker) left the cursor at the top.
M.unplaced = {}

function M.span_at(spans, row)
    local found
    for _, span in ipairs(spans) do
        if span.first <= row then
            found = span
        end
    end
    return found
end

--- Put the window `win` back where the cursor was when it left `buf` (`M.left`), following the message it was in if the buffer was reloaded since.
local function restore_left(buf, key, win)
    local left, shown = M.left[key], M.shown[buf]
    if M.unplaced[buf] and shown and vim.api.nvim_win_is_valid(win) then
        local row = M.unplaced[buf]
        M.unplaced[buf] = nil
        if not left then
            return vim.api.nvim_win_set_cursor(win, { math.max(1, math.min(row, vim.api.nvim_buf_line_count(buf))), 0 })
        end
    end
    if not (left and shown and vim.api.nvim_win_is_valid(win)) then
        return
    end
    local n = vim.api.nvim_buf_line_count(buf)
    local function moved(span, row)
        local now = span and vim.iter(shown.spans):find(function(s) return s.id == span.id end)
        return math.max(1, math.min(now and now.first + row - span.first or row, n))
    end
    vim.api.nvim_win_call(win, function()
        local view = vim.fn.winsaveview()
        view.lnum, view.topline = moved(left.at, left.lnum), moved(left.top, left.topline)
        vim.fn.winrestview(view)
    end)
end

--- Mark-read is batched by the voice core (`flags.lua`); a library from before it: ids wait `READ_BATCH_MS` after the last one, then go in one background call per thread
--- (it used to be one call per cursor move or per message read aloud: a scroll through a thread spent the cap).
M.READ_BATCH_MS = 1500
local read_queue = {}   -- buf -> { ids = {}, timer }
local function flush_read(buf)
    local q = read_queue[buf]
    read_queue[buf] = nil
    if not q or #q.ids == 0 then
        return
    end
    if q.timer then q.timer:stop(); q.timer:close() end
    local ids, began = q.ids, vim.uv.now()
    api.request("POST", "/messages/flags", { messages = ids, op = "add", flag = "read" }, function(err)
        voice.log("conversation: marked %d read in %d ms%s", #ids, vim.uv.now() - began, err and (" (failed: " .. err .. ")") or "")
        if err then
            local shown = M.shown[buf]
            for _, id in ipairs(ids) do   -- not marked: the next move over them asks again
                if shown then shown.unread[id] = true end
            end
            fail(err)
        end
    end, nil, "background")
end
function M.flush_read(buf)
    if flags.available() then return flags.flush() end
    if buf then return flush_read(buf) end
    for _, b in ipairs(vim.tbl_keys(read_queue)) do flush_read(b) end
end
local function queue_read(buf, ids)
    if #ids == 0 then
        return
    end
    if flags.available() then return flags.add(ids) end   -- the core batches, sends, retries
    local q = read_queue[buf]
    if not q then
        q = { ids = {}, timer = vim.uv.new_timer() }
        read_queue[buf] = q
    end
    vim.list_extend(q.ids, ids)
    q.timer:stop()
    q.timer:start(M.READ_BATCH_MS, 0, vim.schedule_wrap(function() flush_read(buf) end))
end

-- 🧑 "mark messages as read after cursor go pass it"
--- Mark read, when `config.mark_read`, each unread message of `buf` whose last row the cursor in `win` has moved below (the core decides: `reads.lua`).
function M.mark_seen(buf, win)
    local shown = M.shown[buf]
    if not (config.mark_read and shown) then
        return
    end
    local row, last, seen = vim.api.nvim_win_get_cursor(win)[1], nil, {}
    local core_decides = reads.available()
    for _, span in ipairs(shown.spans) do
        if span.last < row and shown.unread[span.id] then
            last = span.id
            if not core_decides then shown.unread[span.id] = nil; seen[#seen + 1] = span.id end
        end
    end
    if last then queue_read(buf, core_decides and reads.mark("past", buf, shown, last) or seen) end
end

--- Mark read each unread message of `buf` up to `id`, as reading reaches it (forward only).
local function mark_upto(buf, id)
    local shown = M.shown[buf]
    if not (config.mark_read and shown) then
        return
    end
    local last, seen = nil, {}
    local core_decides = reads.available()
    for _, message in ipairs(shown.messages) do
        if message.id <= id and shown.unread[message.id] then
            last = message.id
            if not core_decides then shown.unread[message.id] = nil; seen[#seen + 1] = message.id end
        end
    end
    if last then queue_read(buf, core_decides and reads.mark("heard", buf, shown, last) or seen) end
end

--- The messages of `shown` as the core's plan lists them: `{ id, mine, read, chunks }`.
local function plan_msgs(shown)
    return vim.tbl_map(function(m)
        return { id = m.id, mine = m.sender_id == api.account.user_id, read = not shown.unread[m.id], chunks = #(voice.play_chunks(voice.blocks(m.content or ""))) }
    end, shown.messages)
end

--- The messages to read from chunk `idx` of message `id` (through the later messages of others) and the chunk the first one starts at.
--- The core decides (`plan.lua`); a library from before it keeps the old rule.
local function reading_queue(shown, id, idx)
    if plan.available() then
        local by_id = {}
        for _, m in ipairs(shown.messages) do by_id[m.id] = m end
        local queue = plan.queue(plan_msgs(shown), id, idx, false)
        return vim.tbl_map(function(e) return by_id[e.id] end, queue), queue[1] and queue[1].idx or 0
    end
    local messages = vim.tbl_filter(function(message) return message.id >= id and message.sender_id ~= api.account.user_id end, shown.messages)
    return messages, messages[1] and messages[1].id == id and idx or 0
end

--- Read aloud from chunk `idx` (0-based) of message `id` in `buf` (`conversation`), through the later messages of others.
--- Only others' messages are read: when `id` is the account's own, reading starts at the next message of someone else
--- (nothing happens when there is none). Earlier unread messages count as read: reading only moves forward.
local function read_from(buf, conversation, id, idx)
    local messages, first_idx = reading_queue(M.shown[buf], id, idx)
    if #messages == 0 then
        return vim.notify("zulip voice: no message from others to read here")
    end
    mark_upto(buf, id - 1)
    player.read(buf, conversation.key, messages, first_idx, function(done_id)
        mark_upto(buf, done_id)
    end)
end

--- Read aloud from the message under the cursor of `buf`.
local function speak(buf, conversation)
    local shown = M.shown[buf]
    local at = shown and M.span_at(shown.spans, vim.api.nvim_win_get_cursor(0)[1])
    if not at then
        return fail("no message here")
    end
    read_from(buf, conversation, at.id, 0)
end

--- Continue the reading of `conversation` (buffer `buf`) where it stopped (`player.last`), if it stopped before the end. Returns whether it started.
function M.resume_reading(buf, conversation)
    local last = player.last[conversation.key]
    local shown = M.shown[buf]
    if not last or last.done or not shown or player.run or voice.session then
        return false
    end
    local from = vim.tbl_filter(function(m) return m.id >= last.id and m.sender_id ~= api.account.user_id end, shown.messages)
    if #from == 0 or (from[1].id ~= last.id and not M.deleted[last.id]) then
        return false
    end
    if from[1].id ~= last.id then last = { id = from[1].id, idx = 0 } end   -- the message reading stopped at was deleted and nothing replaced it: on with the one after it
    voice.log("player: resuming %s at message %d chunk %d", conversation.key, last.id, last.idx)
    local messages, first_idx = reading_queue(shown, last.id, last.idx)
    player.read(buf, conversation.key, messages, first_idx, function(id) mark_upto(buf, id) end)
    return true
end

--- Start reading the first unread message of others in `buf` (`conversation`), through the later ones. Returns whether there was one.
--- The core's `Play` when nothing is loaded and no reading of this thread was cut off (a switch made in command mode starts none).
function M.read_unread(buf, conversation)
    local shown = M.shown[buf]
    local first = shown and vim.iter(shown.messages):find(function(m) return shown.unread[m.id] and m.sender_id ~= api.account.user_id end)
    if plan.available() and shown then   -- the core: the unread messages of others, nothing older than the newest read one
        local queue = plan.unread(plan_msgs(shown))
        first = queue[1] and vim.iter(shown.messages):find(function(m) return m.id == queue[1].id end)
    end
    if not first or player.run or voice.session then return false end
    voice.log("player: reading the unread of %s from message %d", conversation.key, first.id)
    read_from(buf, conversation, first.id, 0)
    return true
end

--- Move `delta` (+1 or -1) by `unit` (`chunk` or `message`). While reading that moves the reading;
--- otherwise it starts reading: previous replays the last chunk or message heard, next starts after it;
--- with nothing heard it starts from the cursor message (its last chunk for previous chunk).
local function step(buf, conversation, unit, delta)
    if player.run then
        return unit == "chunk" and player.step_chunk(delta) or player.step_message(delta)
    end
    local shown = M.shown[buf]
    local at = shown and M.span_at(shown.spans, vim.api.nvim_win_get_cursor(0)[1])
    local last = player.last[conversation.key]
    if not at then
        return fail("no message here")
    end
    if plan.available() then   -- the core decides where a skip goes (`plan.rs` `jump`: the web app's rule too)
        local r = plan.jump(plan_msgs(shown), { whole = unit == "message", dir = delta, heard = last, anchor = at.id })
        if r.kind == "to" then return read_from(buf, conversation, r.id, r.idx) end
        return fail(r.kind == "end" and "end of messages" or "no earlier message")
    end
    local id, idx = last and last.id or at.id, last and last.idx or 0
    local function n_chunks(message_id)
        local message = vim.iter(shown.messages):find(function(m) return m.id == message_id end)
        return message and #(voice.play_chunks(voice.blocks(message.content))) or 0
    end
    if not last and unit == "chunk" and delta < 0 then
        idx = math.max(n_chunks(id) - 1, 0)
    elseif last and unit == "chunk" and delta > 0 then
        idx = idx + 1
        if idx >= n_chunks(id) then
            local after = vim.iter(shown.messages):find(function(m) return m.id > id and m.sender_id ~= api.account.user_id end)
            id, idx = after and after.id or id, after and 0 or idx - 1
        end
    elseif last and unit == "message" then
        idx = 0
        if delta > 0 then
            local after = vim.iter(shown.messages):find(function(m) return m.id > id and m.sender_id ~= api.account.user_id end)
            id = after and after.id or id
        end
    elseif not last then
        idx = 0
    end
    read_from(buf, conversation, id, idx)
end

--- By voice, "previous message": the start of the message before the one being read, whatever chunk is playing (the web app's rule; the keyboard's `step` restarts the current one first).
function M.prev_message(buf, conversation)
    local run = player.run
    if not (run and run.buf == buf and M.shown[buf] and run.items[run.i]) then return step(buf, conversation, "message", -1) end
    local id, prev = run.items[run.i].message.id, nil
    for _, m in ipairs(M.shown[buf].messages) do
        if m.id < id and m.sender_id ~= api.account.user_id then prev = m end
    end
    read_from(buf, conversation, (prev or run.items[run.i].message).id, 0)
end

--- By voice, "latest message": read the newest message from others, from its start.
function M.last_message(buf, conversation)
    local newest
    for _, m in ipairs(M.shown[buf] and M.shown[buf].messages or {}) do
        if m.sender_id ~= api.account.user_id then newest = m end
    end
    if not newest then return fail("no message from others here") end
    read_from(buf, conversation, newest.id, 0)
end

--- Each of `lines` as a Markdown quote, then an empty line to write on.
function M.quote(lines)
    local quoted = vim.tbl_map(function(line)
        return line == "" and ">" or "> " .. line
    end, lines)
    quoted[#quoted + 1] = ""
    return quoted
end

--- What to play after a switch to `conversation` (buffer `buf`), given its unread messages from others: they play (autoplay);
--- else a reading of this thread cut off earlier continues; else the "nothing" sound. Runs once per open (`resume_on_load`), from the cached
--- messages when the buffer was shown before (the web app does the same), else when the first load arrives; later loads only add new unread.
function M.decide_playback(buf, conversation, unread_others)
    player.autoplay(buf, conversation.key, unread_others, function(id)
        mark_upto(buf, id)
    end)
    -- 🧑 "When I switched to a previous channel or thread, it did not resume playing": a reading cut off by switching away continues where it stopped
    -- One rule after a switch with autoplay on: unread messages play (above); else a reading of this thread stopped for any reason continues; else the "nothing" sound.
    -- 🧑 2026-12-02 "in voice control mode the plugin doesn't say which agent it switched to": as the web app (voicecontrol.mjs announceSwitch, "Now on {name}"),
    -- spoken when nothing unread starts; it queues in the audio actor, so it never overlaps a message or a sound.
    local announced = false
    if #unread_others == 0 and M.announce[conversation.key] and M.resume_on_load[conversation.key] and require("zulip.handsfree").on and M.current and M.current.key == conversation.key
        and not voice.session and not require("zulip.handsfree").reply then
        announced = true
        local name = conversation.topic or conversation.name
        if not require("zulip.handsfree").announce(name) then voice.say("Now on " .. name) end
    end
    if #unread_others == 0 and M.resume_on_load[conversation.key] and config.voice.autoplay and M.current and M.current.key == conversation.key
        and not voice.session and not require("zulip.handsfree").reply then
        local run = player.run
        if run and run.buf == buf then
            player.continue()
        -- 🧑 "after I've just switched agent, [I need to know] whether I'm expecting something to play or not": nothing to play -> the end-of-queue sound
        elseif not run and not M.resume_reading(buf, conversation) and not announced then
            voice.earcon("nothing")
            voice.log("conversation: switched to %s: nothing to play", conversation.key)
            vim.notify("zulip: nothing new to play here")
        end
    end
    M.resume_on_load[conversation.key] = nil
    M.announce[conversation.key] = nil
end

--- Render `messages` (oldest first) as the conversation's buffer, playing and placing views as a load does.
--- `entering` is the window being switched into; `quiet` renders a buffer nobody is looking at without deciding playback.
--- Message ids that were deleted (or moved away): a load never brings them back.
-- 🧑 2026-12-04 "amh's message replacement is broken, I see every version": amh deletes the old message and posts a new one; deletes were never heard.
M.deleted = {}

local function without_deleted(messages)
    local out = {}
    for _, message in ipairs(messages) do
        if not M.deleted[message.id] then out[#out + 1] = message end
    end
    return out
end

local function apply_untracked(conversation, buf, messages, entering, quiet)
    local was_following = player.is_following(buf)
    local before = M.shown[buf]
    local newest_before = vim.b[buf].zulip_newest_id
    -- 🧑 "don't scroll when new messages appear": note which message each window's cursor and top line are in.
    local views = {}
    if before then
        for _, win in ipairs(vim.fn.win_findbuf(buf)) do
            if entering == win then
                goto continue
            end
            local view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
            local at, top = M.span_at(before.spans, view.lnum), M.span_at(before.spans, view.topline)
            views[win] = { view = view, at = at, top = top }
            ::continue::
        end
    end
    local unread, unread_set = {}, {}
    local was_shown, reposted = {}, {}
    for _, message in ipairs(before and before.messages or {}) do was_shown[message.id] = true end
    -- 🧑 "Don't show messages I sent as unread"
    for _, message in ipairs(messages) do
        if not vim.list_contains(message.flags, "read") and not (api.account and message.sender_id == api.account.user_id) then
            -- 🧑 2026-12-10 "the agent's message that previously played gets played again": a new message the core counts as the repost of a heard one is read already
            if before and not was_shown[message.id] and reads.arrived_new(buf, message) then
                reposted[#reposted + 1] = message.id
                message.flags = vim.list_extend(vim.list_slice(message.flags or {}), { "read" })
            else
                unread[#unread + 1] = message.id
                unread_set[message.id] = true
            end
        end
    end
    if #reposted > 0 then queue_read(buf, reposted) end
    -- 🧑 "Can't tell where new messages start"
    -- Marking read clears the unread flags, so the marker's message is kept across reloads.
    vim.b[buf].zulip_new_id = unread[1] or vim.b[buf].zulip_new_id
    local site = api.account and api.account.site
    -- 🧑 2026-12-03 "never re-render the whole buffer after a send or an event": when the shown messages are the same ones with newer after them,
    -- only the new messages' lines are appended (a full render of 300 messages took 0.7-1.7 s).
    local lines, new_row, spans
    local n_old = before and #before.messages or 0
    local appended = false
    if before and before.nlines and #messages > n_old and n_old > 0 and messages[n_old].id == before.messages[n_old].id and messages[1].id == before.messages[1].id then
        local fresh = vim.list_slice(messages, n_old + 1)
        local marker = vim.b[buf].zulip_new_id
        local marker_new = false
        for _, message in ipairs(fresh) do
            marker_new = marker_new or message.id == marker
        end
        local marker_old = false
        for _, span in ipairs(before.spans) do
            marker_old = marker_old or span.id == marker
        end
        if marker_new or marker_old or not marker then
            local add, add_row, add_spans = M.render(fresh, marker_new and marker or nil, site)
            for _, span in ipairs(add_spans) do
                span.first, span.last = span.first + before.nlines, span.last + before.nlines
            end
            spans = vim.list_extend(vim.list_slice(before.spans), add_spans)
            new_row = add_row and add_row + before.nlines or nil
            vim.bo[buf].modifiable = true
            vim.api.nvim_buf_set_lines(buf, before.nlines, -1, false, add)
            vim.bo[buf].modifiable = false
            local uploads = false
            for _, line in ipairs(add) do
                uploads = uploads or #viz.uploads(line) > 0
            end
            if uploads then
                viz.show(buf)
            end
            M.dim_footers(buf, add, before.nlines)
            lines = { n = before.nlines + #add }
            appended = true
        end
    end
    if not appended then
        lines, new_row, spans = M.render(messages, vim.b[buf].zulip_new_id, site)
        vim.bo[buf].modifiable = true
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
        vim.bo[buf].modifiable = false
        viz.show(buf)
        M.dim_footers(buf, lines)
        lines.n = #lines
    end
    vim.b[buf].zulip_newest_id = #messages > 0 and messages[#messages].id or 0
    M.shown[buf] = { spans = spans, messages = messages, unread = unread_set, nlines = lines.n }
    M.draw_echo(buf, conversation.key)
    player.refresh(buf)
    if api.account and (not quiet or #vim.fn.win_findbuf(buf) > 0) then
        local others = vim.tbl_filter(function(message)
            return message.sender_id ~= api.account.user_id
        end, messages)
        local unread_others = vim.tbl_filter(function(message)
            return unread_set[message.id]
        end, others)
        M.decide_playback(buf, conversation, unread_others)
        if before then
            M.switch_to(buf, vim.tbl_filter(function(message)
                return message.id > newest_before
            end, others))
        end
    end
    local first_rows = {}
    for _, span in ipairs(spans) do
        first_rows[span.id] = span.first
    end
    --- `row` moved with the message `span` it was in; unchanged when that message is gone.
    local function moved(span, row)
        local first = span and first_rows[span.id]
        return math.max(1, math.min(first and first + row - span.first or row, lines.n))
    end
    if not before then
        M.unplaced[buf] = #vim.fn.win_findbuf(buf) == 0 and math.max(unread[1] and new_row or lines.n, 1) or nil
    end
    for _, win in ipairs(vim.fn.win_findbuf(buf)) do
        local kept = views[win]
        local left = M.left[conversation.key]
        if not kept and left and (win == entering or not before) then
            kept = { view = vim.api.nvim_win_call(win, vim.fn.winsaveview), at = left.at, top = left.top }
            kept.view.lnum, kept.view.topline = left.lnum, left.topline
        end
        if kept then
            local view = kept.view
            view.lnum, view.topline = moved(kept.at, view.lnum), moved(kept.top, view.topline)
            vim.api.nvim_win_call(win, function()
                vim.fn.winrestview(view)
            end)
        elseif not before or win == entering then
            vim.api.nvim_win_set_cursor(win, { math.max(unread[1] and new_row or lines.n, 1), 0 })
        end
        M.mark_seen(buf, win)
    end
    -- 🧑 "The cursor still does not move": a reading autoplay started during this reload did not exist at `was_following`, but the view restore above moved the cursor off its first chunk too
    player.refollow(buf, was_following or player.is_following(buf))
end

local function apply(conversation, buf, messages, entering, quiet)
    return require("zulip.watchdog").track("render " .. conversation.key, apply_untracked, conversation, buf, messages, entering, quiet)
end

--- What the human waits for shows at once: "loading…" at the end of the buffer (the buffer's own text when it is empty), and the loading sound
--- when the wait passes `WAIT_SOUND_MS`. `M.stop_waiting(buf)` removes both when the fetch answers.
M.WAIT_SOUND_MS = 150
local ns_wait = vim.api.nvim_create_namespace("zulip_loading")
local waits = {}
function M.stop_waiting(buf)
    local w = waits[buf]
    waits[buf] = nil
    if not w then return end
    if w.timer then w.timer:stop(); w.timer:close() end
    if w.sound then pcall(w.sound) end
    if valid(buf) then
        vim.api.nvim_buf_clear_namespace(buf, ns_wait, 0, -1)
        if w.placeholder and vim.api.nvim_buf_line_count(buf) == 1 and vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1] == "loading…" then
            vim.bo[buf].modifiable = true
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, {})
            vim.bo[buf].modifiable = false
        end
    end
end
function M.start_waiting(buf)
    if waits[buf] or not valid(buf) then return end
    local w = {}
    waits[buf] = w
    local n = vim.api.nvim_buf_line_count(buf)
    if n == 1 and vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1] == "" then
        w.placeholder = true
        vim.bo[buf].modifiable = true
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "loading…" })
        vim.bo[buf].modifiable = false
    else
        vim.api.nvim_buf_set_extmark(buf, ns_wait, n - 1, 0, { virt_lines = { { { "loading… (newest messages)", "Comment" } } } })
    end
    w.timer = vim.uv.new_timer()
    w.timer:start(M.WAIT_SOUND_MS, 0, vim.schedule_wrap(function()
        if waits[buf] == w and not w.sound then
            local ok, stop = pcall(voice.loading_sound)
            if ok then w.sound = stop end
            voice.log("conversation: waiting for the server on %s, loading sound started", buf)
        end
    end))
end

--- Fetch the conversation's newest messages into its buffer and mark where the new messages start.
--- On the first load each cursor goes to that mark, or to the end when nothing is new;
--- on a reload each window keeps its view on the same messages.
function M.load(conversation)
    local buf = M.bufs[conversation.key]
    if not valid(buf) then
        return
    end
    if loading[buf] then
        pending[buf] = true
        return
    end
    if retries[buf] then
        retries[buf]:stop()
        retries[buf]:close()
        retries[buf] = nil
    end
    loading[buf] = true
    local began = vim.uv.now()
    local narrow = conversation.stream_id
            and { { operator = "channel", operand = conversation.stream_id }, { operator = "topic", operand = conversation.topic } }
        or { { operator = "dm", operand = conversation.user_ids } }
    local params = { narrow = narrow, anchor = "newest", num_before = config.n_shown, num_after = 0, apply_markdown = false }
    local shown_now = #vim.fn.win_findbuf(buf) > 0   -- what the human looks at is urgent; a hidden buffer's reload is background
    api.request("GET", "/messages", params, function(err, reply)
        loading[buf] = nil
        M.stop_waiting(buf)
        do
            local took, arrived = vim.uv.now() - began, require("zulip.events").arrived_at
            voice.log("conversation: rendered %s in %d ms%s%s", conversation.key, took,
                arrived and (", %d ms after the last event"):format(vim.uv.now() - arrived) or "", took > 500 and " SLOW" or "")
        end
        local entering = M.entering[buf]
        M.entering[buf] = nil
        if err then
            pending[buf] = nil
            if valid(buf) and #vim.fn.win_findbuf(buf) > 0 then
                retries[buf] = vim.defer_fn(function()
                    retries[buf] = nil
                    if valid(buf) and #vim.fn.win_findbuf(buf) > 0 then
                        M.load(conversation)
                    end
                end, config.refresh_ms)
            end
            return fail(err)
        end
        if not valid(buf) then
            return
        end
        apply(conversation, buf, without_deleted(reply.messages), entering)
        if pending[buf] then
            pending[buf] = nil
            M.load(conversation)
        end
    end, nil, shown_now and true or "background")
end

--- Take the messages `ids` out of every cached conversation and buffer (views are kept by message, as `apply` does), stopping a reading that is on one of them.
--- Returns the keys of the conversations that held any.
function M.on_delete(ids)
    local touched = {}
    for _, id in ipairs(ids) do M.deleted[id] = true end
    for key, buf in pairs(M.bufs) do
        local shown = valid(buf) and M.shown[buf]
        local conversation = M.convs[key]
        if shown and conversation then
            local kept = without_deleted(shown.messages)
            if #kept ~= #shown.messages then
                touched[#touched + 1] = key
                local run = player.run
                local item = run and run.buf == buf and run.items and run.items[run.i]
                if item and M.deleted[item.message.id] then
                    voice.log("conversation: message %s being read was deleted: stopping its speech; the core decides what is read next", tostring(item.message.id))
                    local idx = run.idx
                    player.stop()
                    -- the human's own message is never a message an agent replaces: only others' deletions go to the core
                    if item.message.sender_id ~= (api.account or {}).user_id then require("zulip.handsfree").deleted(item.message.id, item.message.sender_id, idx or 0) end
                end
                local gone = {}
                for _, m in ipairs(shown.messages) do if M.deleted[m.id] and m.sender_id ~= (api.account or {}).user_id then gone[#gone + 1] = m end end
                local flag = {}
                for _, m in ipairs(gone) do vim.list_extend(flag, reads.deleted(buf, shown, m.id)) end
                apply(conversation, buf, kept, nil, #vim.fn.win_findbuf(buf) == 0)
                if #flag > 0 then queue_read(buf, flag) end
            end
        end
    end
    return touched
end

--- Read message `id` of `conversation` from chunk `idx` (the last chunk of it when the message is shorter), then the messages after it: what the core's `read_from` asks.
function M.read_message_from(conversation, id, idx)
    local buf, shown = M.bufs[conversation.key], nil
    shown = buf and valid(buf) and M.shown[buf]
    local from = shown and vim.tbl_filter(function(m) return m.id >= id and m.sender_id ~= api.account.user_id end, shown.messages)
    if not from or #from == 0 or from[1].id ~= id or player.run then
        voice.log("conversation: cannot read message %d of %s from chunk %d", id, conversation.key, idx)
        return false
    end
    local n_chunks = #select(1, voice.play_chunks(voice.blocks(from[1].content or "")))
    voice.log("conversation: reading message %d from chunk %d of %d", id, math.min(idx, math.max(n_chunks - 1, 0)), n_chunks)
    player.read(buf, conversation.key, from, math.min(idx, math.max(n_chunks - 1, 0)), function(m) mark_upto(buf, m) end)
    return true
end

--- An `update_message` event: new content replaces the text in the cache and buffer; a move to another topic or channel is a delete from this conversation.
--- Returns whether the sidebar needs a full refresh.
function M.on_update(event)
    local ids = event.message_ids or (event.message_id and { event.message_id }) or {}
    if (event.subject and event.orig_subject and event.subject ~= event.orig_subject) or event.new_stream_id then
        M.on_delete(ids)
        for _, id in ipairs(ids) do M.deleted[id] = nil end   -- it exists, elsewhere: the next load of that conversation shows it
        return true
    end
    if type(event.content) ~= "string" then
        return false
    end
    for key, buf in pairs(M.bufs) do
        local shown = valid(buf) and M.shown[buf]
        local conversation = M.convs[key]
        if shown and conversation then
            local changed = false
            local merged = {}
            for _, message in ipairs(shown.messages) do
                if message.id == event.message_id and message.content ~= event.content then
                    message = vim.tbl_extend("force", message, { content = event.content })
                    changed = true
                end
                merged[#merged + 1] = message
            end
            if changed then
                apply(conversation, buf, merged, nil, #vim.fn.win_findbuf(buf) == 0)
            end
        end
    end
    return false
end

--- 🧑 2026-12-02 "a thread marked unread shows its new messages only after ~20 s when opened": a message event carries the whole message,
--- so it goes into its conversation's cached render the moment it arrives (shown or not); opening then needs no fetch.
function M.on_message(event)
    local message = event.message
    local key = message and type(message.id) == "number" and type(message.content) == "string" and M.key_of(message) -- a whole message
    local buf = key and M.bufs[key]
    local shown = buf and valid(buf) and M.shown[buf]
    local conversation = key and M.convs[key]
    if not (shown and conversation) then
        return false
    end
    for _, have in ipairs(shown.messages) do
        if have.id == message.id then
            return true
        end
    end
    if M.deleted[message.id] then return true end
    local last = shown.messages[#shown.messages]
    if last and last.id > message.id then
        return false
    end
    local merged = vim.list_slice(shown.messages)
    message = vim.tbl_extend("force", message, { flags = event.flags or message.flags or {} })
    merged[#merged + 1] = message
    -- an unconfirmed echo of the same text is this message
    for _, echo in ipairs(M.echoes[key] or {}) do
        if message.sender_id == (api.account or {}).user_id and echo.content == message.content then
            M.drop_echo(key, echo)
            break
        end
    end
    apply(conversation, buf, merged, nil, true)
    require("zulip.handsfree").arrived(message.id, message.sender_id, M.current ~= nil and M.current.key == key)   -- the core tells a replacement of a deleted message by its ids
    return true
end

--- The cache of `conversation` is behind when the sidebar knows a newer message, or more unread than the cache shows.
function M.cache_behind(conversation, shown)
    local last = shown.messages[#shown.messages]
    if (conversation.newest_id or 0) > (last and last.id or 0) then
        return true
    end
    local n = 0
    for _ in pairs(shown.unread) do
        n = n + 1
    end
    return (conversation.n_unread or 0) > n
end

--- Fetch only the messages after the newest cached one, ahead of every other queued call, and render them on arrival.
function M.fetch_newer(conversation)
    local buf = M.bufs[conversation.key]
    local shown = valid(buf) and M.shown[buf]
    if not shown or loading[buf] then
        return M.load(conversation)
    end
    local last = shown.messages[#shown.messages]
    local narrow = conversation.stream_id
            and { { operator = "channel", operand = conversation.stream_id }, { operator = "topic", operand = conversation.topic } }
        or { { operator = "dm", operand = conversation.user_ids } }
    local began = vim.uv.now()
    loading[buf] = true
    api.request("GET", "/messages", { narrow = narrow, anchor = last and last.id or "newest", include_anchor = false, num_before = 0, num_after = config.n_shown, apply_markdown = false }, function(err, reply)
        loading[buf] = nil
        voice.log("conversation: newer messages of %s in %d ms (%d)", conversation.key, vim.uv.now() - began, err and 0 or #reply.messages)
        if err or not valid(buf) then
            return M.load(conversation)   -- keeps the indicator until its answer
        end
        M.stop_waiting(buf)
        -- 🧑 2026-12-03 "sending now duplicates what I send in display": the event of the sent message can land while this fetch is in flight,
        -- so a message already shown is never added twice
        local merged = vim.list_slice(M.shown[buf].messages)
        local have = {}
        for _, message in ipairs(merged) do have[message.id] = true end
        for _, message in ipairs(reply.messages) do
            if not have[message.id] then
                have[message.id] = true
                merged[#merged + 1] = message
            end
        end
        apply(conversation, buf, merged, nil, #vim.fn.win_findbuf(buf) == 0)
        if pending[buf] then
            pending[buf] = nil
            M.load(conversation)
        end
    end, nil, true)
end

--- The key of the conversation `message` belongs to.
function M.key_of(message)
    if message.type == "stream" then
        return message.stream_id .. "/" .. tostring(message.subject):lower()
    elseif type(message.display_recipient) == "table" then
        local ids = {}
        for _, user in ipairs(message.display_recipient) do
            ids[#ids + 1] = user.id
        end
        table.sort(ids)
        return table.concat(ids, ",")
    end
end

--- Reload the displayed conversation `message` belongs to, if any (does not wait for the sidebar's snapshot).
function M.load_for(message)
    local key = M.key_of(message)
    local buf = key and M.bufs[key]
    if valid(buf) and #vim.fn.win_findbuf(buf) > 0 then
        local conversation = M.convs[key]
        if conversation then
            M.load(conversation)
        end
    end
end

--- Reload each displayed conversation whose newest message in `conversations` is not the one shown.
function M.reload_changed(conversations)
    for _, conversation in ipairs(conversations) do
        local buf = M.bufs[conversation.key]
        if valid(buf) and conversation.newest_id and #vim.fn.win_findbuf(buf) > 0 and vim.b[buf].zulip_newest_id ~= conversation.newest_id then
            M.load(conversation)
        end
    end
end

--- Send the compose buffer `buf`, then close it and reload the conversation. The voice core's queue (`outbox.lua`) decides when to post, check or wait.
local function send(buf)
    -- 🧑 2026-12-01 "the message got stuck in the input box and could not send when pressing enter": the buffer variable was nil (conversation.lua:454);
    -- the Lua-side map is the source, then the registered compose buffers, then the conversation open.
    local conversation = M.compose_of[buf] or vim.b[buf].zulip_conversation
    if not conversation then
        for key, compose_buf in pairs(M.composes) do
            if compose_buf == buf then conversation = M.convs[key] end
        end
    end
    -- 🧑 2026-12-02 "It mismatches which agent it displays versus which agent I'm sending to": never guess the target from the conversation open now
    if not conversation then
        return fail("no conversation for this compose buffer")
    end
    local content = vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n"))
    if content == "" then
        return fail("nothing to send")
    end
    if vim.b[buf].zulip_sending then
        return fail("still sending")
    end
    local loaded, load_err = pcall(require("zulip.core").lib)
    if not loaded then
        return fail(load_err)
    end
    -- read_by_sender: a message posted through the API is otherwise unread for its own sender, which kept threads unread in the web app (633 such messages, 2026-11-29)
    local params = conversation.stream_id
            and { type = "stream", to = conversation.stream_id, topic = conversation.topic, content = content, read_by_sender = true }
        or { type = "direct", to = conversation.user_ids, content = content, read_by_sender = true }
    -- 🧑 2026-12-03 "I press send and it just hangs ... should just be async": at once the compose box goes away and the text shows in the conversation as
    -- "sending…"; the post goes ahead of every queued call; the outcome only changes that mark.
    local echo = { content = content, status = "sending" }
    local rejected, started = false, vim.uv.now()
    local item = { id = tostring(os.time()) .. "-" .. tostring(vim.uv.hrtime()), params = params, name = conversation.name }
    local function redraw()
        if M.bufs[conversation.key] and echo.shown then M.draw_echo(M.bufs[conversation.key], conversation.key) end
    end
    item.on_state = function(it, state)
        if state == "refused-duplicate" then
            rejected = true
            return fail("the same message was just sent; not sending it twice")
        elseif state == "sending" then
            echo.status = "sending"
            redraw()
        elseif state == "queued" then -- no answer: it waits, and is looked for on the server before it is posted again
            echo.status = "queued"
            redraw()
            if not it.told then
                it.told = true
                vim.notify("zulip: no connection; " .. conversation.name .. " message queued, sent when the connection is back")
            end
        elseif state == "sent" then
            voice.log("send: %s: total %d ms (sent)", conversation.key, vim.uv.now() - started)
            M.drop_echo(conversation.key, echo)
            if valid(M.bufs[conversation.key]) then
                M.fetch_newer(conversation)
            end
        elseif state == "failed" and it.fatal then -- the server refused it: the text comes back in a compose box to retry
            M.drop_echo(conversation.key, echo)
            require("zulip.outbox").cancel(it.id)
            -- a voice reply never comes back as text in the box: the next reply would start with it (`reply.base`) and send it again
            if not (require("zulip.handsfree").reply or voice.session) then
                M.compose(conversation, vim.split(content, "\n"))
            end
            fail(it.err or "not sent")
        end
    end
    vim.b[buf].zulip_sending = true
    require("zulip.outbox").submit(item, true)
    if rejected then
        vim.b[buf].zulip_sending = nil
        return
    end
    echo.shown = true
    M.echoes[conversation.key] = M.echoes[conversation.key] or {}
    table.insert(M.echoes[conversation.key], echo)
    local shown_buf = M.bufs[conversation.key]
    if shown_buf then
        M.draw_echo(shown_buf, conversation.key)
    end
    vim.schedule(function()
        if valid(buf) then
            -- closing the compose window changes the layout: the conversation windows keep their cursor and top line
            local kept = {}
            for _, win in ipairs(shown_buf and vim.fn.win_findbuf(shown_buf) or {}) do
                kept[win] = vim.api.nvim_win_call(win, vim.fn.winsaveview)
            end
            vim.api.nvim_buf_delete(buf, { force = true })
            for win, view in pairs(kept) do
                if vim.api.nvim_win_is_valid(win) then
                    pcall(vim.api.nvim_win_call, win, function() vim.fn.winrestview(view) end)
                end
            end
        end
    end)
end

--- The server answered: what waited for the connection goes out.
function M.outbox_flush() require("zulip.outbox").online() end
--- Queues a ready message `{ params, name }` without a compose box (tests and tools); the same text to the same thread within 120 s is queued once.
function M.outbox_add(item)
    local outbox = require("zulip.outbox")
    outbox.submit({ id = tostring(os.time()) .. "-" .. tostring(vim.uv.hrtime()), params = item.params, name = item.name, on_state = outbox.on_restored }, true)
end
--- How many messages wait in the outbox.
function M.outbox_count() return require("zulip.outbox").count() end
--- Stop the outbox timer (a reload).
function M.shutdown() require("zulip.outbox").shutdown() end

--- Open the compose buffer of `conversation` below, with `quoted` lines appended.
function M.compose(conversation, quoted)
    local buf = M.composes[conversation.key]
    if not valid(buf) then
        buf = vim.api.nvim_create_buf(false, false)
        M.composes[conversation.key] = buf
        vim.api.nvim_buf_set_name(buf, "zulip-compose://" .. conversation.key .. " " .. conversation.name)
        vim.bo[buf].buftype = "acwrite"
        vim.bo[buf].filetype = "markdown"
        vim.b[buf].zulip_conversation = conversation
        M.compose_of[buf] = conversation
        vim.api.nvim_create_autocmd("BufWriteCmd", {
            buffer = buf,
            callback = function()
                send(buf)
            end,
        })
        vim.keymap.set("n", "<CR>", function()
            if voice.session then
                voice.send_when_done()
            else
                vim.cmd.write()
            end
        end, { buffer = buf, desc = "Send (while dictating: stop, wait for the text, then send)" })
        vim.api.nvim_create_autocmd("BufWinEnter", {
            buffer = buf,
            callback = function()
                voice.idle_bar(vim.api.nvim_get_current_win())
            end,
        })
        if config.voice.keys.compose_dictate then
            vim.keymap.set("n", config.voice.keys.compose_dictate, function()
                voice.dictate(buf)
            end, { buffer = buf, desc = "Zulip voice: start or stop dictating" })
        end
        if config.voice.keys.interrupt then
            vim.keymap.set("n", config.voice.keys.interrupt, player.stop, { buffer = buf, desc = "Zulip voice: stop reading" })
        end
        vim.api.nvim_buf_create_user_command(buf, "ZulipUpload", function(command)
            M.upload(buf, command.args)
        end, { nargs = 1, complete = "file", desc = "Upload a file and insert its link" })
    end
    local win = vim.fn.bufwinid(buf)
    if win == -1 then
        vim.cmd(("belowright %dsplit"):format(config.compose_height))
        vim.api.nvim_win_set_buf(0, buf)
    else
        vim.api.nvim_set_current_win(win)
    end
    if quoted then
        local empty = vim.api.nvim_buf_line_count(buf) == 1 and vim.api.nvim_buf_get_lines(buf, 0, 1, false)[1] == ""
        vim.api.nvim_buf_set_lines(buf, empty and 0 or -1, -1, false, quoted)
    end
    vim.api.nvim_win_set_cursor(0, { vim.api.nvim_buf_line_count(buf), 0 })
end

--- 🧑 (web) "web interface cannot do uploads", and parity: upload the file `path` and put its link in the compose buffer `buf` at the end.
function M.upload(buf, path)
    path = vim.fn.expand(path)
    if vim.fn.filereadable(path) == 0 then
        return vim.notify("zulip: no such file: " .. path, vim.log.levels.ERROR)
    end
    local name = vim.fn.fnamemodify(path, ":t")
    vim.notify("zulip: uploading " .. name)
    require("zulip.api").request("POST", "/user_uploads", { file = { file = path } }, function(err, reply)
        if err or not reply.url then
            return vim.notify("zulip: upload failed: " .. tostring(err), vim.log.levels.ERROR)
        end
        if not valid(buf) then
            return
        end
        local link = ("[%s](%s)"):format(name, reply.url)
        local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
        local empty = #lines == 1 and lines[1] == ""
        vim.api.nvim_buf_set_lines(buf, empty and 0 or -1, -1, false, { link })
        vim.notify("zulip: uploaded " .. name)
    end, 300)
end

--- The task tag in `word`, such as `nvim_omnigent` in `[nvim_omnigent]` or `nvim_omnigent.md`, or `nil`.
function M.tag(word)
    return word:match("[%w_%-]+%.md") and word:match("([%w_%-]+)%.md") or word:match("^%W*([%w_%-]+)%W*$")
end

--- Open the listed channel topic named `tag`, ignoring case; false when there is none.
local function open_tag(tag)
    local target = tag and vim.iter(require("zulip.sidebar").rows):find(function(conversation)
        return conversation.topic and conversation.topic:lower() == tag:lower()
    end)
    if target then
        M.open(target)
    end
    return target ~= nil
end

--- 🧑 "jump to the conversation on gf on a tag"
--- Open the channel topic named by the tag under the cursor; otherwise run the built-in `gf`.
function M.goto_tag()
    if not open_tag(M.tag(vim.fn.expand("<cWORD>"))) then
        vim.cmd.normal({ "gf", bang = true })
    end
end

-- 🧑 "The agent switching control should also work in nvim"
--- Follow the last `[switch: TASK]` line in the new `messages` of `buf`, in the window showing it:
--- at once, or after the reading in progress ends. An unknown task only warns.
function M.switch_to(buf, messages)
    local task
    for _, message in ipairs(messages) do
        for line in message.content:gmatch("[^\n]+") do
            task = line:match("^%[switch: (.-)%]%s*$") or task
        end
    end
    local win = vim.fn.bufwinid(buf)
    if not task or win == -1 then
        return
    end
    task = vim.trim(task):gsub("%.md$", "")
    player.after_reading(function()
        if vim.api.nvim_win_is_valid(win) then
            vim.api.nvim_set_current_win(win)
            if not open_tag(task) then
                vim.notify("zulip: no conversation for " .. task, vim.log.levels.WARN)
            end
        end
    end)
end

--- Show `conversation` and load its messages:
--- from the sidebar in the window beside it, from elsewhere in the current window.
--- The conversation open now and the one before it (voice "switch back").
M.current, M.previous = nil, nil

M.ctxs = {}   -- conversation key -> its hands-free context (compose buffer, stepping)
M.announce = {}   -- conversation key -> the next decision (see `decide_playback`) says "Now on NAME" in voice control
M.resume_on_load = {}   -- conversation key -> the next load (from an open) may continue a reading cut off there
--- THE conversation the human is on. The display, the playback and the reply target all read it (`M.current`; the hands-free context is `M.context()`), and this is the only
--- place that changes it, for every way of getting there (an open, `:b`, a picker, a window). It is atomic: the previous one is remembered, and
--- playback of any other buffer stops before anything of the new one starts (a held or half-loaded reading of the old thread used to stay `player.run`).
--- 🧑 2026-12-02 "After switching to the work consolidation thread the display showed it, but terminal_viz kept playing and replies still went to terminal_viz".
function M.set_current(conversation)
    if M.current and M.current.key ~= conversation.key then
        M.previous = M.current
    end
    M.current = conversation
    local run = player.run
    if run and run.buf ~= M.bufs[conversation.key] then
        player.stop()
    end
end

--- The hands-free context (compose buffer, stepping) of the conversation that is current now; `nil` before any conversation was opened.
function M.context()
    return M.current and M.ctxs[M.current.key]
end

function M.open(conversation)
    -- 🧑 "make the urgent channels just redirect the human to the real channels": an urgent-channel conversation opens the agent's AMH thread
    if conversation.channel and vim.tbl_contains(config.notify.channels, conversation.channel) and conversation.topic then
        local real = vim.iter(require("zulip.sidebar").rows or {}):find(function(r)
            return r.channel == "AMH" and r.topic and r.topic:lower() == conversation.topic:lower()
        end)
        if real then
            voice.log("conversation: urgent thread %s redirected to %s", conversation.name, real.name)
            -- 🧑 "correctly mark that redirection as already being read, which would make it so that it does not redirect again": the urgent thread counts as read
            if config.mark_read and conversation.stream_id then
                api.request("POST", "/messages/flags/narrow", { anchor = "newest", num_before = 1000, num_after = 0, op = "add", flag = "read",
                    narrow = { { operator = "channel", operand = conversation.stream_id }, { operator = "topic", operand = conversation.topic } } }, function(err)
                    if err then voice.log("conversation: marking %s read failed: %s", conversation.name, err) end
                    vim.schedule(function() pcall(require("zulip.sidebar").refresh) end)
                end)
                conversation.n_unread = 0
            end
            conversation = real
        end
    end
    M.announce[conversation.key] = not M.reopening and not (M.current and M.current.key == conversation.key)   -- only a real switch is announced, not a reload or a reopen of the thread shown
    M.resume_on_load[conversation.key] = true   -- 🧑 2026-12-01 "After switching. If autoplay is on, of course it should automatically play": every open, also one landing back on the same thread
    M.set_current(conversation)
    -- 🧑 URGENT "I presume I'm sending messages to the wrong agents too": the hands-free context was set only when a conversation's buffer was
    -- first made, so after switching back to an existing buffer, voice replies went to the conversation opened last for the first time.
    -- It follows every open now: `M.context()` reads `M.current`, there is no second copy to keep in step.
    local buf = M.bufs[conversation.key]
    if not valid(buf) then
        buf = vim.api.nvim_create_buf(true, true)
        M.bufs[conversation.key] = buf
        M.convs[conversation.key] = conversation
        vim.schedule(function() require("zulip.sidebar").start_events() end) -- live updates need no visible sidebar
        vim.api.nvim_buf_set_name(buf, "zulip://" .. conversation.key .. " " .. conversation.name)
        vim.bo[buf].filetype = "markdown"
        vim.bo[buf].modifiable = false
        vim.b[buf].zulip_conversation = conversation
        vim.keymap.set("n", "<CR>", function()
            M.compose(conversation)
        end, { buffer = buf, desc = "Write a reply" })
        vim.keymap.set("x", "<CR>", function()
            local selection = vim.fn.getregion(vim.fn.getpos("v"), vim.fn.getpos("."), { type = vim.fn.mode() })
            vim.cmd.normal({ vim.keycode("<Esc>"), bang = true })
            M.compose(conversation, M.quote(selection))
        end, { buffer = buf, desc = "Quote the selection into a reply" })
        vim.keymap.set("n", "gf", M.goto_tag, { buffer = buf, desc = "Open the conversation of the tag under the cursor" })
        vim.keymap.set("n", "p", viz.toggle, { buffer = buf, desc = "Show or hide previews" })
        vim.keymap.set("n", "gx", viz.open, { buffer = buf, desc = "Open the upload on this line" })
        local keys = config.voice.keys
        local handsfree_ctx
        handsfree_ctx = {
            step = function(unit, delta)
                step(buf, conversation, unit, delta)
            end,
            prev_message = function() M.prev_message(buf, conversation) end,
            last_message = function() M.last_message(buf, conversation) end,
            compose = function()
                M.compose(conversation)
                return M.composes[conversation.key]
            end,
        }
        M.ctxs[conversation.key] = handsfree_ctx
        -- Frequent actions are single keys; rare ones sit behind `prefix`.
        local actions = {
            { keys.play, "play from the message under the cursor, or pause and resume", function()
                if player.run then
                    player.toggle_pause()
                else
                    speak(buf, conversation)
                end
            end },
            { keys.read, "read from the message under the cursor", function() speak(buf, conversation) end },
            { keys.switch, "switch conversation (search the thread list)", function() require("zulip.switch").run() end },
            { keys.stop, "stop reading", function() player.stop() end },
            { keys.next_chunk, "next chunk", function() step(buf, conversation, "chunk", 1) end },
            { keys.prev_chunk, "previous chunk", function() step(buf, conversation, "chunk", -1) end },
            { keys.next_message, "next message", function() step(buf, conversation, "message", 1) end },
            { keys.prev_message, "previous message (restarts the current one first)", function() step(buf, conversation, "message", -1) end },
            { keys.faster, "faster", function() player.change_speed(0.1) end },
            { keys.slower, "slower", function() player.change_speed(-0.1) end },
            { keys.follow, "toggle keeping the spoken chunk in view", player.toggle_follow },
            { keys.dictate, "dictate a reply", function()
                M.compose(conversation)
                voice.dictate(M.composes[conversation.key])
            end },
            { keys.handsfree, "toggle hands-free voice control", function() require("zulip.handsfree").toggle(handsfree_ctx) end },
        }
        local rare = {
            { keys.autoplay, "toggle reading unread messages aloud", "<Cmd>ZulipAutoplay<CR>" },
            { keys.check, "test player, microphone and service", voice.check },
            { keys.log, "send the voice log to the server", voice.send_log },
            { keys.device, "choose the microphone", function() voice.choose_device() end },
            { keys.switch_back, "switch back to the previous conversation", function() require("zulip.handsfree").switch_back() end },
            { keys.next_unread, "next conversation with unread messages", function() require("zulip.handsfree").next_unread() end },
        }
        for _, action in ipairs(actions) do
            if action[1] then
                vim.keymap.set("n", action[1], action[3], { buffer = buf, desc = "Zulip voice: " .. action[2] })
            end
        end
        for _, action in ipairs(rare) do
            if action[1] then
                vim.keymap.set("n", keys.prefix .. action[1], action[3], { buffer = buf, desc = "Zulip voice: " .. action[2] })
            end
        end
        local state = require("zulip.state")
        if state.handsfree and not require("zulip.handsfree").on then
            state.handsfree = false
            vim.schedule(function()
                require("zulip.handsfree").toggle(handsfree_ctx)
            end)
        end
        pcall(function()
            require("which-key").add({ { keys.prefix, group = "Zulip voice (rare)", buffer = buf } })
        end)
        if keys.interrupt then
            vim.keymap.set("n", keys.interrupt, player.stop, { buffer = buf, desc = "Zulip voice: stop reading" })
        end
        player.attach(buf)
        vim.keymap.set("n", "R", function()
            M.load(conversation)
        end, { buffer = buf, desc = "Reload" })
        -- 🧑 "fix the problem where using buffer switching lands me at the top of each buffer instead of where I was": a reload while the buffer was
        -- hidden (a reply arriving after you switched away) replaces every line, which resets Neovim's remembered cursor to the top. Coming back
        -- to the buffer by any means (:b, :bnext, a picker, <C-^>) now restores the spot saved when you left it.
        local function floating(win)
            return vim.api.nvim_win_get_config(win).relative ~= ""
        end
        -- 🧑 2026-12-02 "It mismatches which agent it displays versus which agent I'm sending to": entering this conversation by any means (:b, a picker, a window)
        -- makes it the current one, so voice replies and commands go to the agent shown, not to the one last opened through the plugin
        vim.api.nvim_create_autocmd("BufEnter", {
            buffer = buf,
            callback = function()
                if floating(vim.api.nvim_get_current_win()) or (M.current and M.current.key == conversation.key) then
                    return
                end
                voice.log("conversation: entered %s by hand: it is the current conversation now", conversation.key)
                M.set_current(conversation)
            end,
        })
        vim.api.nvim_create_autocmd("BufWinEnter", {
            buffer = buf,
            callback = function()
                local win = vim.api.nvim_get_current_win()
                if M.entering[buf] ~= win and not floating(win) then
                    restore_left(buf, conversation.key, win)
                    -- fzf-lua's buffer picker runs `:buffer N` and then sets the cursor to the line Neovim remembers for the buffer,
                    -- which a reload while hidden reset to 1; so after the switch finishes, a cursor left on line 1 is put back again
                    vim.schedule(function()
                        if vim.api.nvim_win_is_valid(win) and vim.api.nvim_win_get_buf(win) == buf and vim.api.nvim_win_get_cursor(win)[1] == 1 then
                            restore_left(buf, conversation.key, win)
                        end
                    end)
                end
            end,
        })
        -- 🧑 switching with fzf-lua still landed at the top: its buffer previewer shows this buffer in a floating window at line 1, and that
        -- window's position overwrote the saved spot. Only normal (non-floating) windows save or restore the spot.
        vim.api.nvim_create_autocmd({ "BufLeave", "BufWinLeave" }, {
            buffer = buf,
            callback = function()
                local shown = M.shown[buf]
                if shown and vim.api.nvim_get_current_buf() == buf and not floating(0) then
                    local view = vim.fn.winsaveview()
                    M.left[conversation.key] = {
                        lnum = view.lnum,
                        topline = view.topline,
                        at = M.span_at(shown.spans, view.lnum),
                        top = M.span_at(shown.spans, view.topline),
                    }
                end
            end,
        })
        vim.api.nvim_create_autocmd("CursorMoved", {
            buffer = buf,
            callback = function()
                M.mark_seen(buf, vim.api.nvim_get_current_win())
            end,
        })
    end
    if vim.bo.filetype == "zulip" then
        local sidebar = vim.api.nvim_get_current_win()
        vim.cmd("wincmd p")
        if vim.api.nvim_get_current_win() == sidebar then
            vim.cmd("rightbelow vertical new")
            vim.api.nvim_win_set_width(sidebar, config.sidebar_width)
        end
    end
    vim.api.nvim_win_set_buf(0, buf)
    M.entering[buf] = vim.api.nvim_get_current_win()
    -- 🧑 2026-12-02 "switching is slower than the web app": the web app shows and plays from its cache and refreshes behind; so do we.
    -- The buffer already holds the last render; what to play is decided now from the cached messages, and the fetch only refreshes.
    local cached = M.shown[buf]
    if cached and api.account then
        local started = vim.uv.hrtime()
        M.decide_playback(buf, conversation, vim.tbl_filter(function(message)
            return cached.unread[message.id] and message.sender_id ~= api.account.user_id
        end, cached.messages))
        voice.log("conversation: open-to-render, switched to %s from cache in %.1f ms (no fetch waited for)", conversation.key, (vim.uv.hrtime() - started) / 1e6)
    end
    if cached and api.account and not M.cache_behind(conversation, cached) then
        return -- events keep the cache current (`on_message`): nothing to fetch
    end
    M.start_waiting(buf)   -- until the fetch answers (also on failure: the callbacks clear it)
    if cached and api.account then
        return M.fetch_newer(conversation)
    end
    M.load(conversation)
end

return M
