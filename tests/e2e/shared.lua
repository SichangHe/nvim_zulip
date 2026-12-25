--- Runs one scenario shared with the web app (agent_manager `zulip-voice/shared-tests/scenarios.json`, format in its README) on the real plugin:
--- `SHARED_TESTS=path/to/shared-tests nvim --headless -u NONE -l tests/e2e/shared.lua NAME` (`--list` prints the names; `--known` those known to fail in Neovim).
package.path = vim.fn.getcwd() .. "/tests/e2e/?.lua;" .. package.path
local dir = assert(vim.env.SHARED_TESTS, "SHARED_TESTS: the directory of scenarios.json")
local list = vim.json.decode(table.concat(vim.fn.readfile(dir .. "/scenarios.json"), "\n"))
list = vim.tbl_filter(function(s) return (s.only or "nvim") == "nvim" end, list)
local name = arg[1]
if name == "--list" or name == "--known" then
    local picked = vim.tbl_filter(function(s) return name == "--list" or (s.known_failing or {}).nvim ~= nil end, list)
    print(table.concat(vim.tbl_map(function(s) return s.name end, picked), " "))
    os.exit(0)
end
local s = vim.iter(list):find(function(x) return x.name == name end)
if not s then print("FAIL unknown scenario " .. tostring(name)) os.exit(2) end
local e2e = require("lib")

