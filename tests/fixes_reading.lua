-- Offline tests of the 2026-11-29 reading fixes: `nvim --headless -u NONE -l tests/fixes_reading.lua`. Stubs the Zulip API; needs `ffmpeg` for the stand-in `wtts`.
vim.env.XDG_STATE_HOME = vim.fn.tempname()
vim.opt.rtp:prepend(vim.fn.getcwd())
local config = require("zulip.config")
local api, conv = require("zulip.api"), require("zulip.conversation")
local voice, player, hf = require("zulip.voice"), require("zulip.player"), require("zulip.handsfree")
local failures = 0
local function check(name, got, want)
    if not vim.deep_equal(got, want) then
        failures = failures + 1
        print(("FAIL %s: got %s, want %s"):format(name, vim.inspect(got), vim.inspect(want)))
    end
end
vim.notify = function() end
conv_messages = {}
-- reading: only others' messages, the cursor follows, local speech starts small
local queue = {}
api.account = { user_id = 1, site = "https://x.y" }
api.request = function(method, path, params, cb)
    if path == "/messages" and method == "GET" then
        queue[#queue + 1] = function() cb(nil, { messages = vim.deepcopy(conv_messages) }) end
    elseif path == "/register" then
        cb(nil, { queue_id = "reading-test", last_event_id = -1 })
    elseif path == "/events" then
        return { kill = function() end }
    else
        cb(nil, {})
    end
end
local function flush() while #queue > 0 do table.remove(queue, 1)() end end
local function message(id, sender, content) return { id = id, sender_id = sender, sender_full_name = "P" .. sender, timestamp = 0, content = content, flags = { "read" } } end
conv_messages = { message(1, 2, "From the agent."), message(2, 1, "My own words."), message(3, 2, "Agent again."), message(4, 1, "My last words.") }
local C = { key = "1/t", name = "c > t", stream_id = 1, topic = "t" }
conv.bufs, conv.shown, conv.left, conv.entering = {}, {}, {}, {}
conv.open(C)
flush()
local buf = conv.bufs[C.key]
local read_calls = {}
local real_read = player.read
player.read = function(_, _, messages, idx) read_calls[#read_calls + 1] = { vim.tbl_map(function(m) return m.id end, messages), idx } end
local function press_on(text)
    vim.api.nvim_win_set_cursor(0, { vim.fn.search(text, "nw"), 0 })
    vim.api.nvim_feedkeys(config.voice.keys.play, "x", false)
end
-- 🧑 "it would play. A message that I sent. If I press I on that message."
press_on("My own words")
check("play on an own message skips to the next agent message", read_calls, { { { 3 }, 0 } })
read_calls = {}
press_on("My last words")
check("play on an own last message does nothing", read_calls, {})
press_on("From the agent")
check("play on an agent message reads from it, through the next agent's", read_calls, { { { 1, 3 }, 0 } })
player.read = real_read

do -- 🧑 "it doesn't scroll together with where it is": a reload (each message marked read) does not turn following off
    local run = { buf = buf, key = C.key, following = true, i = 1, idx = 0, gen = 0, items = {}, state = "paused", paused = true }
    player.run = run
    vim.api.nvim_win_set_cursor(0, { vim.fn.search("My own words", "nw"), 0 })
    conv.load(C)
    flush()
    vim.wait(400)
    check("following survives a reload", run.following, true)
    player.run = nil
end

do -- 🧑 "move to the end of each chunk as soon as that chunk has played": the cursor sits on the last word of the chunk played before
    conv_messages = { message(1, 2, "First paragraph here.\n\nSecond paragraph there.\n\nThird one.") }
    conv.bufs, conv.shown = {}, {}
    vim.cmd("silent! %bwipeout!")
    conv.open(C)
    flush()
    buf = conv.bufs[C.key]
    config.voice.play_cmd = { "sleep", "30" }
    config.voice.local_tts = { vim.fn.getcwd() .. "/tests/fake/wtts" }
    config.voice.follow = true
    player.read(buf, C.key, { conv_messages[1] }, 1, function() end)
    local row = vim.fn.search("First paragraph here.", "nw")
    local cursor = vim.api.nvim_win_get_cursor(0)
    -- 🧑 "it still does not move the cursor according to where the readback is at": the cursor is at the start of the chunk being read
    check("cursor at the start of the chunk being read", cursor, { vim.fn.search("Second paragraph there.", "nw"), 0 })
    player.stop()
    player.read(buf, C.key, { conv_messages[1] }, 0, function() end)
    check("cursor at the start of the message for its first chunk", vim.api.nvim_win_get_cursor(0)[1], row)
    -- 🧑 "starting the play is so slow": the clip waited for is one chunk; the next ones are made while it plays
    -- (15 s: "nothing new to play" from the open above cannot be spoken here and becomes a tone, which `play_cmd` = sleep holds ~3.5 s before reading starts)
    check("local speech: the first bundle is one chunk", vim.wait(15000, function()
        return vim.iter(voice.log_lines()):any(function(l) return l:find("player: start sleep at chunk 0", 1, true) ~= nil end)
    end, 20), true)
    -- the requests of this reading (from chunk 0); the rest goes right behind the first (the core's `pace_first`), before a prompt rendered later
    local lines, from = voice.log_lines(), 1
    for i, l in ipairs(lines) do if l:find("from chunk 0", 1, true) then from = i end end
    local starts = vim.tbl_filter(function(l) return l:find("tts: %d chunk%(s%) from local speech") end, vim.list_slice(lines, from))
    check("local speech: one chunk first, then the next ones ahead", { starts[1] and starts[1]:match("tts: (%d) chunk"), starts[2] and starts[2]:match("tts: (%d) chunk") }, { "1", "2" })
end

do -- 🧑 2026-12-01 "It got stuck after switching to an urgent thread that redirects back. It could not resume the playback, even after I said resume"
    conv_messages = { message(1, 2, "Stuck paragraph one.\n\nStuck paragraph two.") }
    conv.bufs, conv.shown = {}, {}
    vim.cmd("silent! %bwipeout!")
    conv.open(C)
    flush()
    buf = conv.bufs[C.key]
    config.voice.play_cmd = { "sleep", "30" }
    player.read(buf, C.key, { conv_messages[1] }, 0, function() end)
    vim.wait(8000, function() return player.run and player.run.state == "playing" end, 20)
    player.hold()                                   -- command mode holds the reading
    player.run.held, player.run.holders = false, nil   -- a switch command drops the hold without resuming (release_after_command)
    check("left stuck: not playing, not paused", { player.run.state ~= "playing", player.run.paused or false }, { true, false })
    -- 🧑 "After switching. If autoplay is on, of course it should automatically play": a switch landing back on the same thread continues by itself
    player.hold()
    player.run.held, player.run.holders = false, nil
    config.voice.autoplay = true
    conv.open(C)
    flush()
    check("a switch back to the same thread continues the reading", vim.wait(8000, function() return player.run and player.run.state == "playing" end, 20), true)
    config.voice.autoplay = false
    player.stop()
end

do -- 🧑 "Why ... do you place the cursor back? To the beginning of the message after you finish talking": it stays at the end of what was read
    conv_messages = { message(1, 2, "Only paragraph, read to its end.") }
    conv.bufs, conv.shown = {}, {}
    vim.cmd("silent! %bwipeout!")
    conv.open(C)
    flush()
    buf = conv.bufs[C.key]
    config.voice.play_cmd = { "sh", "-c", "cat > /dev/null" }
    player.read(buf, C.key, { conv_messages[1] }, 0, function() end)
    check("reading ended", vim.wait(8000, function() return player.run == nil end, 20), true)
    flush()
    vim.wait(300)
    check("cursor stays at the last word read", vim.api.nvim_win_get_cursor(0), { vim.fn.search("Only paragraph", "nw"), #"Only paragraph, read to its end." - 1 })
end

do -- 🧑 "if I turn on autoplay, and then I. Manually open up the voice input. It doesn't pause": nothing new starts while a reply is open
    config.voice.autoplay = true
    hf.reply = {}
    player.autoplay(buf, C.key, { message(9, 2, "New agent message.") }, function() end)
    check("autoplay waits while a reply is open", player.run, nil)
    hf.reply = nil
end

do -- the engine is started ahead of the first clip
    require("zulip.local_tts").stop()
    require("zulip.local_tts").warm()
    check("engine warm before any clip", vim.wait(5000, function()
        return vim.iter(voice.log_lines()):any(function(l) return l:find("local tts: engine ready", 1, true) ~= nil end)
    end, 20), true)
    require("zulip.local_tts").stop()
end

do -- 🧑 "When I switched to a previous channel or thread, it did not resume playing": a reading cut off by switching away continues on return
    conv_messages = { message(1, 2, "One part.\n\nTwo part.\n\nThree part.") }
    conv.bufs, conv.shown = {}, {}
    vim.cmd("silent! %bwipeout!")
    conv.open(C)
    flush()
    local b = conv.bufs[C.key]
    require("zulip.nav").messages(C.key, conv.shown[b])
    require("zulip.nav").event(C.key, "S 1 1")   -- the reading stopped in its second chunk when the human switched away (the core keeps where)
    player.stop()
    config.voice.autoplay = true
    config.voice.play_cmd = { "sleep", "30" }
    conv.open({ key = "1/other", name = "c > other", stream_id = 1, topic = "other" })
    flush()
    conv.open(C)
    flush()
    check("switching back resumes the cut-off reading", vim.wait(3000, function()
        return vim.iter(voice.log_lines()):any(function(l) return l:find("conversation: reading 1/t from message 1 chunk 1", 1, true) ~= nil end)
    end, 20), true)
    player.stop()
    check("buffer still valid", vim.api.nvim_buf_is_valid(b), true)
end

do -- 🧑 URGENT "I presume I'm sending messages to the wrong agents": after switching back to an existing buffer, voice replies must go to that conversation
    local hf = require("zulip.handsfree")
    conv_messages = { message(1, 2, "Hello.") }
    conv.bufs, conv.shown = {}, {}
    vim.cmd("silent! %bwipeout!")
    local A = { key = "1/a", name = "c > a", stream_id = 1, topic = "a" }
    local B = { key = "1/b", name = "c > b", stream_id = 1, topic = "b" }
    hf.on = true
    conv.open(A); flush()
    hf.ctx = conv.ctxs[A.key]
    conv.open(B); flush()
    conv.open(A); flush()
    check("hands-free context follows the open conversation", hf.ctx == conv.ctxs[A.key], true)
    local buf = hf.ctx.compose()
    check("its compose buffer is that conversation's", vim.b[buf].zulip_conversation and vim.b[buf].zulip_conversation.key, A.key)
    hf.on = false
    -- 🧑 2026-12-07 "it doesn't play even after I said resume. I see there are something to play": the core's `Play` with nothing loaded and no reading cut off reads the unread messages of the thread shown
    local abuf = conv.bufs[A.key]
    player.last, config.voice.autoplay = {}, false
    config.voice.play_cmd = { "sleep", "30" }
    check("nothing unread: nothing starts", conv.read_unread(abuf, A), false)
    conv.shown[abuf].unread[1] = true
    check("unread messages start", conv.read_unread(abuf, A), true)
    check("the reading runs", player.run ~= nil, true)
    player.stop()
end

do -- 🧑 "make the urgent channels just redirect the human to the real channels"
    local sidebar = require("zulip.sidebar")
    local real_rows = sidebar.rows
    local amh = { key = "1/x", name = "AMH > x", channel = "AMH", stream_id = 1, topic = "x" }
    sidebar.rows = { amh }
    conv_messages = { message(1, 2, "Hi.") }
    local marked
    local real_request = api.request
    api.request = function(method, path, params, cb)
        if path == "/messages/flags/narrow" then marked = params.narrow[2].operand end
        return real_request(method, path, params, cb)
    end
    conv.open({ key = "9/x", name = "urgent > x", channel = "urgent", stream_id = 9, topic = "x" })
    flush()
    api.request = real_request
    check("urgent thread opens the AMH thread", conv.current.key, "1/x")
    check("the urgent thread is marked read, so it does not redirect again", marked, "x")
    sidebar.rows = real_rows
end

do -- 🧑 "The cursor still does not move as the playback goes": a reading that autoplay starts inside a reload keeps its first cursor move (the reload's view restore undid it)
    player.stop()
    player.last, conv.resume_on_load = {}, {}
    config.voice.autoplay, config.voice.follow = true, true
    config.voice.play_cmd = { "sleep", "30" }
    local unread = message(501, 2, "First part here.\n\nSecond part here.")
    unread.flags = {}
    conv_messages = {}
    conv.bufs, conv.shown, conv.current = {}, {}, nil
    vim.cmd("silent! %bwipeout!")
    conv.open(C)
    flush()
    conv_messages = { unread }
    conv.load(C)
    flush()
    vim.wait(100)
    check("autoplay started inside a reload: cursor on the chunk being read", vim.api.nvim_win_get_cursor(0)[1], vim.fn.search("First part here.", "nw"))
    check("and the move is logged", vim.iter(voice.log_lines()):any(function(l) return l:find("player: cursor to ", 1, true) ~= nil end), true)
    player.stop()
end

do -- 🧑 2026-12-01 "the cursor is not moving with the playback" (no cursor line in 10 minutes of log): a saved `follow = false` must not outlive the session
    local state = require("zulip.state")
    vim.fn.mkdir(vim.fs.dirname(state.path()), "p")
    vim.fn.writefile({ vim.json.encode({ follow = false, speed = 1.3 }) }, state.path())
    config.voice.follow, config.voice.speed = true, 1.0
    state.apply(nil)
    check("saved follow is ignored, other settings restored", { config.voice.follow, config.voice.speed }, { true, 1.3 })
    config.voice.speed = 1.0
end

os.exit(failures == 0 and 0 or 1)
