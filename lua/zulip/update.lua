--- Self-update, like the web app: 🧑 "One thing that's very nice about the web app is that it can update itself ... Can we have some of that in
--- the Neovim app too? And it also needs to not introduce any bugs."
--- Every `config.update.check_hours` (and at start): fetch origin/main; if it is ahead, the checkout is clean and the new commit passed CI
--- (GitHub check runs of the `test` workflow, all successful), fast-forward to it, refresh the voice core, and say so. The new code is loaded in place
--- when idle (`zulip.reload`); only a changed voice core, or a failed reload, needs a restart (`:restart` where Neovim has it). A failing, pending or missing CI result is never taken.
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

M.pending = nil   -- the commit fetched and taken, waiting for a restart

--- Checks once; `manual` reports every outcome (`:ZulipUpdate`), the timer only reports an update.
function M.check(manual)
    local say = function(msg, level) if manual then vim.notify("zulip: " .. msg, level) end log("%s", msg) end
    git({ "fetch", "-q", "origin", "main" }, function(ok, _, err)
        if not ok then return say("checking for updates failed: " .. err, vim.log.levels.WARN) end
        git({ "rev-parse", "HEAD", "origin/main" }, function(_, out)
            local head, remote = unpack(vim.split(out, "\n"))
            if not remote or head == remote then return say(M.pending and ("updated to " .. M.pending:sub(1, 7) .. "; restart Neovim to use it") or "up to date") end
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
                            local core_err = files:find("lua/zulip/core.lua", 1, true) and require("zulip.core").download() or nil   -- a new voice core ABI
                            local reload = package.loaded["zulip.reload"]
                            -- 🧑 "The same should be true for Neovim plugin." (live reload): load the new code in place; a changed voice core (a loaded C library cannot be replaced) needs a restart
                            local in_place = reload and (package.loaded["zulip"] or {}).opts and not core_err and not files:find("lua/zulip/core.lua", 1, true)
                            local msg = ("nvim_zulip updated %s -> %s%s; %s"):format(head:sub(1, 7), remote:sub(1, 7),
                                core_err and (" (voice core download failed: " .. core_err .. ")") or "",
                                in_place and "reloading when idle" or ("restart Neovim to use it" .. (vim.fn.exists(":restart") == 2 and " (:restart)" or "")))
                            log("%s", msg)
                            vim.notify("zulip: " .. msg)
                            if in_place then
                                reload.when_idle(function(err)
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
    timer:start(15000, config.update.check_hours * 3600000, vim.schedule_wrap(function() M.check(false) end))
end

return M
