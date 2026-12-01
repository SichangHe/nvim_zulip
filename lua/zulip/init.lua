--- Entry point: options, the `:Zulip` command, and global mappings.
local config = require("zulip.config")

local M = {}

--- Merge `opts` into the options, then define the command and mappings.
--- The options `setup` got, which a reload passes again.
M.opts = nil

function M.setup(opts)
    M.opts = opts or {}
    require("zulip.reload")   -- loaded now, so it matches the code running
    for key, value in pairs(vim.tbl_deep_extend("force", config, opts or {})) do
        config[key] = value
    end
    local toggle = require("zulip.sidebar").toggle
    vim.api.nvim_create_user_command("Zulip", toggle, {})
    require("zulip.state").apply(opts)
    -- the group is cleared here so that setting up again (a reload) leaves one of each
    vim.api.nvim_create_autocmd("VimLeavePre", {
        group = vim.api.nvim_create_augroup("zulip", { clear = true }),
        callback = function()
            require("zulip.events").stop_all()
            require("zulip.local_tts").stop()
        end,
    })
    require("zulip.notify").start()
    require("zulip.update").start()
    -- speech on the Mac by default when wstt / wtts (formerly mac-stt / mac-tts) are installed and no `via` is set
    local v = config.voice
    if #v.via == 0 then
        for _, name in ipairs({ "wstt", "mac-stt" }) do
            if #v.local_stt == 0 and vim.fn.executable(name) == 1 then
                v.local_stt = { name }
            end
        end
        for _, name in ipairs({ "wtts", "mac-tts" }) do
            if #v.local_tts == 0 and vim.fn.executable(name) == 1 then
                v.local_tts = { name }
            end
        end
    end
    require("zulip.local_tts").warm()
    local voice = require("zulip.voice")
    local player = require("zulip.player")
    vim.api.nvim_create_user_command("ZulipSwitch", function(command)
        require("zulip.switch").run(command.args)
    end, { nargs = "?" })
    vim.api.nvim_create_user_command("ZulipStop", player.stop, {})
    vim.api.nvim_create_user_command("ZulipVoiceCheck", voice.check, {})
    vim.api.nvim_create_user_command("ZulipVoiceLog", voice.send_log, {})
    vim.api.nvim_create_user_command("ZulipVoiceDevice", function(command)
        voice.choose_device(command.args)
    end, { nargs = "?" })
    vim.api.nvim_create_user_command("ZulipAutoplay", function()
        config.voice.autoplay = not config.voice.autoplay
        require("zulip.local_tts").warm()
        require("zulip.state").save()
        player.paint()
    end, {})
    if config.keys.toggle then
        vim.keymap.set("n", config.keys.toggle, toggle, { desc = "Zulip: show or hide conversations" })
    end
end

return M
