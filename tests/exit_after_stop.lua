-- Offline test (2026-12-18): `nvim --headless -u NONE -l tests/exit_after_stop.lua`.
-- Kept fixed: "tests/pause_after_start.lua died of SIGPIPE at exit" (2026-12-15, core/BUGS.md): quitting right after a stop, while the local speech engine
-- still had look-ahead work, exited 141 with no output. The plugin's exit hook (`require("zulip").leave`, run at VimLeavePre) ends the engine first.
-- Runs a child nvim that reads, stops and exits at once, many times: every exit must be 0 (without the hook: SIGPIPE in 10 of 10 runs on the M1, 2026-12-18).
if vim.env.EXIT_AFTER_STOP_CHILD then
    vim.env.XDG_STATE_HOME = vim.fn.tempname()
    vim.opt.rtp:prepend(vim.fn.getcwd())
    local config = require("zulip.config")
    local voice, player = require("zulip.voice"), require("zulip.player")
    vim.notify = function() end
    config.voice.local_tts = { vim.fn.getcwd() .. "/tests/fake/wtts" }
    config.voice.play_cmd = { "sh", "-c", "cat > /dev/null; sleep 2" }
    if vim.env.EXIT_AFTER_STOP_CHILD ~= "nohook" then
        vim.api.nvim_create_autocmd("VimLeavePre", { callback = require("zulip").leave })
    end
    local starts = 0
    local real_log = voice.log
    voice.log = function(fmt, ...)
        if fmt:match("^player: start") then starts = starts + 1 end
        return real_log(fmt, ...)
    end
    local text = ("Long sentence here. "):rep(10) .. "\n\nShort one.\n\nAnother one here.\n\nAnd the last."
    local buf = vim.api.nvim_create_buf(false, true)
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, "\n"))
    player.read(buf, "k", { { id = 1, sender_id = 2, sender_full_name = "P2", timestamp = 0, content = text, flags = { "read" } } }, 0, function() end)
    -- stopped once the first chunk plays: the engine is still making the look-ahead chunks
    if not vim.wait(10000, function() return starts >= 1 end, 5) then os.exit(3) end
    player.stop()
    os.exit(0)
end

local runs, bad = tonumber(vim.env.EXIT_AFTER_STOP_RUNS or "10"), {}
for i = 1, runs do
    local r = vim.system({ "nvim", "--headless", "-u", "NONE", "-l", "tests/exit_after_stop.lua" },
        { env = { EXIT_AFTER_STOP_CHILD = vim.env.EXIT_AFTER_STOP_HOOK or "1" }, stdin = false }):wait(30000)
    -- a death by signal is `signal` (13 for SIGPIPE) with `code` 0
    if r.code ~= 0 or r.signal ~= 0 then bad[#bad + 1] = ("run %d: exit %d signal %d %s"):format(i, r.code, r.signal, (r.stdout or "") .. (r.stderr or "")) end
end
if #bad > 0 then print(("FAIL exit after a stop: %d of %d runs\n%s"):format(#bad, runs, table.concat(bad, "\n"))) os.exit(1) end
print(("ok: %d exits right after a stop, all 0"):format(runs))
os.exit(0)
