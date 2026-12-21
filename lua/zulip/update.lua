--- Self-update, like the web app: 🧑 "One thing that's very nice about the web app is that it can update itself ... Can we have some of that in
--- the Neovim app too? And it also needs to not introduce any bugs."
--- Every `config.update.check_minutes` (1; and at start): fetch origin/main; if it is ahead, the checkout is clean and the new commit passed CI
--- (GitHub check runs of the `test` workflow, all successful), fast-forward to it, refresh the voice core, and say so. The new code is loaded in place
--- at once (`zulip.reload`); only a changed voice core, or a failed reload, needs a restart (`:restart` where Neovim has it). A failing, pending or missing CI result is never taken.
local config = require("zulip.config")
local M = {}

local REPO = "SichangHe/nvim_zulip"
--- The plugin's checkout: this file is <root>/lua/zulip/update.lua.
function M.root()
    return vim.fs.dirname(vim.fs.dirname(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2))))
end
local function git(args, on_done)
    vim.system(vim.list_extend({ "git", "-C", M.root() }, args), { text = true }, function(r)
        vim.schedule(function() on_done(r.code == 0, vim.trim(r.stdout or ""), vim.trim(r.stderr or "")) end)
    end)
end
local function log(fmt, ...)
    local args = { ... }
    pcall(function() require("zulip.voice").log("update: " .. fmt, unpack(args)) end)
end

