--- Entry point: options, the `:Zulip` command, and global mappings.
local config = require("zulip.config")

local M = {}

--- Merge `opts` into the options, then define the command and mappings.
--- The options `setup` got, which a reload passes again.
M.opts = nil

--- On exit: save the layout and end every child process first (nvim's own teardown of a child it still writes to dies of SIGPIPE, exit 141).
function M.leave()
    pcall(require("zulip.sidebar").save_layout)
    require("zulip.events").stop_all()
    require("zulip.local_tts").stop()
end

function M.setup(opts)
    M.opts = opts or {}
    require("zulip.reload")   -- loaded now, so it matches the code running
    for key, value in pairs(vim.tbl_deep_extend("force", config, opts or {})) do
        config[key] = value
    end
    local toggle = require("zulip.sidebar").toggle
    vim.api.nvim_create_user_command("Zulip", toggle, {})
    vim.api.nvim_create_user_command("ZulipRecover", function()
        require("zulip.api").connect(config.zuliprc, function(err)
            if err then return vim.notify(err, vim.log.levels.ERROR) end
            require("zulip.outbox").recover_legacy()
        end)
    end, {})
    require("zulip.state").apply(opts)
    -- the group is cleared here so that setting up again (a reload) leaves one of each
    vim.api.nvim_create_autocmd("VimLeavePre", {
        group = vim.api.nvim_create_augroup("zulip", { clear = true }),
        callback = M.leave,
    })
    vim.api.nvim_create_autocmd("SessionLoadPost", {
        group = "zulip",
        callback = function() vim.schedule(function() pcall(require("zulip.sidebar").after_session) end) end,
    })
    require("zulip.notify").start()
    require("zulip.update").start()
    require("zulip.watchdog").start()
    -- speech on the Mac by default when wstt / wtts are installed and no `via` is set
    local v = config.voice
    if #v.via == 0 then
        if #v.local_stt == 0 and vim.fn.executable("wstt") == 1 then
            v.local_stt = { "wstt" }
        end
        if #v.local_tts == 0 and vim.fn.executable("wtts") == 1 then
            v.local_tts = { "wtts" }
        end
    end
    -- 🧑 "Nvim plugin does not run TTS locally??": say which speech is used and why, so a log shows it
    require("zulip.voice").log("speech: %s (via=%s, wtts on PATH=%s, wstt on PATH=%s)",
        #v.local_tts > 0 and ("local: " .. table.concat(v.local_tts, " ")) or "voice service",
        #v.via > 0 and table.concat(v.via, " ") or "none", tostring(vim.fn.executable("wtts") == 1), tostring(vim.fn.executable("wstt") == 1))
    require("zulip.local_tts").warm()
    local voice = require("zulip.voice")
    local player = require("zulip.player")
    vim.api.nvim_create_user_command("ZulipSwitch", function(command)
        require("zulip.switch").run(command.args)
    end, { nargs = "?" })
    vim.api.nvim_create_user_command("ZulipStop", player.stop, {})
    vim.api.nvim_create_user_command("ZulipKeywords", function(command)
        require("zulip.keywords").show(command.args)
    end, { nargs = "?", complete = function() return { "en", "zh" } end, desc = "Agent-control keywords (amh keywords --json)" })
    vim.api.nvim_create_user_command("ZulipVoiceCheck", voice.check, {})
    vim.api.nvim_create_user_command("ZulipVoiceLog", voice.send_log, {})
    -- 🧑 2026-12-20 "some way for the user to. Switch back to an earlier version of the core ... very easy too. Like perhaps, like a picker."
    vim.api.nvim_create_user_command("ZulipVoiceCore", function()
        local core = require("zulip.core")
        local items = { { label = "newest (follow updates)" } }
        for _, v in ipairs(core.versions()) do
            items[#items + 1] = { path = v.path, label = os.date("%Y-%m-%d %H:%M", v.mtime) .. "  " .. vim.fs.basename(v.path):match("^abi%d+%-(%x+)")
                .. (v.newest and "  (newest)" or "") .. (v.pinned and "  (pinned)" or "") .. (v.path == core.loaded_path and "  (running)" or "") }
        end
        vim.ui.select(items, { prompt = "Voice core version", format_item = function(i) return i.label end }, function(choice)
            if not choice then return end
            core.pin(choice.path)
            require("zulip.update").core_refresh(function(err, changed)
                if err then return vim.notify("zulip voice: core not usable (" .. err .. ")", vim.log.levels.WARN) end
                if not changed then return vim.notify("zulip voice: core " .. choice.label .. " (already running)") end
                vim.notify("zulip voice: core " .. choice.label .. ", reloading now")
                require("zulip.reload").at_once(function(rerr)
                    if rerr then vim.notify("zulip voice: reload failed (" .. rerr .. "); restart Neovim to use it", vim.log.levels.WARN) end
                end)
            end, true)
        end)
    end, {})
    vim.api.nvim_create_user_command("ZulipVoiceLanguage", function(command)
        local l = command.args
        if l == "" then return vim.notify("zulip voice: language " .. config.voice.language) end
        if l ~= "en" and l ~= "zh" and l ~= "auto" then return vim.notify("zulip voice: language is en, zh or auto", vim.log.levels.WARN) end
        config.voice.language = l
        vim.notify("zulip voice: language " .. l .. " (hands-free uses it from its next start)")
    end, { nargs = "?", complete = function() return { "en", "zh", "auto" } end })
    vim.api.nvim_create_user_command("ZulipVoiceRecent", function(command)
        require("zulip.recent").command(command.args)
    end, { nargs = "?", complete = function() return { "on", "off" } end })
    if config.voice.recent then require("zulip.recent").watch() end
    vim.api.nvim_create_user_command("ZulipVoiceDevice", function(command)
        voice.choose_device(command.args)
    end, { nargs = "?" })
    vim.api.nvim_create_user_command("ZulipAutoplay", function()
        config.voice.autoplay = not config.voice.autoplay
        require("zulip.handsfree").push_config()
        require("zulip.local_tts").warm()
        require("zulip.state").save()
        player.paint()
    end, {})
    if config.keys.toggle then
        vim.keymap.set("n", config.keys.toggle, toggle, { desc = "Zulip: show or hide conversations" })
    end
end

return M
