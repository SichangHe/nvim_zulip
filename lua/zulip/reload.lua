--- Load new code in place after a self-update, 🧑 "The web app should not refresh itself. It should live reload the script it's running. The same should be true for Neovim plugin."
--- At any time (🧑 2026-12-02 "plane flying while swapping parts": the human is rarely idle with voice control on): remember what the human has open, stop the old modules (timers, processes, autocmds, buffers with keymaps bound to old closures),
--- unload `zulip.*`, run `setup` again with the same options, and reopen the windows. On failure the old modules are put back and set up again.
--- Kept loaded: `zulip.core`, because LuaJIT cannot unload a C library (`update` restarts instead when that file changed).
--- This module is the code that was running, so it only uses what the running modules have: `package.loaded`, `setup`, `toggle`, `open`.
local M = {}

local WAIT_LISTENER_MS = 3000

local function mod(name)
    local m = package.loaded["zulip." .. name]
    return type(m) == "table" and m or nil   -- a module that failed to load leaves a marker
end

--- Calls `name.fn(...)` of a loaded module, ignoring errors and missing functions.
local function call(name, fn, ...)
    local m = mod(name)
    if type(m) == "table" and m[fn] then
        pcall(m[fn], ...)
    end
end

local function zulip_bufs()
    return vim.tbl_filter(function(buf)
        return vim.api.nvim_buf_get_name(buf):match("^zulip[%-a-z]*://") ~= nil or vim.bo[buf].filetype == "zulip"
    end, vim.api.nvim_list_bufs())
end

