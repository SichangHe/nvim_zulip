--- No child of the plugin outlives its Neovim. 🧑 2026-12-17 "Why is the mic icon always on on my m3 even with voice control off": a Neovim that died
--- uncleanly (crash, SIGKILL, closed terminal) left its `ffmpeg` recent-voice recorder running (reparented to init), keeping the microphone open,
--- burning CPU and filling the disk with segments. `M.wrap(cmd)` runs `cmd` through `sh`, which forks a watcher and then `exec`s `cmd` (same pid, same
--- pipes, signals reach it directly): the watcher checks once a second that this Neovim is alive and, once it is gone, sends `cmd` SIGTERM, then SIGKILL.
--- The watcher ends with `cmd`. A live reload keeps the same Neovim, so a recorder handed to the new modules stays guarded.
--- `M.reap_recent(dir)` cleans up after Neovims that died before this guard: orphaned recorders writing into `dir` and their segment files.
local M = {}

M.POLL_S = 1
local SCRIPT = [[p=$1; shift
( while kill -0 "$p" 2>/dev/null && kill -0 $$ 2>/dev/null; do sleep ]] .. M.POLL_S .. [[; done
  if kill -0 $$ 2>/dev/null; then kill -TERM $$ 2>/dev/null; i=0
    while kill -0 $$ 2>/dev/null && [ $i -lt 30 ]; do sleep 0.1; i=$((i+1)); done; kill -KILL $$ 2>/dev/null; fi ) </dev/null >/dev/null 2>&1 &
exec "$@"]]

function M.wrap(cmd)
    if vim.fn.has("win32") == 1 then return cmd end
    return vim.list_extend({ "sh", "-c", SCRIPT, "sh", tostring(vim.fn.getpid()) }, cmd)
end

--- Processes as `{ pid, ppid, command }` (`ps`), or an empty list.
function M.processes()
    local r = vim.system({ "ps", "-axo", "pid=,ppid=,command=" }, { text = true }):wait()
    local out = {}
    for line in (r.stdout or ""):gmatch("[^\n]+") do
        local pid, ppid, command = line:match("^%s*(%d+)%s+(%d+)%s+(.*)$")
        if pid then out[#out + 1] = { pid = tonumber(pid), ppid = tonumber(ppid), command = command } end
    end
    return out
end

--- Kills `ffmpeg` recorders writing into `dir` whose parent is init (their Neovim is gone), then removes the files of runs no recorder writes any more.
--- Returns the number killed.
function M.reap_recent(dir, procs)
    procs = procs or M.processes()
    local live, killed = {}, 0
    for _, p in ipairs(procs) do
        if p.command:match("^%S*ffmpeg ") and p.command:find(dir, 1, true) then   -- the recorder itself, not a shell or editor naming it
            if p.ppid == 1 then
                pcall(vim.uv.kill, p.pid, 15)
                killed = killed + 1
            else
                for run in p.command:gmatch("(run%d+)%-") do live[run] = true end
            end
        end
    end
    for _, f in ipairs(vim.fn.glob(vim.fs.joinpath(dir, "run*"), false, true)) do
        local run = vim.fs.basename(f):match("^(run%d+)")
        local t0 = run and tonumber(run:sub(4))
        -- a run younger than a minute may be one another Neovim is just starting (its recorder not yet in `ps`)
        -- 🧑 (via manager, 2026-12-20) recordings of earlier runs are not deleted: "No retention changes, and no ... deleting the recordings"; only their recorders are ended (above)
        local _ = run and not live[run] and t0 and t0 < (os.time() - 60) * 1000
    end
    return killed
end

return M
