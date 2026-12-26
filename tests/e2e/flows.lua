--- The human's daily flows as end-to-end scenarios. Each is `function(e2e)` and states the observable timeline it expects; `run.lua NAME` runs one.
--- Timeline entries (`e2e.events(src, ev)`): `zulip` post/flags/agent_post/delete/edit, `wtts` spoken, `play` play_start/play_end/play_cut (`rate` 24000: speech, 16000: a tone),
--- `plugin` earcon (the tone's name), `wstt` record_start/record_died. `at` is in ms since the start.
local S = {}

local function queue_path(e2e)
    local api = require("zulip.api")
    api.connect(require("zulip.config").zuliprc, function(err) assert(not err, err) end)
    e2e.wait("connected", function() return api.account ~= nil end)
    return require("zulip.outbox_store").path()
end

function S.writer_takeover(e2e)
    vim.env.E2E_DELAY_ACK_TOPIC = "run3-2"
    local w = e2e.start()
    local path = queue_path(e2e)
    math.randomseed(20261226)
    local children = {}
    local function run(n)
        local dir = vim.fn.tempname()
        vim.fn.mkdir(dir, "p")
        local function signal(name) vim.fn.writefile({}, dir .. "/" .. name) end
        local function barrier(name)
            assert(e2e.wait(name, function()
                for _, child in pairs(children) do
                    if child:is_closing() then error(child:wait().stderr) end
                end
                return #vim.fn.glob(dir .. "/" .. name .. "*", false, true) == n
            end))
        end
        local expected = {}
        for i = 1, n do
            local topic = "run" .. n .. "-" .. i
            w.post(topic, "question")
            expected["answer " .. topic] = topic
            children[i] = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE",
                "-l", "tests/e2e/writer.lua", require("zulip.config").zuliprc, dir, topic })
        end
        barrier("ready")
        w.net(false)
        signal("go")
        barrier("accepted")
        local function kill(i)
            vim.wait(math.random(5, 120))
            children[i]:kill(9)
            assert(children[i]:wait().signal == 9)
        end
        kill(1)
        w.net(true)
        signal("online")
        if n == 3 then
            assert(e2e.wait("server accepted before editor exit", function()
                return #e2e.events("zulip", "post", function(p) return p.topic == vim.env.E2E_DELAY_ACK_TOPIC end) > 0
            end))
            kill(2)
        end
        local function complete()
            local missing = vim.deepcopy(expected)
            for _, post in ipairs(e2e.events("zulip", "post")) do missing[post.content] = nil end
            return not next(missing) and not vim.uv.fs_stat(path)
        end
        e2e.wait("all " .. n .. " accepted drafts posted", complete, 35000)
        signal("stop")
        local result = children[n]:wait(3000)
        e2e.ck("survivor exited", result.code == 0, result.stderr)
        for text, topic in pairs(expected) do
            local posts = e2e.events("zulip", "post", function(p) return p.content == text end)
            e2e.ck(text .. " once to " .. topic, #posts == 1 and posts[1].topic == topic and posts[1].stream == "AMH", posts)
        end
    end
    local ok, err = xpcall(function() run(2) run(3) end, debug.traceback)
    for _, child in pairs(children) do
        if not child:is_closing() then child:kill(9) child:wait() end
    end
    assert(ok, err)
end

local function refused_draft(e2e, restored)
    local w = e2e.start()
    require("zulip.config").voice.autoplay = false
    w.post("alpha", "question")
    if restored then
        w.reject(true)
        local path = queue_path(e2e)
        vim.fn.mkdir(vim.fs.dirname(path), "p")
        local rec = table.concat({ "legacy", "s:10:alpha", "0", (os.time() - 30) * 1000, "1", "reject" }, "\31")
        vim.fn.writefile({ rec }, path, "b")
    end
    e2e.open("alpha")
    local conv = require("zulip.conversation")
    local function draft(text)
        conv.compose(conv.current, { text })
        return vim.api.nvim_get_current_buf()
    end
    local old
    if not restored then
        w.reject(true)
        old = draft("reject")
        vim.cmd.write()
    end
    e2e.wait("pending refusal", function()
        return (not old or not vim.api.nvim_buf_is_valid(old)) and #e2e.events("zulip", "refusing") == 1
    end)
    local fresh = draft("new draft")
    w.reject(false)
    e2e.wait("server refused", function() return conv.outbox_count() == 0 end)
    e2e.ck("new draft unchanged and focused", vim.api.nvim_get_current_buf() == fresh
        and vim.deep_equal(vim.api.nvim_buf_get_lines(fresh, 0, -1, false), { "new draft" }))
    local retry = vim.iter(vim.api.nvim_list_wins()):find(function(win)
        return vim.deep_equal(vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(win), 0, -1, false), { "reject" })
    end)
    e2e.ck("refused draft visible separately", retry ~= nil)
    if retry then
        vim.api.nvim_win_call(retry, function() vim.cmd.write() end)
        e2e.wait("resent", function() return #e2e.events("zulip", "post") > 0 end)
        local post = e2e.events("zulip", "post")[1]
        e2e.ck("original destination and text", post.topic == "alpha" and post.content == "reject")
    end
end

function S.refused_draft(e2e) refused_draft(e2e, false) end
function S.refused_restored(e2e) refused_draft(e2e, true) end

function S.outbox_accounts(e2e)
    local w = e2e.start()
    require("zulip.config").voice.autoplay = false
    w.post("alpha", "question")
    e2e.open("alpha")
    local api = require("zulip.api")
    local id = api.account.user_id
    local path = queue_path(e2e)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local rec = table.concat({ "old", "s:10:alpha", "0", (os.time() - 30) * 1000, "1", "private" }, "\31")
    vim.fn.writefile({ rec }, path, "b")
    api.account.user_id = id + 1
    require("zulip.outbox").shutdown()
    package.loaded["zulip.outbox"] = nil
    require("zulip.outbox").online()
    vim.wait(500)
    e2e.ck("another user cannot send this queue", #e2e.events("zulip", "post") == 0 and vim.uv.fs_stat(path))
    require("zulip.outbox").shutdown()
    package.loaded["zulip.outbox"] = nil
    api.account.user_id = id
    require("zulip.outbox").online()
    e2e.wait("owner sent reply", function() return #e2e.events("zulip", "post") == 1 end)
end

function S.outbox_clock_jump(e2e)
    vim.env.E2E_DELAY_ACK_TOPIC = "alpha"
    local w = e2e.start()
    require("zulip.config").voice.autoplay = false
    w.post("alpha", "question")
    e2e.open("alpha")
    require("zulip.outbox").online()
    local now = vim.uv.gettimeofday
    vim.uv.gettimeofday = function()
        local s, us = now()
        return s + 120, us
    end
    vim.cmd("normal \r")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "clock" })
    vim.cmd.write()
    vim.uv.gettimeofday = now
    e2e.wait("accepted", function() return #e2e.events("zulip", "post") == 1 end)
    require("zulip.outbox").shutdown()
    package.loaded["zulip.outbox"] = nil
    local box = require("zulip.outbox")
    box.online()
    e2e.wait("recovered", function() return box.count() == 0 end, 20000)
    e2e.ck("clock jump does not duplicate", #e2e.events("zulip", "post") == 1)
end

function S.outbox_upgrade(e2e)
    local w = e2e.start()
    w.post("alpha", "question")
    local path = vim.fs.joinpath(vim.fn.stdpath("state"), "zulip_outbox2.txt")
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local function reply(id, key, text)
        return table.concat({ id, key, "0", "1000", "1", text }, "\31")
    end
    local lines = vim.split(table.concat({ reply("one", "s:10:alpha", "first\nline"),
        reply("two", "d:42", "second"), "lost", "partial\31s:10:beta" }, "\29"), "\n")
    vim.fn.writefile(lines, path, "b")
    for i = 1, 3 do
        local r = vim.system({ vim.v.progpath, "--headless", "-u", "NONE", "-i", "NONE",
            "-l", "tests/e2e/upgrade.lua", require("zulip.config").zuliprc, tostring(i) }):wait(8000)
        e2e.ck("upgrade run " .. i, r.code == 0, r.stderr)
        e2e.ck("unchanged legacy file", vim.deep_equal(lines, vim.fn.readfile(path, "b")))
        e2e.ck("nothing sent", #e2e.events("zulip", "post") == 0)
    end
end

function S.outbox_legacy_writer(e2e)
    local w = e2e.start()
    require("zulip.config").voice.autoplay = false
    w.post("alpha", "question")
    e2e.open("alpha")
    w.net(false)
    vim.cmd("normal \r")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "answer new" })
    vim.cmd.write()
    local path = queue_path(e2e)
    -- The previous writer truncates its file to the first ID, ignoring locks.
    vim.fn.writefile({ "old" }, vim.fs.joinpath(vim.fn.stdpath("state"), "zulip_outbox2.txt"), "b")
    e2e.ck("new reply survives legacy send", vim.fn.readfile(path, "b")[1]:find("answer new", 1, true))
    w.net(true)
    require("zulip.outbox").online()
end

function S.outbox_damage(e2e)
    local w = e2e.start()
    require("zulip.config").voice.autoplay = false
    w.post("alpha", "question")
    e2e.open("alpha")
    local path = queue_path(e2e)
    local store = require("zulip.outbox_store")
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local rec = table.concat({ "old", "x:10:alpha", "0", (os.time() - 30) * 1000, "1", "private" }, "\31")
    for _, blob in ipairs({ "old", rec, rec:gsub("x:", "s:") .. "\29broken" }) do
        vim.fn.writefile({ blob }, path, "b")
        local restored = false
        local ok = pcall(store.restore, function() restored = true end)
        e2e.ck("reject damaged queue before dispatch", not ok and not restored)
        store.shutdown()
        e2e.ck("never overwrite damaged queue", not pcall(store.persist, "")
            and vim.fn.readfile(path, "b")[1] == blob)
    end
    vim.fn.delete(path)
    vim.cmd("normal \r")
    vim.api.nvim_buf_set_lines(0, 0, -1, false, { "after repair" })
    vim.cmd.write()
    e2e.wait("sent after repair", function() return #e2e.events("zulip", "post") == 1 end)
end

function S.outbox_write_failure(e2e)
    local w = e2e.start()
    require("zulip.config").voice.autoplay = false
    w.post("alpha", "question")
    e2e.open("alpha")
    vim.cmd("normal \r")
    local buf = vim.api.nvim_get_current_buf()
    local path = queue_path(e2e)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    for _, fault in ipairs({ "readonly", "full" }) do
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { fault })
        local write = vim.uv.fs_write
        if fault == "readonly" then
            assert(vim.uv.fs_chmod(vim.fs.dirname(path), 320))
        else
            vim.uv.fs_write = function() return nil, "ENOSPC" end
        end
        local ok = pcall(vim.cmd.write)
        vim.uv.fs_write = write
        assert(vim.uv.fs_chmod(vim.fs.dirname(path), 448))
        e2e.ck(fault .. " leaves editable draft", ok and not vim.b[buf].zulip_sending
            and vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1] == fault)
        e2e.ck(fault .. " leaves no pending send", require("zulip.outbox").count() == 0)
        e2e.ck(fault .. " leaves no temporary files", #vim.fn.glob(path .. ".*", false, true) <= 1)
    end
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "retry" })
    vim.cmd.write()
    e2e.wait("retry sent", function() return #e2e.events("zulip", "post") > 0 end, 2000)
    local posts = e2e.events("zulip", "post")
    e2e.ck("only retry sent", #posts == 1 and posts[1].content == "retry")
end

function S.outbox_separators(e2e)
    local w = e2e.start()
    require("zulip.config").voice.autoplay = false
    w.post("alpha", "question")
    e2e.open("alpha")
    vim.cmd("normal \r")
    local buf = vim.api.nvim_get_current_buf()
    for code = 31, 29, -1 do
        local text = "first" .. string.char(code) .. "end"
        vim.api.nvim_buf_set_lines(buf, 0, -1, false, { text })
        vim.cmd.write()
        local settled = false
        vim.schedule(function() settled = true end)
        e2e.wait("scheduled compose cleanup", function() return settled end)
        e2e.ck("draft with ASCII " .. code .. " stays editable", vim.api.nvim_buf_is_valid(buf)
            and vim.api.nvim_buf_get_lines(buf, 0, -1, false)[1] == text)
        if not vim.api.nvim_buf_is_valid(buf) then return end
    end
    e2e.ck("no partial post", #e2e.events("zulip", "post") == 0)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "corrected" })
    vim.cmd.write()
    e2e.wait("corrected draft posts", function() return #e2e.events("zulip", "post") > 0 end)
    local posts = e2e.events("zulip", "post")
    e2e.ck("only corrected text posted", #posts == 1 and posts[1].content == "corrected")
end

function S.delete_unread(e2e)
    local w = e2e.start()
    require("zulip.config").voice.autoplay = false
    w.post("alpha", "keep")
    local id = w.post("alpha", "remove")
    e2e.open("alpha")
    local sidebar = require("zulip.sidebar")
    sidebar.schedule_refresh()
    w.delete(id)
    e2e.wait("deleted message disappears", function() return not w.shown():find("remove") end)
    e2e.wait("sidebar drops the deleted unread before the normal 30 s refresh", function()
        return sidebar.rows[1].n_unread == 1
    end, 2000)
end

--- A report of `n` paragraphs, each a sentence long enough to be a chunk of its own.
local function report(title, n)
    local out = { "[" .. title .. "] Report" }
    for i = 1, n do out[#out + 1] = ("Paragraph %d of the %s report, long enough to be read as one chunk."):format(i, title) end
    return table.concat(out, "\n\n")
end
local function speech_starts(e2e) return e2e.events("play", "play_start", function(e) return e.rate == 24000 end) end
local function first_after(list, at) return vim.iter(list):find(function(e) return e.at > at end) end
local function flagged(e2e, from, to)
    local ids = {}
    for _, f in ipairs(e2e.events("zulip", "flags", function(e) return e.at >= from and e.at <= to end)) do vim.list_extend(ids, f.ids) end
    return ids
end
local function posts(e2e) return e2e.events("zulip", "post") end

-- 🧑 "After sending a reply, the last message got replaced" (open bug; this must fail until it is fixed).
--- start word, dictate, end word: after the send the own message is posted once, no other message changes or is marked read, and the reading goes on within 1.5 s.
function S.reply_flow(e2e)
    local ids = {}
    local w = e2e.start({ ms_per_char = 25, seed = function(w)
        ids.old = w.post("alpha", report("alpha old", 1), { unread = false })
        ids.one = w.post("alpha", report("alpha one", 3))
        ids.two = w.post("alpha", report("alpha two", 2))
    end })
    e2e.open("alpha")
    e2e.voice_on()
    e2e.wait("reading starts", function() return #speech_starts(e2e) > 0 end)
    vim.wait(700)
    local agent_text = w.shown()
    local before = w.messages()
    local t_start = e2e.now()
    w.reply("please fix the build")
    e2e.wait("the reply is posted", function() return #posts(e2e) > 0 end)
    local sent = posts(e2e)[1]
    vim.wait(1500)
    e2e.ck("one post only", #posts(e2e) == 1, posts(e2e))
    e2e.ck("the post is the reply without the end word, in this thread", sent.content == "please fix the build" and sent.topic == "alpha" and sent.stream == "AMH", sent)
    local after = w.messages()
    e2e.ck("the server holds the old messages unchanged plus the reply", #after == #before + 1 and vim.deep_equal(vim.tbl_map(function(m) return m.content end, vim.list_slice(after, 1, #before)), vim.tbl_map(function(m) return m.content end, before)))
    local shown = w.shown()
    e2e.ck("the agent messages shown are unchanged", shown:sub(1, #agent_text) == agent_text, { before = agent_text, after = shown })
    e2e.ck("the reply is shown once", select(2, shown:gsub("please fix the build", "")) == 1, shown)
    e2e.ck("the end word is not shown", not shown:find("tomato", 1, true))
    e2e.ck("no message is marked read between the start word and 1.2 s after the send", #flagged(e2e, t_start, sent.at + 1200) == 0, flagged(e2e, t_start, sent.at + 1200))
    local resumed = first_after(speech_starts(e2e), sent.at)
    e2e.ck("reading resumes within 1.5 s of the send", resumed and resumed.at - sent.at <= 1500, resumed and (resumed.at - sent.at) or "never")
    e2e.ck("no message is treated as deleted or replaced", not e2e.log_has("being read was deleted") and not e2e.log_has(" replaces "), vim.iter(require("zulip.voice").log_lines()):filter(function(l) return l:find("replac") or l:find("deleted") end):totable())
    e2e.wait("the reading goes on to the end of the last message", function() return require("zulip.player").run == nil and e2e.now() > sent.at + 2000 end, 25000)
    local heard = e2e.events("play", "play_end", function(e) return e.rate == 24000 and e.at > sent.at end)
    e2e.ck("the rest of the cut message and the whole last message were played", #heard >= 2 and heard[#heard].ms >= 2000, heard)
    local marked = flagged(e2e, 0, e2e.now())
    e2e.ck("the old message and the own reply are never marked read", not vim.tbl_contains(marked, ids.old) and not vim.tbl_contains(marked, sent.id), marked)
end


--- 🧑 2026-12-12 "still reads your last reply every time after I reply. Again.": the agent's last message was heard to its end; the human replies. The own message arriving by event
--- must not start a reading: nothing is spoken after the send (the core counts the human's own message as nothing to read).
function S.reply_after_heard_reads_nothing(e2e)
    local w = e2e.start({ ms_per_char = 25, seed = function(w) w.post("alpha", report("alpha last", 1)) end })
    e2e.open("alpha")
    e2e.voice_on()
    e2e.wait("reading starts", function() return #speech_starts(e2e) > 0 end)
    e2e.wait("the reading ended", function() return require("zulip.player").run == nil end, 25000)
    vim.wait(500)
    local heard = #speech_starts(e2e)
    w.reply("thanks")
    e2e.wait("the reply is posted", function() return #posts(e2e) > 0 end)
    vim.wait(4000)
    e2e.ck("one post only", #posts(e2e) == 1, posts(e2e))
    e2e.ck("the reply is shown", w.shown():find("thanks", 1, true) ~= nil, w.shown())
    e2e.ck("nothing is read after the reply", #speech_starts(e2e) == heard, { spoken = e2e.spoken(), log = require("zulip.voice").log_lines() })
end

--- 🧑 2026-12-17 "still reads your last reply every time after I reply. Again." (log oak_dw_mgr_1002): the agent's message is cut mid-way by the start word, a second agent
--- message arrives during the dictation, the reply is sent. The reading goes on from the chunk cut off: the cut message is never read again from its start, nothing is spoken twice.
function S.reply_cut_then_arrival_continues(e2e)
    local w = e2e.start({ ms_per_char = 25, seed = function(w) w.post("alpha", report("alpha one", 4)) end })
    e2e.open("alpha")
    e2e.voice_on()
    -- the reading must be heard, not only synthesized: wtts makes chunks ahead before the voice-on earcon (which holds the reading) has ended, and a start word
    -- in that window cuts the reading before its first audio, so the reply rightly reads it again from chunk 0 (its look-ahead is synthesized twice)
    -- (one that starts together with the voice-on tone is cut by it after some ms and starts again behind it)
    e2e.wait("the reading plays", function()
        local last = e2e.events("play", nil, function(e) return e.rate == 24000 end)
        last = last[#last]
        return last ~= nil and last.ev == "play_start" and e2e.now() > last.at + 300
    end, 15000)
    w.mic("kws", "ATTENTION")
    e2e.wait("the reply opens", function() return require("zulip.handsfree").reply ~= nil end)
    vim.wait(300)
    w.say("attention please go on")
    w.post("alpha", report("alpha two", 1))
    vim.wait(1500)
    w.say("tomato")
    w.mic("kws", "TOMATO")
    vim.wait(500)
    w.commit(0, "please go on tomato")
    e2e.wait("the reply is posted", function() return #posts(e2e) > 0 end)
    local sent = posts(e2e)[1]
    e2e.wait("the reading goes on to the end", function() return require("zulip.player").run == nil and e2e.now() > sent.at + 2000 end, 30000)
    vim.wait(1000)
    local spoken = e2e.spoken()
    local seen, twice = {}, {}
    for _, t in ipairs(spoken) do
        if t:find("Paragraph", 1, true) or t:find("Report", 1, true) then
            if seen[t] then twice[#twice + 1] = t end
            seen[t] = true
        end
    end
    local all = table.concat(spoken, "\n")
    e2e.ck("nothing is spoken twice", #twice == 0, { twice = twice, spoken = spoken, log = require("zulip.voice").log_lines() })
    e2e.ck("the cut message goes on to its end", all:find("Paragraph 4 of the alpha one", 1, true) ~= nil, spoken)
    e2e.ck("the arrived message is read", all:find("alpha two", 1, true) ~= nil, spoken)
end

--- 🧑 2026-12-17 "still reads your last reply every time after I reply. Again." (log oak_dw_mgr_1002, 23:13): the agent's last message was already read; a reading of it was
--- started and cut at once in chunk 0; then the thread got something new to read that nothing played yet (here: autoplay off), so the reply's start word counts a reading
--- to come back. The core's Play after the send must not resume that cut: nvim asked the core "C" (a cut goes on even in a read message) and read the read message
--- again from its start; the Play is the autoplay rule "A" (the web's `navAsk('A')`, nvim's own arrival autoplay): a cut goes on only in an unread message.
function S.reply_after_stopped_read_reads_new_only(e2e)
    local ids = {}
    local w = e2e.start({ ms_per_char = 25, seed = function(w) ids.one = w.post("alpha", report("alpha one", 3), { unread = false }) end })
    e2e.open("alpha")
    e2e.voice_on()
    local config, hf = require("zulip.config"), require("zulip.handsfree")
    config.voice.autoplay = false
    hf.push_config()
    vim.wait(2000)
    local conv, voice = require("zulip.conversation"), require("zulip.voice")
    local before = #speech_starts(e2e)
    conv.read_message_from(conv.current, ids.one, 0)
    e2e.wait("the read message is started by hand", function() return #speech_starts(e2e) > before end)
    vim.wait(150)
    require("zulip.player").stop()   -- cut in chunk 0 of a read message (the core keeps the cut)
    local stopped_at = #voice.log_lines()
    vim.wait(500)
    ids.two = w.post("alpha", report("alpha two", 1))
    vim.wait(1500)
    w.reply("please go on")
    e2e.wait("the reply is posted", function() return #posts(e2e) > 0 end)
    vim.wait(4000)
    -- 🧑 2026-12-23 "if I have auto play off and voice control on, it still plays. Okay. When I exit input mode": what is unread waits for autoplay (or "resume")
    config.voice.autoplay = true
    hf.push_config()
    vim.wait(4000)
    local reads = vim.tbl_filter(function(l) return l:find("conversation: reading ", 1, true) end, voice.log_lines())
    local again = vim.tbl_filter(function(l) return l:find("from message " .. ids.one, 1, true) ~= nil end, vim.list_slice(voice.log_lines(), stopped_at + 1))
    e2e.ck("the read message cut by hand is never read again", #again == 0, { again = again, reads = reads })
    e2e.ck("the new message is read once autoplay is on", vim.iter(reads):any(function(l) return l:find("from message " .. ids.two, 1, true) ~= nil end), reads)
end

--- A sentence said in command mode that is no command becomes a reply (the core): it is shown in a box and posted. The plugin opened no box, so it was dropped (2026-12-23).
function S.sentence_in_command_mode_is_posted(e2e)
    local w = e2e.start({ ms_per_char = 25, seed = function(w) w.post("alpha", report("alpha one", 1), { unread = false }) end })
    e2e.open("alpha")
    e2e.voice_on()
    w.mic("kws", "TORNADO")
    vim.wait(400)
    w.say("please repair the broken build tonight")
    w.commit(0, "please repair the broken build tonight")
    local hf = require("zulip.handsfree")
    e2e.wait("a reply is open", function() return hf.reply ~= nil and hf.reply.buf ~= nil end)
    vim.wait(500)
    w.say("tomato")
    w.mic("kws", "TOMATO")
    e2e.wait("it is posted", function() return #posts(e2e) > 0 end)
end

--- 🧑 2026-12-23 "if I say the cancel word. By mistake, I want to save what I just said earlier. So we need a command to restore previous input."
function S.restore_brings_a_cancelled_reply_back(e2e)
    local w = e2e.start({ ms_per_char = 25, seed = function(w) w.post("alpha", report("alpha one", 1), { unread = false }) end })
    e2e.open("alpha")
    e2e.voice_on()
    local hf = require("zulip.handsfree")
    w.mic("kws", "ATTENTION")
    e2e.wait("the reply opens", function() return hf.reply ~= nil end)
    vim.wait(300)
    w.say("attention fix the build first")
    vim.wait(800)
    w.mic("kws", "POTATO")
    w.say("potato")
    e2e.wait("the reply is cancelled", function() return hf.reply == nil end)
    vim.wait(2500)
    e2e.ck("nothing was posted", #posts(e2e) == 0, posts(e2e))
    w.command("restore")
    e2e.wait("the reply is open again", function() return hf.reply ~= nil and e2e.log_has("the cancelled reply is open again") end)
    vim.wait(800)
    w.say("and tell me tomato")
    w.mic("kws", "TOMATO")
    e2e.wait("the reply is posted", function() return #posts(e2e) > 0 end)
    vim.wait(2000)
    local sent = posts(e2e)
    e2e.ck("it is posted once, whole", #sent == 1 and vim.inspect(sent):lower():find("fix the build first and tell me", 1, true) ~= nil and not vim.inspect(sent):lower():find("restore"), sent)
end

--- 🧑 2026-12-23 "I should be able to start a playback in a finer granularity ... Currently, if I press I in the middle of a message, it just starts playing at the front."
function S.play_from_the_cursor(e2e)
    require("zulip.config").voice.autoplay = false
    e2e.start({ ms_per_char = 25, seed = function(w)
        w.post("alpha", report("alpha one", 4), { unread = false })
        w.post("alpha", report("alpha two", 3), { unread = false })
    end })
    require("zulip.config").voice.autoplay = false
    local buf = e2e.open("alpha")
    local conv, player, keys = require("zulip.conversation"), require("zulip.player"), require("zulip.config").voice.keys
    buf = type(buf) == "number" and buf or conv.bufs[conv.current.key]
    vim.api.nvim_set_current_win(vim.fn.bufwinid(buf))
    local function play_at(pattern, below, key)
        player.stop(); vim.wait(300)
        local row
        for i, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do if line:find(pattern, 1, true) then row = i + (below or 0) end end
        vim.api.nvim_win_set_cursor(0, { row, below and 0 or 25 })
        vim.api.nvim_feedkeys(key or keys.play, "x", false)
        e2e.wait("a reading starts at " .. pattern, function() return player.run and player.run.state == "playing" end)
        local run = player.run
        return run.items[run.i].chunks[run.idx + 1] or ""
    end
    local third = play_at("Paragraph 3 of the alpha one")
    e2e.ck("the paragraph under the cursor", third:find("aragraph 3 of the alpha one") ~= nil, third)
    local next_one = play_at("Paragraph 1 of the alpha one", 1)
    e2e.ck("between two paragraphs: the next one", next_one:find("aragraph 2 of the alpha one") ~= nil, next_one)
    local whole = play_at("Paragraph 3 of the alpha one", nil, keys.read)
    e2e.ck("the read key: the whole message", whole:find("aragraph 1 of the alpha one") ~= nil, whole)
    local newest = play_at("Paragraph 3 of the alpha two")
    e2e.ck("on the last line of the thread, where it opens: the whole newest message", newest:find("aragraph 1 of the alpha two") ~= nil, newest)
    player.stop()
end

--- The agent replaces the message being read (delete, then post) right around the human's reply: the reply is posted once, the new text is read from the chunk reached,
--- and the reply never counts as the replacement.
function S.reply_around_replace(e2e)
    local ids = {}
    local w = e2e.start({ ms_per_char = 25, seed = function(w)
        ids.old = w.post("alpha", report("alpha old", 1), { unread = false })
        ids.draft = w.post("alpha", report("alpha draft", 3))
    end })
    e2e.open("alpha")
    e2e.voice_on()
    e2e.wait("reading starts", function() return #speech_starts(e2e) > 0 end)
    vim.wait(500)
    w.reply("looks good")
    e2e.wait("the reply is posted", function() return #posts(e2e) > 0 end)
    w.delete(ids.draft)
    vim.wait(300)
    ids.final = w.post("alpha", report("alpha final", 3))
    vim.wait(4500)
    e2e.ck("one post only", #posts(e2e) == 1, posts(e2e))
    local shown = w.shown()
    e2e.ck("the draft is gone, the final text and the reply are shown once", not shown:find("alpha draft", 1, true) and select(2, shown:gsub("%[alpha final%]", "")) == 1 and select(2, shown:gsub("looks good", "")) == 1, shown)
    local spoken = table.concat(e2e.spoken(), "\n")
    e2e.ck("the final text is read", spoken:find("alpha final", 1, true) ~= nil, spoken)
    e2e.ck("the reply is never read aloud", not spoken:find("looks good", 1, true), spoken)
end

--- 2026-12-10 "the agent's message that previously played gets played again" after a send: amh deletes a heard message and reposts it (changed footer, Chinese text, short text).
--- The reply is posted once and no repost of a heard message is read again.
function S.heard_repost_after_send(e2e)
    local ids = {}
    local w = e2e.start({ ms_per_char = 25, seed = function(w)
        ids.a = w.post("alpha", "The build finished with two warnings today and the tests pass.\n\nPending: one item", { unread = false })
        ids.b = w.post("alpha", "构建完成了两个警告请查看结果然后告诉我下一步怎么做 待办一项", { unread = false })
        ids.c = w.post("alpha", "All done now.", { unread = false })
    end })
    e2e.open("alpha")
    e2e.voice_on()
    vim.wait(500)
    w.reply("thanks")
    e2e.wait("the reply is posted", function() return #posts(e2e) > 0 end)
    w.delete(ids.a); w.delete(ids.b); w.delete(ids.c)
    w.post("alpha", "The build finished with two warnings today and the tests pass.\n\nPending: two items")
    w.post("alpha", "构建完成了两个警告请查看结果然后告诉我下一步怎么做 待办两项")
    w.post("alpha", "All done now.")
    vim.wait(6000)
    e2e.ck("one post only", #posts(e2e) == 1, posts(e2e))
    local spoken = table.concat(e2e.spoken(), "\n")
    -- spoken status notices ("There is nothing new to play here.": the core speaks its cues since agent_manager dfaa82b) are no message: only message text counts
    local read = vim.tbl_filter(function(t) return t:find("build finished", 1, true) or t:find("All done", 1, true) or t:find("构建", 1, true) end, e2e.spoken())
    e2e.ck("no repost of a heard message is read", #read == 0, { spoken, require("zulip.voice").log_lines() })
end

--- Command mode with the command word: switch next and back, pause, resume, next message, latest message, help, send log.
function S.command_flow(e2e)
    local w = e2e.start({ ms_per_char = 25, seed = function(w)
        w.post("alpha", report("alpha", 4))
        w.post("beta", report("beta", 3))
    end })
    e2e.open("alpha")
    e2e.voice_on()
    e2e.wait("reading starts", function() return #speech_starts(e2e) > 0 end)
    local conv = require("zulip.conversation")
    local function topic() return conv.current.topic end
    local function said(since) return table.concat(e2e.spoken(since), " | ") end
    local function run(text, what, cond)
        local n = #e2e.events("wtts", "spoken")
        w.command(text)
        e2e.wait(what, cond, 6000)
        vim.wait(600)
        return n
    end
    run("switch next", "switch to beta", function() return topic() == "beta" end)
    e2e.wait("beta is announced", function() return said():find("Now on beta", 1, true) ~= nil end)
    e2e.wait("beta is read", function() return first_after(speech_starts(e2e), e2e.now() - 3000) ~= nil end)
    run("switch back", "switch back to alpha", function() return topic() == "alpha" end)
    e2e.wait("alpha is announced", function() return said():find("Now on alpha", 1, true) ~= nil end)
    local n = run("pause", "pause is spoken", function() return said():find("paused", 1, true) ~= nil end)
    vim.wait(2500)
    local t_pause = e2e.events("wtts", "spoken", function(e) return e.text == "paused" end)[1].at
    e2e.ck("nothing is read while paused", first_after(speech_starts(e2e), t_pause + 1500) == nil, said(n))
    run("resume", "playing is spoken", function() return said():find("playing", 1, true) ~= nil end)
    local resumed = first_after(speech_starts(e2e), e2e.now() - 4000)
    e2e.wait("reading resumes after resume", function() return first_after(speech_starts(e2e), t_pause + 2500) ~= nil end, 6000)
    run("latest message", "latest message is spoken", function() return said():find("latest message", 1, true) ~= nil end)
    run("help", "help is spoken", function() return said():find("Reading: play", 1, true) ~= nil end)
    run("send log", "the log goes to the server", function() return #e2e.events("zulip", "relay_post", function(e) return e.op == "log" end) > 0 end)
    e2e.ck("commands post nothing", #posts(e2e) == 0, posts(e2e))
end

local function earcons(e2e, kind) return e2e.events("plugin", "earcon", function(e) return e.kind == kind end) end
local function urgent_said(e2e) return vim.iter(e2e.spoken()):any(function(t) return t:find("Urgent message from beta", 1, true) ~= nil end) end

--- An urgent message arrives while a report is read: the notice (three beeps, then the thread's name) is played once at the next boundary of the reading, the speech is never cut for it,
--- and the urgent message is neither marked read nor read aloud by this.
function S.urgent_while_reading(e2e)
    local w = e2e.start({ ms_per_char = 25, seed = function(w)
        w.post("alpha", report("alpha", 3))
        w.post("alpha", report("alpha second", 3))
    end })
    e2e.open("alpha")
    e2e.voice_on()
    e2e.wait("reading starts", function() return #speech_starts(e2e) > 0 end)
    vim.wait(600)
    local urgent = w.post("beta", "Urgent: the build is down.", { stream = 11 })
    local t_post = e2e.now()
    e2e.wait("the notice beeps", function() return #earcons(e2e, "notice") > 0 end, 15000)
    e2e.wait("the thread is named", function() return urgent_said(e2e) end, 15000)
    -- the notice plays at the next boundary of the reading (the end of the audio playing now), before the next message is spoken, not after the whole unread queue (~12 s here)
    local notice_at = earcons(e2e, "notice")[1].at
    local boundary = e2e.events("play", "play_end", function(e) return e.rate == 24000 and e.at >= t_post end)[1]
    e2e.ck("the notice comes at the next boundary, not after the whole queue", boundary and notice_at - boundary.at < 1000 and notice_at - t_post < 4000, { t_post = t_post, notice_at = notice_at, boundary = boundary })
    e2e.ck("the reading is never cut for it", #e2e.events("play", "play_cut", function(e) return e.rate == 24000 and e.at >= t_post end) == 0)
    e2e.ck("the urgent message is not marked read", not vim.tbl_contains(flagged(e2e, 0, e2e.now()), urgent), flagged(e2e, 0, e2e.now()))
    e2e.ck("the notice is said once", #vim.tbl_filter(function(t) return t:find("Urgent message") end, e2e.spoken()) == 1)
    e2e.ck("nothing is posted", #posts(e2e) == 0, posts(e2e))
end

--- An urgent message arrives while the human dictates: no sound over the dictation, the reply is exactly what was said, and the notice follows the send.
function S.urgent_while_dictating(e2e)
    local w = e2e.start({ ms_per_char = 25, seed = function(w)
        w.post("alpha", report("alpha", 3))
    end })
    e2e.open("alpha")
    e2e.voice_on()
    e2e.wait("reading starts", function() return #speech_starts(e2e) > 0 end)
    w.mic("kws", "ATTENTION")
    e2e.wait("the reply opens", function() return require("zulip.handsfree").reply ~= nil end)
    vim.wait(300)
    w.say("attention please fix")
    w.post("beta", "Urgent: the build is down.", { stream = 11 })
    vim.wait(3500)
    e2e.ck("no notice during the dictation", #earcons(e2e, "notice") == 0 and not urgent_said(e2e), { earcons = #earcons(e2e, "notice"), spoken = e2e.spoken() })
    w.say("the build tomato")
    w.mic("kws", "TOMATO")
    vim.wait(500)
    w.commit(0, "please fix the build tomato")
    e2e.wait("the reply is posted", function() return #posts(e2e) > 0 end)
    e2e.ck("the reply is what was said, once", #posts(e2e) == 1 and posts(e2e)[1].content == "please fix the build", posts(e2e))
    e2e.wait("the notice follows the send", function() return #earcons(e2e, "notice") > 0 and urgent_said(e2e) end, 10000)
end

--- The message being read is deleted and the agent posts its replacement (how an agent edits): the speech stops at once, the replacement is read from the chunk reached,
--- the deleted text never comes back and nothing else is marked read or replaced.
function S.deleted_then_replaced(e2e)
    local ids = {}
    local w = e2e.start({ ms_per_char = 40, seed = function(w)
        ids.draft = w.post("alpha", report("alpha draft", 4))
        ids.next = w.post("alpha", report("alpha next", 1))
    end })
    e2e.open("alpha")
    e2e.voice_on()
    e2e.wait("reading starts", function() return #speech_starts(e2e) > 0 end)
    e2e.wait("the second chunk plays", function() return #speech_starts(e2e) > 1 end)
    w.delete(ids.draft)
    local t_del = e2e.events("zulip", "delete")[1].at
    e2e.wait("the speech stops", function() return #e2e.events("play", "play_cut", function(e) return e.rate == 24000 and e.at >= t_del end) > 0 end, 2000)
    local cut = e2e.events("play", "play_cut", function(e) return e.at >= t_del end)[1]
    e2e.ck("the speech stops within 500 ms of the delete", cut and cut.at - t_del < 500, cut and (cut.at - t_del))
    vim.wait(600)
    ids.final = w.post("alpha", report("alpha final", 4))
    local t_new = e2e.now()
    e2e.wait("the replacement is read", function() return first_after(speech_starts(e2e), t_new) ~= nil end, 6000)
    e2e.ck("the replacement is read from the chunk reached, not from the start", e2e.log_has("replaces") , "no `replaces` line in the log")
    local shown = w.shown()
    e2e.ck("the deleted text is gone and the replacement is shown once", not shown:find("alpha draft", 1, true) and select(2, shown:gsub("%[alpha final%]", "")) == 1, shown)
    e2e.ck("nothing else changed: the next message is shown once", select(2, shown:gsub("%[alpha next%]", "")) == 1)
    e2e.ck("the deleted message is never marked read", not vim.tbl_contains(flagged(e2e, 0, e2e.now()), ids.draft), flagged(e2e, 0, e2e.now()))
end

--- The message being read is deleted and nothing replaces it: after the 4 s wait for a replacement the reading goes on with the next message.
function S.deleted_without_replacement(e2e)
    local ids = {}
    local w = e2e.start({ ms_per_char = 40, seed = function(w)
        ids.draft = w.post("alpha", report("alpha draft", 4))
        ids.next = w.post("alpha", report("alpha next", 2))
    end })
    e2e.open("alpha")
    e2e.voice_on()
    e2e.wait("the second chunk plays", function() return #speech_starts(e2e) > 1 end)
    w.delete(ids.draft)
    local t_del = e2e.now()
    vim.wait(3000)
    e2e.ck("nothing is read during the 4 s wait for a replacement", first_after(speech_starts(e2e), t_del) == nil)
    e2e.wait("reading goes on with the next message", function() return first_after(speech_starts(e2e), t_del) ~= nil end, 4000)
    local next_start = first_after(speech_starts(e2e), t_del)
    e2e.ck("it goes on within 5.5 s of the delete", next_start and next_start.at - t_del < 5500, next_start and (next_start.at - t_del))
    e2e.ck("the text read is the next message's", vim.iter(e2e.spoken()):any(function(t) return t:find("alpha next", 1, true) end))
end

--- The message being read is edited: its new text replaces the old in the buffer, once, and the reading is not left silent.
function S.edited_while_read(e2e)
    local ids = {}
    local w = e2e.start({ ms_per_char = 40, seed = function(w)
        ids.one = w.post("alpha", report("alpha one", 4))
        ids.two = w.post("alpha", report("alpha two", 1))
    end })
    e2e.open("alpha")
    e2e.voice_on()
    e2e.wait("the second chunk plays", function() return #speech_starts(e2e) > 1 end)
    w.edit(ids.one, report("alpha edited", 4))
    local t_edit = e2e.now()
    vim.wait(800)
    local shown = w.shown()
    e2e.ck("the new text is shown once and the old one is gone", select(2, shown:gsub("%[alpha edited%]", "")) == 1 and not shown:find("alpha one", 1, true), shown)
    e2e.ck("the other message is untouched", select(2, shown:gsub("%[alpha two%]", "")) == 1)
    -- not silent: a reading play starts after the edit, or one is still going on a second after it (a play can hold several chunks, 9 s here, when their speech was made in time)
    e2e.wait("reading is not left silent", function()
        local plays = e2e.events("play", nil, function(e) return e.rate == 24000 end)
        local last = plays[#plays]
        return vim.iter(plays):any(function(e) return e.ev == "play_start" and e.at > t_edit end) or (last and last.ev == "play_start" and e2e.now() - t_edit >= 1000)
    end, 6000)
    e2e.ck("an edit marks nothing read at once", #flagged(e2e, t_edit, t_edit + 800) == 0)
end

local function records(e2e) return #e2e.events("wstt", "record_start") end

--- The microphone is lost mid-reading and comes back: voice control stays on, the human is told once, the recorder starts again, and the next reply and command work.
function S.mic_loss_and_recovery(e2e)
    local w = e2e.start({ ms_per_char = 25, seed = function(w)
        w.post("alpha", report("alpha", 5))
        w.post("beta", report("beta", 2))
    end })
    e2e.open("alpha")
    e2e.voice_on()
    e2e.wait("reading starts", function() return #speech_starts(e2e) > 0 end)
    local hf = require("zulip.handsfree")
    w.mic("die")
    local t_die = e2e.now()
    e2e.wait("the recorder starts again", function() return records(e2e) == 2 end, 8000)
    e2e.ck("it restarts within 5 s", e2e.events("wstt", "record_start")[2].at - t_die < 5000, e2e.events("wstt", "record_start")[2].at - t_die)
    e2e.ck("voice control is still on", hf.on == true)
    local told = #earcons(e2e, "error") + #vim.tbl_filter(function(t) return t:lower():find("microphone") end, e2e.spoken())
    e2e.ck("the human is told of the loss (a tone or a spoken notice), once", told >= 1 and told <= 2, { earcons = #earcons(e2e, "error"), spoken = e2e.spoken() })
    e2e.ck("the loss did not change what is posted or marked", #posts(e2e) == 0)
    vim.wait(500)
    w.reply("after the loss")
    e2e.wait("the reply is posted", function() return #posts(e2e) > 0 end)
    e2e.ck("the reply is posted once, as said", #posts(e2e) == 1 and posts(e2e)[1].content == "after the loss", posts(e2e))
    vim.wait(1200)
    w.command("switch next")
    e2e.wait("the command works after the recovery", function() return require("zulip.conversation").current.topic == "beta" end, 6000)
end

--- A live reload in the middle of the reading (`newer_core`: onto a newer voice core library file, as an update brings), or in the middle of a dictation (`mid_dictation`):
--- the recorder keeps running (not started again), the reading or the open reply goes on, a reply is posted once with exactly what was said, and a command works afterwards.
local function reload_midway(e2e, newer_core, mid_dictation)
    local w = e2e.start({ ms_per_char = 25, seed = function(w)
        w.post("alpha", report("alpha", 5))
        w.post("beta", report("beta", 2))
    end })
    e2e.open("alpha")
    e2e.voice_on()
    e2e.wait("reading starts", function() return #speech_starts(e2e) > 0 end)
    if mid_dictation then
        w.mic("kws", "ATTENTION")
        e2e.wait("the reply opens", function() return require("zulip.handsfree").reply ~= nil end)
        vim.wait(300)
        w.say("attention please")
        -- `"open"`: the reload comes while the utterance is still going on (its words are in the reply, the recorder has not yet repeated them to end it)
        vim.wait(mid_dictation == "open" and 200 or 700)
    end
    e2e.log_before_reload = require("zulip.voice").log_lines()   -- the new modules log afresh: a failure keeps this too
    local old_path = require("zulip.core").loaded_path
    if newer_core then   -- what `update.core_refresh` leaves for the reload: the same library under another name, loaded beside the running one
        local dir = vim.fs.dirname(old_path)
        local copy = dir .. "/abi1-e2e-newer-core.so"
        vim.system({ "sh", "-c", ("cat %s > %s && printf x >> %s"):format(vim.fn.shellescape(old_path), vim.fn.shellescape(copy), vim.fn.shellescape(copy)) }):wait()
        local current = vim.fn.glob(dir .. "/*.current")
        if current ~= "" then vim.fn.writefile({ "abi1-e2e-newer-core.so" }, current) end
        local from_env = vim.env.ZULIP_VOICE_CORE_LIB
        vim.env.ZULIP_VOICE_CORE_LIB = from_env and copy or nil   -- a library given by the environment is the one `lib()` loads
        local fresh = loadfile(vim.fn.getcwd() .. "/lua/zulip/core.lua")()
        fresh.lib()
        e2e.ck("the new core file is loaded beside the old one", fresh.loaded_path == copy, fresh.loaded_path)
        require("zulip.reload").new_core = fresh
    end
    local result
    require("zulip.reload").at_once(function(err) result = err or "ok" end)
    e2e.wait("the reload is done", function() return result ~= nil end, 10000)
    e2e.ck("the reload succeeded", result == "ok", result)
    e2e.watch_earcons()
    if newer_core then e2e.ck("the new core runs", require("zulip.core").loaded_path:find("newer-core", 1, true) ~= nil, require("zulip.core").loaded_path) end
    e2e.wait("voice control is on again", function() return require("zulip.handsfree").on end, 8000)
    vim.wait(2500)
    -- the tone is played inside the reload, before the spy can be put on the new modules: it is the one 4-note tone on the line (400 ms, 100 ms of silence behind it, perhaps 100 before)
    local reload_tones = e2e.events("play", "play_start", function(e) return e.rate == 16000 and (e.ms == 500 or e.ms == 600) end)
    -- since agent_manager dfaa82b the core says "The app was reloaded." instead of the tone; either is the one reload notice
    local reload_said = #vim.tbl_filter(function(t) return t:find("app was reloaded", 1, true) or t:find("应用已重新加载", 1, true) end, e2e.spoken())
    e2e.ck("the reload is heard: one reload tone or notice, none over a dictation", #reload_tones + reload_said == (mid_dictation and 0 or 1), { tones = reload_tones, spoken = e2e.spoken() })
    e2e.ck("the recorder was not started again", records(e2e) == 1, records(e2e))
    if mid_dictation then
        e2e.wait("the reply is open again", function() return require("zulip.handsfree").reply ~= nil end, 8000)
        w.say("fix the build tomato")
        w.mic("kws", "TOMATO")
        vim.wait(500)
        w.commit(0, "please fix the build tomato")
    else
        vim.wait(1000)
        w.reply("fix the build")
    end
    e2e.wait("the reply is posted", function() return #posts(e2e) > 0 end, 8000)
    vim.wait(1200)
    e2e.ck("it is posted once, with exactly what was said", #posts(e2e) == 1 and posts(e2e)[1].content == (mid_dictation and "please fix the build" or "fix the build"), posts(e2e))
    vim.wait(1500)
    w.command("switch next")
    e2e.wait("a command works after the reload", function() return require("zulip.conversation").current.topic == "beta" end, 8000)
end
function S.live_reload_mid_reading(e2e) reload_midway(e2e, false, false) end
function S.live_reload_onto_newer_core(e2e) reload_midway(e2e, true, false) end
function S.live_reload_mid_dictation(e2e) reload_midway(e2e, false, true) end
function S.live_reload_onto_newer_core_mid_dictation(e2e) reload_midway(e2e, true, true) end
function S.live_reload_mid_utterance(e2e) reload_midway(e2e, false, "open") end

--- "After the end word, the end/start/end sounds loop" (old report): after the end word exactly one end tone (`done`) plays, and no start (`ready`) or end tone follows it.
--- `how`: the end word is heard by the spotter and the transcript (`both`), by the spotter only until the final comes (`kws`), by the transcript final only (`stt`); `twice`: the same final arrives again.
local function end_word_once(e2e, how, twice)
    local w = e2e.start({ ms_per_char = 25, seed = function(w) w.post("alpha", report("alpha", 2)) end })
    e2e.open("alpha")
    e2e.voice_on()
    e2e.wait("reading starts", function() return #speech_starts(e2e) > 0 end)
    vim.wait(600)
    w.mic("kws", "ATTENTION")
    e2e.wait("the reply opens", function() return require("zulip.handsfree").reply ~= nil end)
    vim.wait(300)
    local t_end = e2e.now()
    w.say("attention please fix the build tomato")
    if how ~= "stt" then w.mic("kws", "TOMATO") end
    vim.wait(500)
    w.commit(0, "please fix the build tomato")
    if twice then vim.wait(200) w.commit(0, "please fix the build tomato") end
    e2e.wait("the reply is posted", function() return #posts(e2e) > 0 end, 8000)
    vim.wait(4000)
    local tones = vim.tbl_filter(function(e) return e.at >= t_end and (e.kind == "done" or e.kind == "ready") end, e2e.events("plugin", "earcon"))
    e2e.ck("after the end word: one end tone, then no start or end tone", #tones == 1 and tones[1].kind == "done", tones)
    e2e.ck("it is posted once", #posts(e2e) == 1 and posts(e2e)[1].content == "please fix the build", posts(e2e))
    e2e.ck("no session is open after the end", require("zulip.handsfree").reply == nil)
end
function S.end_word_kws_and_final(e2e) end_word_once(e2e, "both", false) end
function S.end_word_final_only(e2e) end_word_once(e2e, "stt", false) end
function S.end_word_final_twice(e2e) end_word_once(e2e, "both", true) end
function S.end_word_final_only_twice(e2e) end_word_once(e2e, "stt", true) end

--- The voice relay and service are down (`mode` `refuse`: connections dropped; `hang`: never answered) and speech is local (wtts, wstt): message reading, tones and spoken prompts
--- (command confirmations, the thread announcement) all play from the local engine within 2 s of being asked, a dictated reply is still sent, and nothing waits on the relay.
-- 🧑 nvim report: "speech hangs with the voice services down; local TTS not used".
local function relay_down(e2e, mode)
    local w = e2e.start({ ms_per_char = 20, seed = function(w)
        w.post("alpha", report("alpha", 3))
        w.post("beta", report("beta", 2))
        w.relay(mode)
    end })
    e2e.open("alpha")
    local t_on = e2e.now()
    e2e.voice_on()
    e2e.wait("reading starts", function() return #speech_starts(e2e) > 0 end, 2000)
    local first = speech_starts(e2e)[1]
    e2e.ck("the first message is read within 2 s of voice control on", first and first.at - t_on <= 2000, first and (first.at - t_on) or "never")
    e2e.ck("the reading was made by local wtts", #e2e.events("wtts", "spoken") > 0 and e2e.log_has("from local speech"), e2e.spoken())
    vim.wait(800)
    local conv = require("zulip.conversation")
    local n, t_cmd = #e2e.events("wtts", "spoken"), e2e.now()
    w.command("switch next")
    e2e.wait("switched to beta", function() return conv.current.topic == "beta" end, 2000)
    e2e.wait("the new thread is announced by local wtts", function() return table.concat(e2e.spoken(n), " "):find("Now on beta", 1, true) ~= nil end, 2000)
    -- the prompt is spoken (made) before it plays: wait for its play, do not read the timeline the moment it was made (the play starts ~40 ms later)
    local function told_now() return e2e.events("play", "play_start", function(e) return e.rate == 24000 and e.at > t_cmd end)[1] end
    e2e.wait("the prompt plays", function() return told_now() ~= nil end, math.max(0, 2000 - (e2e.now() - t_cmd)) + 50)
    local told = told_now()
    e2e.ck("the prompt plays within 2 s of the command", told and told.at - t_cmd <= 2000, told and (told.at - t_cmd) or "never")
    e2e.ck("tones played", #e2e.events("plugin", "earcon") > 0, "no tone")
    local t_pause = e2e.now()
    n = #e2e.events("wtts", "spoken")
    w.command("pause")
    e2e.wait("pause is spoken", function() return table.concat(e2e.spoken(n), " "):find("paused", 1, true) ~= nil end, 2000)
    local p = e2e.events("wtts", "spoken", function(e) return e.text == "paused" end)[1]
    e2e.ck("the pause prompt is made within 2 s", p and p.at - t_pause <= 2000, p and (p.at - t_pause) or "never")
    w.command("resume")
    e2e.wait("reading resumes", function() return first_after(speech_starts(e2e), t_pause + 1000) ~= nil end, 4000)
    vim.wait(1000)
    w.reply("fix the build")
    e2e.wait("the reply is posted", function() return #posts(e2e) > 0 end, 4000)
    e2e.ck("the reply is posted once", #posts(e2e) == 1, posts(e2e))
    local unanswered = vim.uv.now()
    vim.wait(100)
    e2e.ck("the editor is not blocked (a wait returns on time)", vim.uv.now() - unanswered < 1000)
    e2e.ck("no speech failed over to the voice service", not e2e.log_has("falling back to the voice service") and not e2e.log_has("from the voice service"), vim.iter(require("zulip.voice").log_lines()):filter(function(l) return l:find("voice service") end):totable())
    e2e.ck("the relay was asked at most for the log, never for speech or transcription", #e2e.events("zulip", "relay_post") == 0, e2e.events("zulip", "relay_post"))
end
function S.relay_refused_local_voice(e2e) relay_down(e2e, "refuse") end
function S.relay_hung_local_voice(e2e) relay_down(e2e, "hang") end

--- 2026-12-10 regression (decf169, reverted in 6ca8c6f; human log Dec 10 16:14): "'previous message' loaded nothing and chunks after 'next message' were cut to ~0.3 s".
--- "next message" while reading goes to the start of the next message and every chunk after it plays to its end (no speech cut short, none shorter than its text);
--- once the reading ran out, "previous message" reads the message last heard again, from its start, to its end.
function S.prev_next_message(e2e)
    local ids = {}
    local w = e2e.start({ ms_per_char = 25, seed = function(w)
        ids.one = w.post("alpha", report("alpha one", 3))
        ids.two = w.post("alpha", report("alpha two", 2))
        ids.three = w.post("alpha", report("alpha three", 2))
    end })
    local player = require("zulip.player")
    local function playing() local run = player.run; return run and run.items[run.i] and run.items[run.i].message.id end
    -- speech cut before its end (a prompt is never cut here: nothing interrupts it), and the ms of speech heard to the end (prompts are under 1 s, chunks about 2 s each)
    local function cuts(from) return e2e.events("play", "play_cut", function(e) return e.rate == 24000 and e.at > from end) end
    local function heard_ms(from)
        local ms = 0
        for _, e in ipairs(e2e.events("play", "play_end", function(e) return e.rate == 24000 and e.at > from and e.ms >= 1000 end)) do ms = ms + e.ms end
        return ms
    end
    e2e.open("alpha")
    e2e.voice_on()
    e2e.wait("reading starts", function() return #speech_starts(e2e) > 0 end)
    e2e.wait("message one plays", function() return playing() == ids.one end)
    vim.wait(800)
    w.command("next message")
    e2e.wait("next message goes to message two", function() return playing() == ids.two end, 6000)
    local t_next = e2e.now()
    e2e.wait("the reading runs to its end", function() return player.run == nil end, 30000)
    e2e.ck("no chunk after next message is cut short", #cuts(t_next) == 0, { cut = cuts(t_next), log = require("zulip.voice").log_lines() })
    -- messages two and three: four chunks of about 2 s each (a chunk cut to ~0.3 s, the 2026-12-10 symptom, falls short)
    e2e.ck("messages two and three are heard whole (at least 7.5 s of speech)", heard_ms(t_next) >= 7500, heard_ms(t_next))
    local before = #speech_starts(e2e)
    local t_prev = e2e.now()
    w.command("previous message")
    e2e.wait("previous message reads the message last heard (three)", function() return playing() == ids.three end, 6000)
    e2e.wait("previous message is heard", function() return #speech_starts(e2e) > before end, 6000)
    e2e.wait("and read to its end", function() return player.run == nil end, 20000)
    e2e.ck("previous message plays message three whole (at least 3.5 s of speech, nothing cut)", heard_ms(t_prev) >= 3500 and #cuts(t_prev) == 0, { ms = heard_ms(t_prev), cut = cuts(t_prev) })
end

--- 🧑 2026-12-12 "It doesn't do the loading sound, especially after switching threads or after I finished voice input": with autoplay on and a slow speech engine, the switch to a
--- thread with unread messages loads their audio, and the waiting sound (the voice core's, after the player reports loading) plays before the first chunk is heard.
--- The fetch of the thread itself never plays it: the sound comes only while the player loads audio to read.
function S.loading_sound_after_switch(e2e)
    -- message chunks are slow to make; prompts ("Now on beta") are not: a prompt that waits for its speech holds the core's line, and no waiting sound plays meanwhile
    -- (a limit of the core's queue, not of this shell)
    vim.env.E2E_TTS_DELAY_MS, vim.env.E2E_TTS_SLOW_MATCH = "1500", "Paragraph"
    local w = e2e.start({ ms_per_char = 25, seed = function(w)
        w.post("alpha", report("alpha one", 2))
    end })
    local voice, player, audio = require("zulip.voice"), require("zulip.player"), require("zulip.audio")
    local waits, sounding = {}, nil
    local play_loading = voice.play_loading
    voice.play_loading = function(done)
        waits[#waits + 1] = e2e.now()
        sounding = true
        return play_loading(function() sounding = false; if done then done() end end)
    end
    e2e.open("alpha")
    e2e.voice_on()
    e2e.wait("reading starts", function() return #speech_starts(e2e) > 0 end, 10000)
    w.post("beta", report("beta one", 2))   -- after the reading began: its speech is not made ahead
    vim.wait(1000)
    local conv = require("zulip.conversation")
    local t_switch = e2e.now()
    w.command("switch next")
    e2e.wait("switched to beta", function() return conv.current and conv.current.topic == "beta" end, 4000)
    local covered = false   -- the waiting sound was heard while the player reported beta's audio loading
    e2e.wait("beta is read", function()
        if player.loading_reported and sounding and audio.current() then covered = true end
        local run = player.run
        return run and run.items[run.i] and run.items[run.i].message.content:find("beta one", 1, true) ~= nil and run.state == "playing"
    end, 20000)
    local chunk = vim.iter(speech_starts(e2e)):find(function(e) return e.at > t_switch and e.ms and e.ms >= 1000 end)
    local after = vim.tbl_filter(function(at) return at > t_switch and (not chunk or at < chunk.at) end, waits)
    e2e.ck("the waiting sound played after the switch, before beta's first chunk was heard", #after > 0, { waits = waits, t_switch = t_switch, chunk = chunk })
    e2e.ck("it was playing while the player loaded beta's audio", covered, vim.tbl_filter(function(l) return l:find("voice core") or l:find("player: load") or l:find("player: start") end, voice.log_lines()))
    vim.env.E2E_TTS_DELAY_MS, vim.env.E2E_TTS_SLOW_MATCH = nil, nil
end

--- DESIGN migration step 5 (items 8, 15): a new message arriving in the thread shown is the core's choice (`app_arrival`), the web's rule: a reading of this thread the human
--- started goes on through it even with autoplay off (nvim used to leave it unread until asked again).
function S.arrival_joins_a_reading_with_autoplay_off(e2e)
    local w = e2e.start({ ms_per_char = 25, seed = function(w) w.post("alpha", report("alpha one", 3)) end })
    require("zulip.config").voice.autoplay = false
    local player, conv = require("zulip.player"), require("zulip.conversation")
    local function playing() local run = player.run; return run and run.items[run.i] and run.items[run.i].message.id end
    e2e.open("alpha")
    e2e.voice_on()
    vim.wait(1500)
    e2e.ck("autoplay off: nothing starts by itself", player.run == nil)
    conv.read_unread(conv.bufs[conv.current.key], conv.current)   -- the human starts the reading
    e2e.wait("reading starts", function() return #speech_starts(e2e) > 0 end)
    local new = w.post("alpha", report("alpha two", 1))
    e2e.wait("the new message is read after the first", function() return playing() == new end, 30000)
end

--- DESIGN migration step 5 (item 10): opening an urgent-channel thread opens the agent's thread of the same topic (the core's `redirect_of`, also for nvim's `AMH > topic` names),
--- marks the urgent thread read on the server, and announces the agent's thread, not the urgent one.
function S.urgent_thread_opens_the_agent_thread(e2e)
    local w = e2e.start({ ms_per_char = 25, seed = function(w)
        w.post("alpha", report("alpha one", 1), { unread = false })
        w.post("beta", report("beta one", 1), { unread = false })
    end })
    local conv, sidebar = require("zulip.conversation"), require("zulip.sidebar")
    e2e.open("alpha")
    e2e.voice_on()
    local notice = w.post("beta", "Urgent: the build is down.", { stream = 11 })
    e2e.wait("the urgent thread is listed", function() return vim.iter(sidebar.rows or {}):any(function(r) return r.channel ~= "AMH" and r.topic == "beta" end) end, 10000)
    local urgent = vim.iter(sidebar.rows):find(function(r) return r.channel ~= "AMH" and r.topic == "beta" end)
    local t_open = e2e.now()
    conv.open(urgent)
    e2e.wait("the agent's thread is open", function() return conv.current and conv.current.channel == "AMH" and conv.current.topic == "beta" end, 5000)
    e2e.wait("the urgent thread is marked read on the server", function()
        return #e2e.events("zulip", "flags", function(e) return e.op == "add" and vim.tbl_contains(e.ids or {}, notice) end) > 0
    end, 5000)
    vim.wait(2000)
    local said = table.concat(e2e.spoken(), " | ")   -- the urgent notice itself ("Urgent message from beta") may play: only the announcement is checked
    e2e.ck("the agent's thread is announced, not the urgent one", said:find("Now on beta", 1, true) ~= nil and not said:lower():find("now on urgent", 1, true), said)
end

--- 🧑 2026-12-10 16:15 PST (log uploaded 00:15Z Dec 11) "Switching back message doesn't work": the reading of a 3-chunk message ran out (16:12:55); "previous message" twice
--- (16:14:35, 16:14:59) only said its prompt and read nothing (decf169: `player.last` had no id after the end). Fixed in migration step 1 (`nav.rs`); this replays the log.
function S.log_previous_message_after_the_end(e2e)
    local id
    local w = e2e.start({ ms_per_char = 20, seed = function(w) id = w.post("alpha", report("alpha one", 3)) end })
    local player = require("zulip.player")
    local function playing() local run = player.run; return run and run.items[run.i] and run.items[run.i].message.id end
    e2e.open("alpha")
    e2e.voice_on()
    e2e.wait("reading starts", function() return #speech_starts(e2e) > 0 end)
    e2e.wait("the reading ran out", function() return player.run == nil end, 30000)
    vim.wait(1500)
    w.command("previous message")
    e2e.wait("previous message reads the message heard last", function() return playing() == id end, 6000)
end

--- 🧑 2026-12-15 "record recent voice ... if the user sends a log": with recent voice on, the microphone's last minutes are recorded in segments while voice control is on,
--- and `:ZulipVoiceLog` uploads them (one tar: the segments and timeline.txt) with a log request naming the upload. On a metered network only the log goes.
function S.recent_voice_goes_with_a_log(e2e)
    e2e.start({ seed = function(w) w.post("alpha", report("alpha", 1), { unread = false }) end })
    local config, recent = require("zulip.config"), require("zulip.recent")
    local core_lib = require("zulip.core").lib()
    if not pcall(function() return core_lib.rc_new end) then print("skipped: this voice core library has no rc_* (released before recent voice)") return end
    config.voice.recent = true
    config.voice.recent_input = { "-re", "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=16000" }
    recent.SEGMENT_S = 1
    recent.watch()   -- as `:ZulipVoiceRecent on` starts it
    e2e.open("alpha")
    e2e.voice_on()
    e2e.wait("segments recorded", function() return #recent.segments() >= 2 end, 10000)
    require("zulip.voice").log("heard: a marker line")
    vim.wait(300)
    require("zulip.voice").send_log()
    e2e.wait("the recent voice is uploaded", function() return #e2e.events("zulip", "upload") > 0 end, 10000)
    e2e.wait("a log names the upload", function() return #e2e.events("zulip", "relay_post", function(e) return e.op == "log" and type(e.audio) == "string" end) > 0 end, 10000)
    local up = e2e.events("zulip", "upload")[1]
    e2e.ck("the tar holds segments and the timeline", vim.tbl_contains(up.names, "timeline.txt") and #up.names >= 3, up.names)
    config.voice.recent_metered = true
    require("zulip.voice").send_log()
    e2e.wait("the log goes again", function() return #e2e.events("zulip", "relay_post", function(e) return e.op == "log" and type(e.audio) ~= "string" end) >= 2 end, 10000)
    vim.wait(1500)
    e2e.ck("no audio on a metered network", #e2e.events("zulip", "upload") == 1 and e2e.log_has("not uploaded: metered"), #e2e.events("zulip", "upload"))
end

-- 🧑 full stops in the middle of dictated sentences: the recognizer ends each segment it cuts at a pause with one; with `--join` it says the segments again as one, and the reply takes that
function S.segments_heard_again_as_one(e2e)
    local w = e2e.start({ seed = function(w) w.post("alpha", report("alpha", 1), { unread = false }) end })
    require("zulip.config").voice.join = true
    e2e.open("alpha")
    e2e.voice_on()
    e2e.ck("the recognizer is asked to join", e2e.log_has("record %-%-no%-clipboard.*%-%-join"))
    w.mic("kws", "ATTENTION")
    e2e.wait("the reply opens", function() return require("zulip.handsfree").reply ~= nil end)
    vim.wait(300)
    w.say("attention count the tasks using the ghost.") vim.wait(1300) w.commit(0, "attention count the tasks using the ghost.")
    w.say("Stuff, then steal from it.") vim.wait(1300) w.commit(1, "Stuff, then steal from it.")
    w.say("Now")
    w.mic("join", "0 1 attention count the tasks using the ghost stuff, then steal from it.")
    vim.wait(800)
    w.say("tomato") w.mic("kws", "TOMATO")
    e2e.wait("the reply is posted", function() return #posts(e2e) > 0 end, 10000)
    e2e.ck("the reply is one sentence, nothing lost", posts(e2e)[1].content == "count the tasks using the ghost stuff, then steal from it. Now", posts(e2e))
end

-- A real join (`tests/stream_join.lua`): it ends in a comma, comes while the next sentence is said, and the partials after it keep the old wording.
function S.a_join_that_ends_in_a_comma(e2e)
    local w = e2e.start({ seed = function(w) w.post("alpha", report("alpha", 1), { unread = false }) end })
    require("zulip.config").voice.join = true
    e2e.open("alpha")
    e2e.voice_on()
    w.mic("kws", "ATTENTION")
    e2e.wait("the reply opens", function() return require("zulip.handsfree").reply ~= nil end)
    vim.wait(300)
    local a, b = "Nor is Mr. Quilter's manner less interesting than his matter.", "He tells us that at this festive season of the year, with Christmas and roast beef looming before us"
    w.say("attention " .. a) vim.wait(1300) w.commit(0, "attention " .. a)
    w.say(b .. ".") vim.wait(1300) w.commit(1, b .. ".")
    w.say("similes drawn from eating")
    w.mic("join", "0 1 attention " .. a .. " " .. b .. ",")
    vim.wait(800)
    w.say("and its results occur most readily to the mind") vim.wait(500)
    w.say("tomato") w.mic("kws", "TOMATO")
    e2e.wait("the reply is posted", function() return #posts(e2e) > 0 end, 10000)
    e2e.ck("where each segment starts is in the log", e2e.log_has("stream: segment 0 from [%d.]+ s") and e2e.log_has("stream: segment 1 from [%d.]+ s"))
    e2e.ck("the comma is taken, nothing is lost or said twice",
        posts(e2e)[1].content == a .. " " .. b .. ", similes drawn from eating and its results occur most readily to the mind", posts(e2e))
end

-- 🧑 full stops inside dictated sentences (2026-12-24), and replies that began with words nobody said: the real recognizer ends every partial with a full stop and words the
-- take anew as it hears more. The reply holds its last wording, not the first guess at each pause; the end word still sends at once.
function S.a_reply_takes_the_last_wording(e2e)
    local w = e2e.start({ seed = function(w) w.post("alpha", report("alpha", 1), { unread = false }) end })
    e2e.open("alpha")
    e2e.voice_on()
    w.mic("kws", "ATTENTION")
    e2e.wait("the reply opens", function() return require("zulip.handsfree").reply ~= nil end)
    vim.wait(300)
    -- the fake repeats each partial, as the real one does: every pause ends an utterance
    for _, take in ipairs({ "Vocal mill.", "Why do we want to paint.", "Why do we want to paint the number of doors? We should have.", "Why do we want to paint the number of doors? We should have the window seat." }) do
        w.mic("partial", "Attention. " .. take) vim.wait(1300)
    end
    w.mic("partial", "Attention. Why do we want to paint the number of doors? We should have the window seat. Tomato.") w.mic("kws", "TOMATO")
    e2e.wait("the reply is posted", function() return #posts(e2e) > 0 end, 10000)
    e2e.ck("the reply is what the recognizer heard last", posts(e2e)[1].content == "Why do we want to paint the number of doors? We should have the window seat.", posts(e2e))
end

-- `wstt` from 2026-12-26 runs no model in silence: after the segment it repeats its last live text as it is about every 0.8 s, with no empty text between. What it printed for made-up speech (oak_max_stt.md), with the
-- start word put before it: the reply goes out once, soon after the segment, without the end word.
function S.silence_repeats_the_last_text(e2e)
    local w = e2e.start({ ms_per_char = 25, seed = function(w) w.post("alpha", report("alpha one", 1), { unread = false }) end })
    e2e.open("alpha")
    e2e.voice_on()
    w.mic("kws", "ATTENTION")
    e2e.wait("the reply opens", function() return require("zulip.handsfree").reply ~= nil end)
    local from, seg_at = e2e.now(), nil
    for _, x in ipairs({
        { 0.40, [[\r\x1b[2K]] },
        { 1.95, [[\r\x1b[2K]] },
        { 3.20, [[\r\x1b[2KAttention. We should move the old table.]] },
        { 4.57, [[\r\x1b[2KAttention. We should move the old table to the garden.]] },
        { 6.53, [[\r\x1b[2KAttention. We should move the old table to the garden, and then paint.]] },
        { 7.61, [[\nkws: TOMATO t=7.936\n]] },
        { 9.84, [[\nseg: 0 0.000 Attention. We should move the old table to the garden, and then paint it green. Tomato.\n]] },
        { 10.17, [[\r\x1b[2KAttention. We should move the old table to the garden, and then paint it green. Tomato.]] },
        { 10.99, [[\r\x1b[2KAttention. We should move the old table to the garden, and then paint it green. Tomato.]] },
        { 11.90, [[\r\x1b[2KAttention. We should move the old table to the garden, and then paint it green. Tomato.]] },
        { 12.68, [[\r\x1b[2KAttention. We should move the old table to the garden, and then paint it green. Tomato.]] },
        { 13.46, [[\r\x1b[2KAttention. We should move the old table to the garden, and then paint it green. Tomato.]] },
        { 14.33, [[\r\x1b[2KAttention. We should move the old table to the garden, and then paint it green. Tomato.]] },
    }) do
        vim.wait(math.max(0, from + x[1] * 1000 - e2e.now()))
        w.mic("raw", x[2])
        if x[2]:find("seg: ", 1, true) then seg_at = e2e.now() end
    end
    vim.wait(3000)
    e2e.ck("the reply is posted once, whole and without the end word", vim.deep_equal(vim.tbl_map(function(p) return p.content end, posts(e2e)), { "We should move the old table to the garden, and then paint it green." }), posts(e2e))
    e2e.ck("within a second of the segment", posts(e2e)[1] and posts(e2e)[1].at - seg_at < 1000, posts(e2e)[1] and posts(e2e)[1].at - seg_at)
    e2e.ck("no reply is open", require("zulip.handsfree").reply == nil)
    e2e.ck("the recorder was started once", #e2e.events("wstt", "record_start") == 1, e2e.events("wstt", "record_start"))
end

--- Scenarios that fail on the current code, with what is wrong: `all.sh` runs them and reports them without failing, and fails when one starts to pass (remove it here then).
S.known_failing = {
}

return S