--- What the human has open, with live values the new code must not lose.
local function snapshot()
    local conv, sidebar, config = mod("conversation"), mod("sidebar"), mod("config")
    local snap = {
        opts = package.loaded["zulip"].opts,
        account = (mod("api") or {}).account,   -- 2026-11-30 reload failed at api.lua:31: the fresh api had no account yet when reopened windows made requests
        current = conv.current, previous = conv.previous, left = conv.left, nav = mod("nav") and (function() local ok, d = pcall(mod("nav").dump) return ok and d or nil end)(), last = mod("player") and mod("player").last, reads = mod("reads") and mod("reads").pending,
        handsfree = mod("handsfree").on, autoplay = config.voice.autoplay, follow = config.voice.follow,
        focus = vim.api.nvim_get_current_win(), wins = {}, composes = {},
    }
    -- carried across: the reading (the voice core's positions, `nav.lua`; the key says which conversation was being read), an open reply or command mode, a dictation, unsent compose text
    local run, hf, voice = mod("player").run, mod("handsfree"), mod("voice")
    if run and not require("zulip.player").paused() and not require("zulip.player").held() then snap.reading = run.key end
    local in_command = hf.in_command and hf.in_command()
    if hf.reply and not hf.reply.command then snap.session = "reply" elseif in_command or (hf.reply and hf.reply.command) then snap.session = "command" end
    if voice and voice.session then snap.dictating = conv.current and conv.current.key end
    for key, cbuf in pairs(conv.composes or {}) do
        if vim.api.nvim_buf_is_valid(cbuf) then
            local text = table.concat(vim.api.nvim_buf_get_lines(cbuf, 0, -1, false), "\n")
            if vim.trim(text) ~= "" then snap.composes[key] = { conversation = conv.convs[key] or conv.compose_of[cbuf], lines = vim.api.nvim_buf_get_lines(cbuf, 0, -1, false), shown = vim.fn.bufwinid(cbuf) ~= -1 } end
        end
    end
    local key_of = {}
    for key, buf in pairs(conv.bufs) do
        key_of[buf] = key
    end
    snap.sizes, snap.equalalways = {}, vim.o.equalalways
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        local buf = vim.api.nvim_win_get_buf(win)
        local view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
        if vim.api.nvim_win_get_config(win).relative == "" then
            snap.sizes[win] = { vim.api.nvim_win_get_width(win), vim.api.nvim_win_get_height(win) }
            if buf == sidebar.buf then
                snap.sidebar = { win = win, row = view.lnum }
            elseif key_of[buf] and vim.b[buf].zulip_conversation then
                local shown = conv.shown[buf]
                snap.wins[#snap.wins + 1] = { win = win, conversation = vim.b[buf].zulip_conversation }
                if shown then   -- where this window was, by message, as `conversation.left` wants it
                    conv.left[key_of[buf]] = { lnum = view.lnum, topline = view.topline, at = conv.span_at(shown.spans, view.lnum), top = conv.span_at(shown.spans, view.topline) }
                end
            end
        end
    end
    return snap
end

--- Stop whatever the loaded modules run and remove every zulip buffer (their keymaps and autocmds die with them); windows keep a blank buffer.
local function teardown(snap)
    call("player", "stop")
    call("voice", "detach_listener")   -- the running wstt stays, for the new modules
    call("handsfree", "shutdown")
    call("voice", "shutdown")
    call("local_tts", "stop")
    call("events", "stop_all")
    call("sidebar", "stop")
    call("conversation", "shutdown")
    call("update", "stop")
    call("watchdog", "stop")
    call("reads", "stop")
    call("recent", "shutdown")
    -- 🧑 2026-12-04 "voice control is dead after the live reload": the old `wstt record` still held the microphone when the new one started (the wait was cut to 500 ms,
    -- and the old process had only been asked to stop), so the new stream heard nothing. Wait until the old process is gone; kill it hard after a second.
    local v = mod("voice")
    local pid = v and v.listener and v.listener.recorder and v.listener.recorder.proc and v.listener.recorder.proc.pid
    local began = vim.uv.now()
    local killed = false
    vim.wait(WAIT_LISTENER_MS, function()
        if pid and not killed and vim.uv.now() - began > 2500 and vim.uv.kill(pid, 0) == 0 then
            killed = true
            pcall(vim.uv.kill, pid, 9)
        end
        return not (mod("voice") and mod("voice").listener) and not (pid and vim.uv.kill(pid, 0) == 0)
    end, 20)
    local toggle = mod("config") and mod("config").keys.toggle
    if toggle then
        pcall(vim.keymap.del, "n", toggle)
    end
    for _, buf in ipairs(zulip_bufs()) do
        for _, win in ipairs(vim.fn.win_findbuf(buf)) do
            local blank = vim.api.nvim_create_buf(false, true)
            vim.bo[blank].bufhidden = "wipe"
            vim.api.nvim_win_set_buf(win, blank)
        end
        vim.api.nvim_buf_delete(buf, { force = true })
    end
end

--- Reopen conversation `c` in `win`, or hidden when `win` is gone (then a temporary float holds it).
local function open_in(win, c)
    local float
    if not (win and vim.api.nvim_win_is_valid(win)) then
        float = vim.api.nvim_open_win(vim.api.nvim_create_buf(false, true), false, { relative = "editor", width = 1, height = 1, row = 0, col = 0 })
        win = float
    end
    vim.api.nvim_set_current_win(win)
    require("zulip.conversation").open(c)
    if float then
        vim.api.nvim_win_close(float, true)
    end
end

--- Put back what `snap` holds in the freshly set up plugin.
local function restore(snap)
    local config, conv, state = require("zulip.config"), require("zulip.conversation"), require("zulip.state")
    config.voice.autoplay, config.voice.follow = snap.autoplay, snap.follow
    require("zulip.local_tts").warm()
    conv.left = snap.left
    pcall(require("zulip.nav").restore, snap.nav or require("zulip.nav").from_last(snap.last))
    pcall(require("zulip.reads").restore, snap.reads)   -- read here, not yet confirmed by the server: still read, sent again   -- a reload from before the core kept positions: its `player.last`
    conv.reopening = true   -- reopening the windows is not a switch: nothing is announced
    -- 🧑 2026-12-04 "after a reload the windows get equal widths, but the sidebar should be narrow": splits and closes while the windows come back re-equalize them;
    -- that is off meanwhile, and every window gets its size back at the end.
    local equalalways = vim.o.equalalways
    vim.o.equalalways = false
    local current_win
    for _, w in ipairs(snap.wins) do
        if snap.current and w.conversation.key == snap.current.key then
            current_win = w.win
        else
            open_in(w.win, w.conversation)
        end
    end
    if snap.current then
        state.handsfree = snap.handsfree   -- taken by the next new conversation buffer, which is the current one
        open_in(current_win, snap.current)
    end
    conv.reopening = false
    conv.previous = snap.previous
    if snap.sidebar then
        local sidebar = require("zulip.sidebar")
        sidebar.toggle()
        local win = vim.api.nvim_get_current_win()
        if vim.api.nvim_win_is_valid(snap.sidebar.win) and #vim.api.nvim_tabpage_list_wins(0) > 1 and snap.sidebar.win ~= win then
            vim.api.nvim_win_close(snap.sidebar.win, true)   -- the blank window teardown left
        end
        local tries = 0
        local function row()   -- the rows arrive with the first refresh
            tries = tries + 1
            local ok = vim.api.nvim_win_is_valid(win) and pcall(vim.api.nvim_win_set_cursor, win, { snap.sidebar.row, 0 })
            if not ok and tries < 50 and vim.api.nvim_win_is_valid(win) then
                vim.defer_fn(row, 200)
            end
        end
        row()
        if snap.focus == snap.sidebar.win then
            snap.focus = win
        end
    end
    for _, c in pairs(snap.composes) do   -- unsent text comes back in its compose buffer (shown again when it was)
        if c.conversation then
            local keep = vim.api.nvim_get_current_win()
            conv.compose(c.conversation)
            local buf = conv.composes[c.conversation.key]
            vim.api.nvim_buf_set_lines(buf, 0, -1, false, c.lines)
            if not c.shown and vim.fn.bufwinid(buf) ~= -1 then vim.api.nvim_win_close(vim.fn.bufwinid(buf), true) end
            if vim.api.nvim_win_is_valid(keep) then vim.api.nvim_set_current_win(keep) end
        end
    end
    local function sizes_back()
        local sidebar_win = require("zulip.sidebar").window and require("zulip.sidebar").window()
        for win, size in pairs(snap.sizes or {}) do
            if vim.api.nvim_win_is_valid(win) and win ~= sidebar_win and vim.api.nvim_win_get_config(win).relative == "" then
                pcall(vim.api.nvim_win_set_width, win, size[1])
                pcall(vim.api.nvim_win_set_height, win, size[2])
            end
        end
        if sidebar_win then
            vim.wo[sidebar_win].winfixwidth = true
            pcall(vim.api.nvim_win_set_width, sidebar_win, config.sidebar_width)
        end
    end
    sizes_back()
    vim.o.equalalways = equalalways   -- turning it back on equalizes the windows once: so the sizes are put back again
    sizes_back()
    if vim.api.nvim_win_is_valid(snap.focus) then
        vim.api.nvim_set_current_win(snap.focus)
    end
    M.carry_on(snap)
end

--- Once the new code is up: the reading continues where it was, voice control reopens the session it had, a dictation starts again.
--- (The listener takes a moment to start; the conversation's messages arrive with the first load.)
local after_carry   -- what to do once the session is back (the reload tone): the core drops that tone while the human is in a session or dictates, so it comes after they are restored
local function carried()
    local f = after_carry
    after_carry = nil
    if f then vim.defer_fn(f, 300) end
end
function M.carry_on(snap)
    if not (snap.reading or snap.session or snap.dictating) then return carried() end
    local tries = 0
    local function step()
        tries = tries + 1
        local conv, hf, player = require("zulip.conversation"), require("zulip.handsfree"), require("zulip.player")
        local c = snap.current
        local buf = c and conv.bufs[c.key]
        local ready = buf and conv.shown[buf] and (not snap.handsfree or hf.on)
        if not ready then
            if tries < 100 then vim.defer_fn(step, 100) else carried() end
            return
        end
        if snap.reading and c.key == snap.reading and not player.run then conv.resume_reading(buf, c) end
        if snap.session == "reply" and not hf.reply then hf.kws("ATTENTION", { id = 0 }, 0) elseif snap.session == "command" and not hf.reply and not (hf.in_command and hf.in_command()) then hf.kws(hf.control_words():upper(), { id = 0 }, 0) end
        if snap.dictating and not require("zulip.voice").session and conv.composes[snap.dictating] then require("zulip.voice").dictate(conv.composes[snap.dictating]) end
        carried()
    end
    vim.schedule(step)
end

--- Reload now. Returns `"ok"` or `"failed", err` (the old code is running again then).
function M.now()
    local snap = snapshot()
    local old = {}
    for name, m in pairs(package.loaded) do
        if (name == "zulip" or name:match("^zulip%.")) and (name ~= "zulip.core" or M.new_core) then
            old[name] = m
        end
    end
    --- Make `mods` (the old modules, or `nil` for the code on disk) the loaded ones and set them up.
    local function up(mods)
        for name in pairs(package.loaded) do
            if (name == "zulip" or name:match("^zulip%.")) and (name ~= "zulip.core" or M.new_core) then
                package.loaded[name] = nil
            end
        end
        for name, m in pairs(mods or {}) do
            package.loaded[name] = m
        end
        if not mods and M.new_core then package.loaded["zulip.core"] = M.new_core end   -- the library of the new version, loaded from its own file beside the old one
        if not mods and snap.account then
            require("zulip.api").account = snap.account
        end
        local ok, err = pcall(function()
            require("zulip").setup(snap.opts)
            restore(snap)
        end)
        if not ok then
            teardown(snap)
        end
        return ok, err
    end
    teardown(snap)
    local ok, err = up(nil)
    if ok then
        M.new_core = nil
        return "ok"
    end
    local stray = rawget(_G, "__zulip_stream")
    if stray and not (old["zulip.voice"] and old["zulip.voice"].detach_listener) and stray.pid then pcall(vim.uv.kill, stray.pid, 2) _G.__zulip_stream = nil end   -- code that cannot take it over
    local back_ok, back_err = up(old)
    M.new_core = nil
    if not back_ok then
        return "failed", ("%s; and the old code did not come back: %s"):format(err, back_err)
    end
    return "failed", tostring(err)
end

--- Reload now (at any time), then `on_done(err)` with `nil` on success (on failure the old code is back and running).
function M.at_once(on_done)
    vim.schedule(function()
        -- 🧑 2026-12-04 a live reload is heard: a short distinct sound, once, a core `Cue` (dropped while the human speaks, dictates or is in a session), after the session is back (`carry_on` plays it)
        after_carry = function() pcall(function() require("zulip.voice").earcon("reload") end) end
        local status, err = M.now()
        if status == "failed" then after_carry = nil else vim.notify("zulip: reloaded the plugin; voice control and reading carried on") end
        on_done(status == "failed" and err or nil)
    end)
end
M.when_idle = M.at_once   -- the name the first version of `update` used

return M
