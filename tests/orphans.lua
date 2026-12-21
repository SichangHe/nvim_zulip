-- No child of the plugin outlives its Neovim (`guard.lua`): a Neovim killed with SIGKILL, and one that quits normally, leave no recorder,
-- engine or player behind; the startup reaping stops only recorders whose Neovim is gone and keeps the files of live runs.
-- Also a resource check: the guarded children of an idle Neovim use next to no CPU. `nvim --headless -u NONE -l tests/orphans.lua`.
vim.opt.rtp:prepend(vim.fn.getcwd())
local failures = 0
local function ck(name, ok, info) if not ok then failures = failures + 1 print(("FAIL %s %s"):format(name, vim.inspect(info))) end end
local guard = require("zulip.guard")
local function alive(pid) return vim.uv.kill(pid, 0) == 0 end
local function children_of(ppid)
    return vim.tbl_filter(function(p) return p.ppid == ppid end, guard.processes())
end

-- A child Neovim starts the recent-voice recorder (ffmpeg from a test tone, as `tests/recent_voice.lua`) and two long children through `voice.spawn`.
local child_script = vim.fn.tempname() .. ".lua"
vim.fn.writefile({
    "vim.opt.rtp:prepend(" .. vim.inspect(vim.fn.getcwd()) .. ")",
    "vim.env.XDG_STATE_HOME = " .. vim.inspect(vim.fn.tempname()),
    "local config, recent, voice = require('zulip.config'), require('zulip.recent'), require('zulip.voice')",
    "config.voice.recent = true",
    "config.voice.recent_input = { '-re', '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=16000' }",
    "recent.mic_open = function() return true end",
    "pcall(recent.tick)",
    "voice.spawn({ 'sleep', '600' }, {}, function() end)",
    "voice.spawn({ 'cat' }, { stdin = true }, function() end)",
    "vim.wait(1e9, function() return false end, 200)",
}, child_script)

local function start_child()
    local proc = vim.system({ "nvim", "--headless", "-u", "NONE", "-l", child_script }, { stdin = false })
    local kids
    vim.wait(8000, function()
        kids = vim.tbl_filter(function(p) return p.command:match("^sleep 600") or p.command:match("^ffmpeg") or p.command:match("^cat$") end, children_of(proc.pid))
        return #kids >= (vim.fn.executable("ffmpeg") == 1 and 3 or 2)
    end, 100)
    return proc, kids
end

local function cpu_of(pids)
    if #pids == 0 then return 0 end
    local r = vim.system({ "ps", "-o", "%cpu=", "-p", table.concat(pids, ",") }, { text = true }):wait()
    local sum = 0
    for v in (r.stdout or ""):gmatch("[%d%.]+") do sum = sum + tonumber(v) end
    return sum
end

for _, how in ipairs({ "SIGKILL", "normal exit" }) do
    local proc, kids = start_child()
    ck(how .. ": the children started", #kids >= 2, kids)
    local pids = vim.tbl_map(function(p) return p.pid end, kids)
    -- every guarded child has its watcher; all together nearly idle
    vim.wait(2000)
    local watchers = vim.tbl_filter(function(p) return vim.tbl_contains(pids, p.ppid) and p.command:match("^sh ") end, guard.processes())   -- forked before the `exec`
    ck(how .. ": each child has its watcher", #watchers == #kids, { kids, watchers })
    local idle = cpu_of(vim.list_extend(vim.tbl_map(function(p) return p.pid end, watchers), vim.tbl_filter(function(pid)
        return not vim.tbl_contains(vim.tbl_map(function(p) return p.command:match("^ffmpeg") and p.pid end, kids), pid) end, pids)))
    print(("%s: %d children, %d watchers, idle CPU of watchers+sleep+cat %.1f%%"):format(how, #kids, #watchers, idle))
    ck(how .. ": idle children and watchers use under 5% CPU", idle < 5, idle)
    local t0 = vim.uv.now()
    if how == "SIGKILL" then proc:kill(9) else proc:kill(15) end
    local gone = vim.wait(6000, function() return #vim.tbl_filter(alive, pids) == 0 end, 100)
    print(("%s: children gone after %d ms"):format(how, vim.uv.now() - t0))
    ck(how .. ": no child outlives Neovim", gone, vim.tbl_filter(alive, pids))
    local left
    vim.wait(4000, function()   -- the watchers end within their poll
        left = vim.tbl_filter(function(p) return p.command:find(child_script, 1, true) or p.command:find(" " .. proc.pid .. " ", 1, true) end, guard.processes())
        return #left == 0
    end, 100)
    ck(how .. ": no orphan left", #left == 0, left)
end

-- Reaping: only recorders reparented to init (their Neovim gone) in this directory; files of live runs and of fresh runs stay.
local dir = vim.fn.tempname()
vim.fn.mkdir(dir, "p")
local old = (os.time() - 3600) * 1000
local names = { ("run%d-00001.m4a"):format(old), ("run%d.csv"):format(old), ("run%d-00001.m4a"):format(old + 1), ("run%d-00001.m4a"):format(os.time() * 1000) }
for _, n in ipairs(names) do vim.fn.writefile({}, dir .. "/" .. n) end
local orphan = vim.system({ "sleep", "600" })
local killed = {}
local real_kill = vim.uv.kill
vim.uv.kill = function(pid, sig) killed[#killed + 1] = pid return 0 end
local n = guard.reap_recent(dir, {
    { pid = 111, ppid = 1, command = "ffmpeg -f avfoundation -i :default " .. dir .. ("/run%d-%%05d.m4a"):format(old) },
    { pid = 222, ppid = 4242, command = "ffmpeg -f avfoundation -i :default " .. dir .. ("/run%d-%%05d.m4a"):format(old + 1) },
    { pid = 333, ppid = 1, command = "ffmpeg -i x /elsewhere/run1-%05d.m4a" },
    { pid = 444, ppid = 1, command = "vim " .. dir .. "/run1.csv" },
    { pid = 555, ppid = 1, command = "sh -c ... ffmpeg -i x " .. dir .. "/run1-%05d.m4a" },
})
vim.uv.kill = real_kill
orphan:kill(9)
ck("only the orphaned recorder here is stopped", n == 1 and vim.deep_equal(killed, { 111 }), killed)
ck("the dead run's recordings are kept (no deleting recordings, 2026-12-20)", vim.fn.filereadable(dir .. "/" .. names[1]) == 1 and vim.fn.filereadable(dir .. "/" .. names[2]) == 1)
ck("a live run's files stay", vim.fn.filereadable(dir .. "/" .. names[3]) == 1)
ck("a fresh run's files stay", vim.fn.filereadable(dir .. "/" .. names[4]) == 1)

print(failures == 0 and "orphans: all passed" or ("orphans: %d failed"):format(failures))
os.exit(failures == 0 and 0 or 1)
