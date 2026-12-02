--- Load new code in place after a self-update, 🧑 "The web app should not refresh itself. It should live reload the script it's running. The same should be true for Neovim plugin."
--- When idle: remember what the human has open, stop the old modules (timers, processes, autocmds, buffers with keymaps bound to old closures),
--- unload `zulip.*`, run `setup` again with the same options, and reopen the windows. On failure the old modules are put back and set up again.
--- Kept loaded: `zulip.core`, because LuaJIT cannot unload a C library (`update` restarts instead when that file changed).
--- This module is the code that was running, so it only uses what the running modules have: `package.loaded`, `setup`, `toggle`, `open`.
local M = {}

local RETRY_MS = 30000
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

--- Why now is no time to reload, or `nil` when idle.
local function busy()
    local player, voice, handsfree, conv = mod("player"), mod("voice"), mod("handsfree"), mod("conversation")
    if player and player.run then
        return "playing"
    elseif voice and (voice.session or voice.busy()) then
        return "dictating"
    elseif handsfree and handsfree.reply then
        return "a hands-free reply is open"
    end
    for _, buf in pairs(conv and conv.composes or {}) do
        if vim.api.nvim_buf_is_valid(buf) and vim.trim(table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")) ~= "" then
            return "unsent compose text"
        end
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
        current = conv.current, previous = conv.previous, left = conv.left, last = mod("player").last,
        handsfree = mod("handsfree").on, autoplay = config.voice.autoplay, follow = config.voice.follow,
        focus = vim.api.nvim_get_current_win(), wins = {},
    }
    local key_of = {}
    for key, buf in pairs(conv.bufs) do
        key_of[buf] = key
    end
    for _, win in ipairs(vim.api.nvim_list_wins()) do
        local buf = vim.api.nvim_win_get_buf(win)
        local view = vim.api.nvim_win_call(win, vim.fn.winsaveview)
        if vim.api.nvim_win_get_config(win).relative == "" then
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
    call("handsfree", "shutdown")
    call("voice", "shutdown")
    call("local_tts", "stop")
    call("events", "stop_all")
    call("sidebar", "stop")
    call("conversation", "shutdown")
    call("update", "stop")
    vim.wait(WAIT_LISTENER_MS, function()
        return not (mod("voice") and mod("voice").listener)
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
    conv.left, require("zulip.player").last = snap.left, snap.last
    conv.reopening = true   -- reopening the windows is not a switch: nothing is announced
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
    if vim.api.nvim_win_is_valid(snap.focus) then
        vim.api.nvim_set_current_win(snap.focus)
    end
end

--- Reload now when idle. Returns `"busy", why`, `"ok"`, or `"failed", err` (the old code is running again then).
function M.now()
    local why = busy()
    if why then
        return "busy", why
    end
    local snap = snapshot()
    local old = {}
    for name, m in pairs(package.loaded) do
        if (name == "zulip" or name:match("^zulip%.")) and name ~= "zulip.core" then
            old[name] = m
        end
    end
    --- Make `mods` (the old modules, or `nil` for the code on disk) the loaded ones and set them up.
    local function up(mods)
        for name in pairs(package.loaded) do
            if (name == "zulip" or name:match("^zulip%.")) and name ~= "zulip.core" then
                package.loaded[name] = nil
            end
        end
        for name, m in pairs(mods or {}) do
            package.loaded[name] = m
        end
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
        return "ok"
    end
    local back_ok, back_err = up(old)
    if not back_ok then
        return "failed", ("%s; and the old code did not come back: %s"):format(err, back_err)
    end
    return "failed", tostring(err)
end

local timer
--- Reload when idle, trying again every `RETRY_MS`; `on_done(err)` runs once, with `nil` on success.
function M.when_idle(on_done)
    if timer then
        return
    end
    local function attempt()
        local status, err = M.now()
        if status == "busy" then
            return
        end
        timer:stop()
        timer:close()
        timer = nil
        on_done(status == "failed" and err or nil)
    end
    timer = vim.uv.new_timer()
    timer:start(0, RETRY_MS, vim.schedule_wrap(attempt))
end

return M
