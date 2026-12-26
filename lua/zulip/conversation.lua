--- One conversation: a Markdown buffer of its messages, and a compose buffer for the reply.
local api = require("zulip.api")
local config = require("zulip.config")
local loading, pending, retries = {}, {}, {}
local viz = require("zulip.viz")
local voice = require("zulip.voice")
local player = require("zulip.player")
local reads = require("zulip.reads")
local nav = require("zulip.nav")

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
    -- which lines are footers is the core's rule (`core/src/chunk.rs`), the same as what the web app folds and never speaks
    for _, range in ipairs(voice.footer_ranges(lines)) do
        for row = range.first, range.last do
            if vim.trim(lines[row] or "") ~= "" then
                vim.api.nvim_buf_set_extmark(buf, ns, row + offset - 1, 0, { end_row = row + offset, hl_group = "Comment", hl_eol = true })
            end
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

--- Read flags go out when the voice core says (`reads.lua`, core `read.rs`): one queue, batched, retried; this sends what waits now.
function M.flush_read() reads.flush() end

-- 🧑 "mark messages as read after cursor go pass it"
--- Mark read, when `config.mark_read`, each unread message of `buf` whose last row the cursor in `win` has moved below (the core decides: `reads.lua`).
function M.mark_seen(buf, win)
    local shown = M.shown[buf]
    if not (config.mark_read and shown) then
        return
    end
    local row, last = vim.api.nvim_win_get_cursor(win)[1], nil
    for _, span in ipairs(shown.spans) do
        if span.last < row and shown.unread[span.id] then last = span.id end
    end
    if last then reads.mark("past", buf, shown, last) end
end

--- Mark read each unread message of `buf` up to `id`, as reading reaches it (forward only).
local function mark_upto(buf, id)
    local shown = M.shown[buf]
    if not (config.mark_read and shown) then
        return
    end
    local last = nil
    for _, message in ipairs(shown.messages) do
        if message.id <= id and shown.unread[message.id] then last = message.id end
    end
    if last then reads.mark("heard", buf, shown, last) end
end

--- Ask the voice core (`nav.lua`) about the reading of `conversation` (buffer `buf`), its messages told first. `head`: see `nav.ask`.
local function ask(buf, conversation, head)
    nav.messages(conversation.key, M.shown[buf])
    return nav.ask(conversation.key, head)
end