local BLIP_MS = 400
local function play()
    local ids, starts, said, prompts_from = {}, {}, {}, nil
    local w
    local function alias(id) for k, v in pairs(ids) do if v == id then return k end end return tostring(id) end
    local function post(m) ids[m.as] = w.post(m.topic or "alpha", m.text, { unread = m.unread, sender = m.by, days_ago = m.days_ago }) end
    w = e2e.start({ ms_per_char = 25, seed = function(world) w = world w.post("alpha", "Hello.", { unread = false }) for _, m in ipairs(s.seed or {}) do post(m) end end })
    if s.retired then   -- told by the voice service (`amh-state`), which the fake does not play
        for _, name in ipairs(s.retired) do require("zulip.voice").closed[name] = true end
        require("zulip.sidebar").refresh()
    end
    local config = require("zulip.config")
    config.voice.autoplay = s.autoplay ~= false
    --- Spies that call through; put on again after a live reload.
    local function spy()
        local nav, voice = require("zulip.nav"), require("zulip.voice")
        local event, say = nav.event, voice.say
        nav.event = function(key, e)
            local id, idx = e:match("^S (%d+) (%d+)$")
            if id then
                local run = require("zulip.player").run
                local item = vim.iter(run.items):find(function(it) return it.message.id == tonumber(id) end)
                starts[#starts + 1] = { id = tonumber(id), idx = tonumber(idx), text = (item.chunks[tonumber(idx) + 1]:gsub("\u{2029}", "")) }
            end
            return event(key, e)
        end
        -- a chunk stopped within `BLIP_MS` of its start (a sound of the app takes the line) and then started again was not heard the first time: so it is left out
        local log = voice.log
        voice.log = function(fmt, code, ms, superseded, ...)
            if fmt == "player: exit code %d after %d ms%s" and superseded ~= "" and ms < BLIP_MS and #starts > 0 then starts[#starts].blip = true end
            return log(fmt, code, ms, superseded, ...)
        end
        voice.say = function(text, done) said[#said + 1] = text return say(text, done) end
    end
    spy()
    local function player() return require("zulip.player") end
    local function hf() return require("zulip.handsfree") end
    local function conv() return require("zulip.conversation") end
    local function reading() return player().run ~= nil and player().run.state or "idle" end
    local function mode() return hf().in_command() and "command" or hf().reply ~= nil and "input" or "none" end
    local function posted()
        return vim.tbl_filter(function(m) return m.sender_id == 1 and m.stream_id ~= 12 and not vim.tbl_contains(vim.tbl_values(ids), m.id) end, w.messages())
    end
    local function quiet()
        local n, since = -1, vim.uv.now()
        e2e.wait("silence", function()
            if #starts ~= n or reading() == "playing" or reading() == "loading" then n, since = #starts, vim.uv.now() end
            return vim.uv.now() - since > 2500
        end, 60000)
    end
    local function word(role) return config.voice[role .. "_word"] end
    local n_segment, uncommitted = 0, ""
    local run = {
        post = post,
        edit = function(m) w.edit(ids[m.as], m.text) end,
        delete = function(as) w.delete(ids[as]) end,
        --- As a person speaks: a control word is spotted as it is said, the partial grows word group by word group. `s.one_partial`: the recognizer prints the utterance only once, whole.
        say = function(text)
            for before, role in (text .. "{}"):gmatch("([^{]*){(%a*)}") do
                before = vim.trim(before)
                if before ~= "" and not s.one_partial then w.say(before) vim.wait(200) end
                if role ~= "" then
                    if not s.spotter_misses then w.mic("kws", word(role):upper()) vim.wait(200) end
                    if not s.one_partial then w.say(word(role)) vim.wait(200) end
                end
            end
            local words = vim.trim((text:gsub("{(%a+)}", word)))
            if s.one_partial then w.say(words) end
            uncommitted = vim.trim(uncommitted .. " " .. words)
            vim.wait(1200)
        end,
        --- The recognizer commits what it heard so far as one segment (the real one: at the first pause after 8 s of audio).
        segment = function()
            w.commit(n_segment, uncommitted)
            n_segment, uncommitted = n_segment + 1, ""
            vim.wait(1200)
        end,
        pause = function(ms) vim.wait(ms) end,
        wait = function(c)
            if c.paused then e2e.wait("the reading is paused", function() return player().paused() end, 3000) end
            -- `started`: at once, also when a sound of the app is about to stop it; `reading`: with no sound playing or waiting
            local function on(as) return reading() == "playing" and not player().held() and not player().paused() and #starts > 0 and alias(starts[#starts].id) == as end
            if c.started then e2e.wait(c.started .. " is started", function() return on(c.started) end, 12000) end
            -- (a short message may be over already: started, never stopped, nothing playing any more)
            local function over(as) return reading() == "idle" and #starts > 0 and not starts[#starts].blip and alias(starts[#starts].id) == as end
            if c.reading then e2e.wait(c.reading .. " is read", function() return (on(c.reading) or over(c.reading)) and not hf().sound_busy() end, 12000) end
            if c.posted then e2e.wait(c.posted .. " posts", function() return #posted() >= c.posted end, 12000) end
            if c.mode then e2e.wait("mode " .. c.mode, function() return mode() == c.mode end, 12000) end
            if c.thread then e2e.wait("thread " .. c.thread, function() return conv().current.topic == c.thread end, 12000) end
            if c.quiet then quiet() end
        end,
        tap = function(as)   -- the cursor on the message, then the key that reads from it
            local cur = conv().current
            local buf = conv().bufs[cur.key]
            vim.api.nvim_set_current_win(vim.fn.bufwinid(buf))
            local span = vim.iter(conv().shown[buf].spans):find(function(x) return x.id == ids[as] end)
            vim.api.nvim_win_set_cursor(0, { span.first, 0 })
            vim.api.nvim_feedkeys(config.voice.keys.read, "x", false)
        end,
        key = function(what)
            vim.api.nvim_set_current_win(vim.fn.bufwinid(conv().bufs[conv().current.key]))
            vim.api.nvim_feedkeys(config.voice.keys[what], "x", false)
        end,
        open = function(topic)
            local row = vim.iter(require("zulip.sidebar").rows):find(function(r) return r.topic == topic end)
            conv().open(row)
        end,
        type = function(text)
            conv().compose(conv().current)
            vim.api.nvim_buf_set_lines(0, 0, -1, false, vim.split(text, "\n"))
            vim.cmd.write()
        end,
        net = function(on) w.net(on) end,
        update = function()
            local result
            require("zulip.reload").at_once(function(err) result = err or "ok" end)
            e2e.wait("the reload is done", function() return result ~= nil end, 10000)
            e2e.ck("the reload succeeded", result == "ok", result)
            e2e.watch_earcons()
            config = require("zulip.config")
            spy()
            if s.voice ~= false then e2e.wait("voice control is on again", function() return hf().on end) end
        end,
        autoplay = function(on) if config.voice.autoplay ~= on then vim.cmd("ZulipAutoplay") end end,
    }
    require("zulip.state").handsfree = s.voice ~= false   -- as left on in the session before: it comes back when the first conversation opens
    e2e.open(s.open or "alpha")
    if s.voice ~= false then e2e.wait("voice control on and the microphone records", function() return hf().on and #e2e.events("wstt", "record_start") > 0 end) end
    for _, step in ipairs(s.steps) do
        for what, a in pairs(step) do
            if vim.env.STEPS then print(e2e.now(), what, vim.inspect(a)) end
            run[what](a)
        end
    end
    quiet()
    local heard, last = {}, nil
    for i, c in ipairs(starts) do
        local again = starts[i + 1]
        if c.blip and again and again.id == c.id and again.idx == c.idx then goto continue end
        if last and last.id == c.id and last.idx + 1 == c.idx then heard[#heard] = heard[#heard] .. " " .. c.text else heard[#heard + 1] = alias(c.id) .. ": " .. c.text end
        last = c
        ::continue::
    end
    local got = {
        heard = heard, said = said, thread = conv().current.topic, mode = mode(),
        posted = vim.tbl_map(function(m) return m.subject .. ": " .. m.content end, posted()),
        unread = vim.tbl_map(function(m) return alias(m.id) end, vim.tbl_filter(function(m) return m.stream_id == 10 and m.sender_id ~= 1 and not vim.tbl_contains(m.flags, "read") end, w.messages())),
    }
    if vim.env.SHOW then print(name, vim.inspect(got)) end
    local function among(t) return vim.iter(said):any(function(x) return x:find(t, 1, true) ~= nil end) end
    for k, want in pairs(s.expect) do
        if k == "said" then for _, t in ipairs(want) do e2e.ck("says " .. t, among(t), said) end
        elseif k == "not_said" then for _, t in ipairs(want) do e2e.ck("does not say " .. t, not among(t), said) end
        else e2e.ck(k, vim.deep_equal(want, got[k]), { want = want, got = got[k] }) end
    end
end
local ok, err = xpcall(play, debug.traceback)
if not ok then e2e.ck(name .. " ran to the end", false, tostring(err)) end
e2e.finish(name)