--- Whether every CI check run of `sha` finished successfully (at least one exists).
function M.ci_green(sha, on_done)
    vim.system({ "curl", "-fsSL", "--max-time", "20", "-H", "Accept: application/vnd.github+json", ("https://api.github.com/repos/%s/commits/%s/check-runs"):format(REPO, sha) }, { text = true }, function(r)
        local ok, data = pcall(vim.json.decode, r.stdout or "")
        local runs = ok and type(data) == "table" and data.check_runs or {}
        local green = #runs > 0
        for _, run in ipairs(runs) do
            if run.status ~= "completed" or run.conclusion ~= "success" then green = false end
        end
        vim.schedule(function() on_done(green, #runs) end)
    end)
end

--- Refresh the voice core library: download it when the release asset changed (kept under its content's name), load it beside the running one and
--- hand it to the reload (`reload.new_core`). `done(core_err, changed)`; `core_err` set means a restart is needed to use the new core.
-- 🧑 2026-12-02 the core's code changes on almost every release while its ABI number stays: any change in the library's content is taken in place.
function M.core_refresh(done, no_download)
    local fresh, load_err = loadfile(M.root() .. "/lua/zulip/core.lua")
    if not fresh then
        return done(tostring(load_err), false)
    end
    local new = fresh()
    local download = no_download and function(cb) cb(nil) end or new.download
    download(function(err)
        if err then
            return done(err, false)
        end
        local running = package.loaded["zulip.core"]
        local path = new.current_path()
        if not path or (running and running.loaded_path == path) then
            return done(nil, false)
        end
        local ok, lib_err = pcall(new.lib)
        if not ok then
            return done(tostring(lib_err), true)
        end
        local reload = package.loaded["zulip.reload"]
        if reload then
            reload.new_core = new
        end
        done(nil, true)
    end)
end

M.pending = nil   -- the commit fetched and taken, waiting for a restart

--- Checks once; `manual` reports every outcome (`:ZulipUpdate`), the timer only reports an update.
function M.check(manual)
    local say = function(msg, level) if manual then vim.notify("zulip: " .. msg, level) end log("%s", msg) end
    git({ "fetch", "-q", "origin", "main" }, function(ok, _, err)
        if not ok then return say("checking for updates failed: " .. err, vim.log.levels.WARN) end
        git({ "rev-parse", "HEAD", "origin/main" }, function(_, out)
            local head, remote = unpack(vim.split(out, "\n"))
            if not remote or head == remote then
                if M.pending then return say("updated to " .. M.pending:sub(1, 7) .. "; restart Neovim to use it") end
                return M.core_refresh(function(core_err, changed)
                    local reload = package.loaded["zulip.reload"]
                    if core_err then
                        if not M.core_warned then
                            M.core_warned = true
                            vim.notify("zulip: new voice core not usable (" .. core_err .. (changed and "); restart Neovim to use it" or ")"), vim.log.levels.WARN)
                        end
                        return log("voice core: %s", core_err)
                    end
                    if not changed then return say("up to date") end
                    log("new voice core loaded beside the old one")
                    if reload and (package.loaded["zulip"] or {}).opts then
                        vim.notify("zulip: new voice core, reloading now")
                        reload.at_once(function(err)
                            log("%s", err and ("core reload failed: " .. err) or "reloaded with the new voice core")
                        end)
                    else
                        say("new voice core downloaded; restart Neovim to use it")
                    end
                end)
            end
            git({ "merge-base", "--is-ancestor", "HEAD", "origin/main" }, function(ancestor)
                if not ancestor then return say("local commits not on origin/main: not updating", vim.log.levels.WARN) end
                git({ "status", "--porcelain", "--untracked-files=no" }, function(_, dirty)
                    if dirty ~= "" then return say("local changes in the plugin: not updating", vim.log.levels.WARN) end
                    M.ci_green(remote, function(green, n)
                        if not green then return say(("new version %s not taken: its tests have not passed (%d check runs)"):format(remote:sub(1, 7), n)) end
                        git({ "merge", "--ff-only", "-q", remote }, function(merged, _, merr)
                            if not merged then return say("update failed: " .. merr, vim.log.levels.WARN) end
                            M.pending = remote
                            git({ "diff", "--name-only", head, remote }, function(_, files)
                            local reload = package.loaded["zulip.reload"]
                            -- 🧑 "The same should be true for Neovim plugin." (live reload): the new code is loaded in place at once, whatever the human is doing.
                            -- A changed voice core: LuaJIT cannot unload a C library, but the new core.lua names its library file by ABI, so the new library is loaded from its own
                            -- file beside the old one (`reload.new_core`); if that is impossible (download failed, declarations clash), a restart is needed and the human is told once.
                            M.core_refresh(function(core_err)
                            local in_place = reload and (package.loaded["zulip"] or {}).opts and not core_err
                            local msg = ("nvim_zulip updated %s -> %s%s; %s"):format(head:sub(1, 7), remote:sub(1, 7),
                                core_err and (" (voice core download failed: " .. core_err .. ")") or "",
                                in_place and "reloading now" or ("restart Neovim to use it" .. (vim.fn.exists(":restart") == 2 and " (:restart)" or "")))
                            log("%s", msg)
                            vim.notify("zulip: " .. msg)
                            if in_place then
                                reload.at_once(function(err)
                                    if not err then M.pending = nil end
                                    local done = err and ("reload failed (" .. err .. "); still running the old code, restart Neovim to use " .. remote:sub(1, 7)) or ("reloaded " .. remote:sub(1, 7))
                                    log("%s", done)
                                    vim.notify("zulip: " .. done, err and vim.log.levels.WARN or vim.log.levels.INFO)
                                end)
                            end
                            end)
                            end)
                        end)
                    end)
                end)
            end)
        end)
    end)
end

local timer
--- Stop the periodic check (a reload).
function M.stop()
    if timer then
        timer:stop()
        timer:close()
        timer = nil
    end
end
function M.start()
    vim.api.nvim_create_user_command("ZulipUpdate", function() M.check(true) end, { desc = "Update nvim_zulip now (only to a version whose tests passed)" })
    if not config.update.auto then return end
    timer = timer or vim.uv.new_timer()
    -- every minute: a new commit is taken about a minute after its tests pass (a fetch is one cheap request)
    timer:start(15000, (config.update.check_minutes or config.update.check_hours * 60) * 60000, vim.schedule_wrap(function() M.check(false) end))
end

return M