--- Carry out the core's answer `o` for `conversation` (buffer `buf`): play its queue, or show a skip's target, or say why nothing plays (`quiet`: say nothing).
--- `forward`: unused since the core reads the earlier unread messages when a chunk starts (`reads.started`). Returns whether a reading started.
local skip_timer
local function carry_out(buf, conversation, o, forward, quiet)
    if o.play and skip_timer then skip_timer:stop() end
    local shown = M.shown[buf]
    if o.hand and #o.hand > 0 and shown then reads.mark("hand", buf, shown, math.max(unpack(o.hand))) end
    if o.heard and #o.heard > 0 and config.mark_read and shown then
        for _, id in ipairs(o.heard) do reads.mark("heard", buf, shown, id) end
    end
    if o.play and shown then
        local by_id = {}
        for _, m in ipairs(shown.messages) do by_id[m.id] = m end
        local messages = {}
        for _, e in ipairs(o.play.queue) do messages[#messages + 1] = by_id[e.id] end
        if #messages == 0 then nav.event(conversation.key, "H") return false end   -- not played: the core must not count it as playing
        voice.log("conversation: reading %s from message %d chunk %d%s (%d message(s))", conversation.key, messages[1].id, o.play.queue[1].idx, o.play.seek > 0 and (" +" .. o.play.seek .. " ms") or "", #messages)
        -- a chunk starting reads the earlier unread messages of the thread (the core's `Started`, the web's rule: also for a resume or autoplay)
        player.read(buf, conversation.key, messages, o.play.queue[1].idx, function(done_id) mark_upto(buf, done_id) end,
            function(id) if config.mark_read and M.shown[buf] then reads.started(buf, M.shown[buf], id) end end)
        return true
    end
    if o.target then   -- taps in quick succession: the target moves at once, the last one plays when they stop (one timer: a new tap restarts it)
        skip_timer = skip_timer or vim.uv.new_timer()
        skip_timer:stop()
        skip_timer:start(o.target.ms, 0, vim.schedule_wrap(function()
            if M.bufs[conversation.key] == buf and valid(buf) then carry_out(buf, conversation, ask(buf, conversation, "U"), true) end
        end))
        return false
    end
    if quiet then return false end
    if o.end_ then
        player.stop()
        vim.notify("zulip voice: end of messages")
    elseif o.no_earlier then fail("no earlier message")
    elseif o.nothing then fail("no message from others to read here") end
    return false
end

--- Read aloud from chunk `idx` (0-based) of message `id` in `buf` (`conversation`), through the later messages of others (the core's queue).
local function read_from(buf, conversation, id, idx)
    return carry_out(buf, conversation, ask(buf, conversation, ("F %d %d"):format(id, idx)), true)
end

--- Whether the human is speaking an input (or a command): no key starts a reading then, as in the web app (playtest 2026-12-23: the read key queued one that played after it).
local function speaking_now()
    if not (voice.session or require("zulip.handsfree").reply) then return false end
    vim.notify("zulip voice: not while you speak: end the input first")
    return true
end

--- Read aloud from the message under the cursor of `buf`; `here`: from the part of it under the cursor.
local function speak(buf, conversation, here)
    local shown = M.shown[buf]
    local cursor = vim.api.nvim_win_get_cursor(0)
    local at = shown and M.span_at(shown.spans, cursor[1])
    if not at then
        return fail("no message here")
    end
    local message = here and vim.iter(shown.messages):find(function(m) return m.id == at.id end)
    local idx = 0
    if message then
        local first, newest = at.first, shown.spans[#shown.spans] == at   -- `first`: the row (0-based) of the content's first line, below the header
        idx = player.chunk_at(vim.api.nvim_buf_get_lines(buf, first, -1, false), message, cursor[1] - 1 - first, cursor[2], newest)
    end
    read_from(buf, conversation, at.id, idx)
end

--- Continue the reading of `conversation` (buffer `buf`) where it stopped, if it stopped before the end (the core keeps where). Returns whether it started.
function M.resume_reading(buf, conversation)
    if not M.shown[buf] or player.run or voice.session then
        return false
    end
    return carry_out(buf, conversation, ask(buf, conversation, "C"), false, true)
end

--- Start what autoplay reads in `buf` (`conversation`): a reading cut off mid-way, else the unread messages of others past the newest heard (the core's rule). Returns whether there was one.
--- The core's `Play` when nothing is loaded and no reading of this thread was cut off (a switch made in command mode starts none).
function M.read_unread(buf, conversation)
    if not M.shown[buf] or player.run or voice.session then return false end
    return carry_out(buf, conversation, ask(buf, conversation, "A"), false, true)
end

--- The message under the cursor of the window showing `buf`, if any (where the human is when nothing was heard).
local function anchor(buf)
    local shown = M.shown[buf]
    local win = vim.fn.bufwinid(buf)
    local at = shown and win ~= -1 and M.span_at(shown.spans, vim.api.nvim_win_get_cursor(win)[1])
    return at and tostring(at.id) or "-"
end

--- Move `delta` (+1, -1, or 0: again) by `unit` (`chunk` or `message`), `count` times; `restart`: back first restarts a chunk or message heard a while (the keyboard; the voice's
--- "previous message" goes to the message before). Where it goes is the core's (`plan.rs` `jump`), from the chunk playing, else the chunk heard last, else the cursor.
local function step(buf, conversation, unit, delta, count, restart)
    if not M.shown[buf] then return fail("no message here") end
    if player.run and player.paused() then player.toggle_pause() end
    local o = ask(buf, conversation, ("N %d %d %d %d %s 0"):format(unit == "message" and 1 or 0, delta, count or 1, restart == false and 0 or 1, anchor(buf)))
    carry_out(buf, conversation, o, true)
end

--- By voice, "previous message": the start of the message before the one being read, whatever chunk is playing (the web app's rule; the keyboard's `step` restarts the current one first).
function M.prev_message(buf, conversation, count) step(buf, conversation, "message", -1, count, false) end

--- By voice, "latest message": read the newest message from others, from its start.
function M.last_message(buf, conversation) carry_out(buf, conversation, ask(buf, conversation, "L"), true) end

--- By voice, "restart": the message being read (or heard last) from its start.
function M.restart_message(buf, conversation) carry_out(buf, conversation, ask(buf, conversation, "G"), false) end

--- Each of `lines` as a Markdown quote, then an empty line to write on.
function M.quote(lines)
    local quoted = vim.tbl_map(function(line)
        return line == "" and ">" or "> " .. line
    end, lines)
    quoted[#quoted + 1] = ""
    return quoted
end

--- What to play after a switch to `conversation` (buffer `buf`), given its unread messages from others. The rule is the voice core's (`app.rs` `after_switch`,
--- 🧑 2026-12-13): a reading of this thread cut off earlier goes on; else the unread play; else "nothing new". Runs once per open (`resume_on_load`),
--- from the cached messages when the buffer was shown before, else when the first load arrives; later loads only add new unread (`player.autoplay`).
function M.decide_playback(buf, conversation, unread_others)
    local hf = require("zulip.handsfree")
    local here = M.resume_on_load[conversation.key] and M.current and M.current.key == conversation.key
    if not here then
        player.autoplay(buf, conversation.key, unread_others, function(id) mark_upto(buf, id) end, function() M.read_unread(buf, conversation) end)
        M.announce[conversation.key] = nil
        return
    end
    M.resume_on_load[conversation.key] = nil
    -- 🧑 2026-12-02 "in voice control mode the plugin doesn't say which agent it switched to": "Now on NAME", queued in the audio actor
    local announced = #unread_others == 0 and M.announce[conversation.key] and hf.on and not voice.session and not hf.reply
    if announced then
        local name = conversation.topic or conversation.name
        if not hf.announce(name) then voice.say("Now on " .. name) end
    end
    M.announce[conversation.key] = nil
    local run = player.run
    local bits = (config.voice.autoplay and 1 or 0) + ((voice.session or hf.reply) and 2 or 0) + ((run and run.buf == buf) and 4 or 0) + (#unread_others > 0 and 8 or 0)
    local what = require("zulip.core").lib().app_after_switch(bits)
    -- 2 and 3: a reading cut off here earlier (the core's "C", even in a message already read) goes on first; else the unread through `player.autoplay`,
    -- which waits for the sound queue (a direct start cut the "Now on NAME" of a switch command: e2e relay_*_local_voice)
    if what == 1 then
        player.continue()
    elseif what == 2 then
        if not M.resume_reading(buf, conversation) then
            player.autoplay(buf, conversation.key, unread_others, function(id) mark_upto(buf, id) end, function() M.read_unread(buf, conversation) end)
        end
    elseif what == 3 and not M.resume_reading(buf, conversation) and not announced then
        voice.earcon("nothing")
        voice.log("conversation: switched to %s: nothing to play", conversation.key)
        vim.notify("zulip: nothing new to play here")
    end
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
    -- which messages are new since the last view is the core's (`reads::reload`): none on a first view
    local reposted, new = {}, {}
    do
        local function ids(list) return vim.tbl_map(function(m) return m.id end, list) end
        local _, arrived = reads.reload(before and ids(before.messages) or nil, ids(messages), nil)
        for _, id in ipairs(arrived) do new[id] = true end
    end
    -- 🧑 "Don't show messages I sent as unread"
    for _, message in ipairs(messages) do
        if not vim.list_contains(message.flags, "read") and not (api.account and message.sender_id == api.account.user_id) then
            -- 🧑 2026-12-10 "the agent's message that previously played gets played again": a new message the core counts as the repost of a heard one is read already
            if new[message.id] and reads.arrived_new(buf, message) then
                reposted[#reposted + 1] = message.id
                message.flags = vim.list_extend(vim.list_slice(message.flags or {}), { "read" })
            else
                unread[#unread + 1] = message.id
                unread_set[message.id] = true
            end
        end
    end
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

--- What the human waits for shows at once: "loading…" at the end of the buffer (the buffer's own text when it is empty). `M.stop_waiting(buf)` removes it when the fetch answers.
--- No sound: 🧑 "[Neovim] would play the loading sound when switching threads even when voice control is off". Fetching a thread is not loading audio (nothing may be read);
--- the waiting sound is the voice core's, after the player reports its audio loading (`handsfree.loading`).
local ns_wait = vim.api.nvim_create_namespace("zulip_loading")
local waits = {}
function M.stop_waiting(buf)
    local w = waits[buf]
    waits[buf] = nil
    if not w then return end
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
        -- 🧑 2026-12-19 "replay the previous message ... when the connection is unstable": a message deleted while the event queue was lost is gone from the history;
        -- which shown ones are gone is the core's (`reads::reload`, the web's rule), and its replacement then counts read
        local shown = M.shown[buf]
        if shown and #reply.messages > 0 then
            local function ids(list) return vim.tbl_map(function(m) return m.id end, list) end
            local vanished = reads.reload(ids(without_deleted(shown.messages)), ids(reply.messages), reply.found_oldest and 0 or reply.messages[1].id)
            if #vanished > 0 then
                voice.log("conversation: %d message(s) of %s gone from the server (deletion missed)", #vanished, conversation.key)
                M.on_delete(vanished, true)
            end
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
--- `vanished`: found gone on a reload, the deletion event missed (the core matches the replacement whenever it came).
function M.on_delete(ids, vanished)
    local touched = {}
    for _, id in ipairs(ids) do M.deleted[id] = true end
    for key, buf in pairs(M.bufs) do
        local shown = valid(buf) and M.shown[buf]
        local conversation = M.convs[key]
        if shown and conversation then
            local kept = without_deleted(shown.messages)
            if #kept ~= #shown.messages then
                touched[#touched + 1] = key
                for _, id in ipairs(ids) do nav.event(key, "D " .. id) end   -- a position on it moves on (the core's)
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
                for _, m in ipairs(gone) do (vanished and reads.vanished or reads.deleted)(buf, shown, m.id) end   -- the core flags a replacement already here
                apply(conversation, buf, kept, nil, #vim.fn.win_findbuf(buf) == 0)
            end
        end
    end
    return touched
end

--- Read message `id` of `conversation` from chunk `idx` (the last chunk of it when the message is shorter), then the messages after it: what the core's `read_from` asks.
function M.read_message_from(conversation, id, idx)
    local buf = M.bufs[conversation.key]
    if not (buf and valid(buf) and M.shown[buf]) or player.run or not vim.iter(M.shown[buf].messages):find(function(m) return m.id == id end) then
        voice.log("conversation: cannot read message %d of %s from chunk %d", id, conversation.key, idx)
        return false
    end
    voice.log("conversation: reading message %d from chunk %d (the core clamps it to the message)", id, idx)
    return carry_out(buf, conversation, ask(buf, conversation, ("F %d %d"):format(id, idx)), false, true)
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
                require("zulip.player").edited(buf, event.message_id, function() M.read_message_from(conversation, event.message_id, 0) end)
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
    require("zulip.handsfree").arrived(message.id, message.sender_id, M.current ~= nil and M.current.key == key, api.account ~= nil and message.sender_id == api.account.user_id)   -- the core tells a replacement of a deleted message by its ids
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
    if content:find("[\29-\31]") or (conversation.topic or ""):find("[\29-\31]") then
        return fail("cannot send ASCII 29–31 (outbox separators) in the message or topic")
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
                M.compose(conversation, vim.split(content, "\n"), true)
            end
            fail(it.err or "not sent")
        end
    end
    vim.b[buf].zulip_sending = true
    -- never refused as a repeat: the same short answer to two questions was reported as sent and never posted (playtest 2026-12-23); a reply goes once by the core's ledger,
    -- a typed message by `zulip_sending` and the emptied box
    local err = require("zulip.outbox").submit(item, false)
    if rejected or err then
        vim.b[buf].zulip_sending = nil
        if err then return fail("cannot save reply: " .. tostring(err)) end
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
    local err = outbox.submit({ id = tostring(os.time()) .. "-" .. tostring(vim.uv.hrtime()), params = item.params, name = item.name, on_state = outbox.on_restored }, true)
    if err then return fail("cannot save reply: " .. tostring(err)) end
end
--- How many messages wait in the outbox.
function M.outbox_count() return require("zulip.outbox").count() end
--- Stop the outbox timer (a reload).
function M.shutdown() require("zulip.outbox").shutdown() end

--- Open the compose buffer of `conversation` below, with `quoted` lines appended.
function M.compose(conversation, quoted, refused, separate)
    local buf = M.composes[conversation.key]
    separate = separate or (refused and valid(buf))
    local previous = vim.api.nvim_get_current_win()
    if separate then buf = nil end
    if not valid(buf) then
        buf = vim.api.nvim_create_buf(false, false)
        if not separate then M.composes[conversation.key] = buf end
        local suffix = separate and (" (not sent " .. buf .. ")") or ""
        vim.api.nvim_buf_set_name(buf, "zulip-compose://" .. conversation.key .. " " .. conversation.name .. suffix)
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
    if refused and M.compose_of[vim.api.nvim_win_get_buf(previous)] then
        vim.api.nvim_set_current_win(previous)
    end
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
    local word = vim.fn.expand("<cWORD>")
    local tag, win = M.tag(word), vim.api.nvim_get_current_win()
    if open_tag(tag) or pcall(vim.cmd.normal, { "gf", bang = true }) then
        return
    end
    local function missing()
        vim.notify(("zulip: no topic or file named %s"):format(tag or word), vim.log.levels.WARN)
    end
    if not tag then
        return missing()
    end
    require("zulip.sidebar").find_or_fetch(function()
        -- the human may have moved on while the topics were fetched
        return vim.api.nvim_get_current_win() ~= win or open_tag(tag)
    end, missing)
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
            require("zulip.sidebar").find_or_fetch(function()
                return vim.api.nvim_get_current_win() ~= win or open_tag(task)
            end, function()
                vim.notify("zulip: no conversation for " .. task, vim.log.levels.WARN)
            end)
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
    do
        local real = require("zulip.handsfree").redirect(conversation)   -- the core's choice (`redirect_of`)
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
            step = function(unit, delta, count) step(buf, conversation, unit, delta, count) end,
            prev_message = function(count) M.prev_message(buf, conversation, count) end,
            last_message = function() M.last_message(buf, conversation) end,
            restart_message = function() M.restart_message(buf, conversation) end,
            compose = function()
                M.compose(conversation)
                return M.composes[conversation.key]
            end,
        }
        M.ctxs[conversation.key] = handsfree_ctx
        -- Frequent actions are single keys; rare ones sit behind `prefix`.
        local actions = {
            { keys.play, "play from the cursor, or pause and resume", function()
                if player.run then
                    if player.paused() and speaking_now() then return end
                    player.toggle_pause()
                    require("zulip.handsfree").human_pause(player.paused())
                elseif not speaking_now() then
                    speak(buf, conversation, true)
                end
            end },
            { keys.read, "read the message under the cursor from its start", function() if not speaking_now() then speak(buf, conversation) end end },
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
