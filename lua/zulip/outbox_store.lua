--- Shared snapshot. Hold the snapshot lock only while reading or replacing it.
--- Hold a reply's lock until completion or exit. The kernel releases it on SIGKILL.
local ffi = require("ffi")
ffi.cdef("int flock(int fd, int operation);")
local uv = vim.uv
local M = {}
function M.path()
    local account = require("zulip.api").account
    local key = vim.fn.sha256(account.site .. "\n" .. account.user_id)
    return vim.fs.joinpath(vim.fn.stdpath("state"), "zulip_outbox3-" .. key .. ".txt")
end
local path
local function bind_account()
    local current = M.path()
    assert(not path or path == current, "Zulip account changed, reload before sending")
    path = current
end
local owners = {}
local LOCK_EX, LOCK_NB = 2, 4

local function lock(file, flags)
    local fd = assert(uv.fs_open(file, "a+", 384))
    if ffi.C.flock(fd, flags) == 0 then return fd end
    uv.fs_close(fd)
end

local function records(blob)
    local result, seen = {}, {}
    if blob == "" then return result end
    for rec in vim.gsplit(blob, "\29", { plain = true }) do
        local id, key = rec:match("^([^\31]+)\31([^\31]+)\31[01]\31%d+\31%d+\31[^\31]+$")
        local dm = key and key:match("^d:(%d[%d,]*)$")
        assert(id and not rec:find("\30") and (not seen[id] or seen[id] == rec)
            and (key:match("^s:%d+:") or (dm and not dm:find(",,") and not dm:find(",$"))),
            "damaged Zulip outbox, inspect " .. path)
        seen[id] = rec
        result[#result + 1] = { id = id, text = rec }
    end
    return result
end

local function mkdir(dir)
    local ok, err, code = uv.fs_mkdir(dir, 448)
    if code == "ENOENT" then
        mkdir(vim.fs.dirname(dir))
        ok, err, code = uv.fs_mkdir(dir, 448)
    end
    assert(ok or code == "EEXIST", err)
end

local function locked(fn, rollback)
    mkdir(vim.fs.dirname(path))
    local fd = assert(lock(path .. ".lock", LOCK_EX))
    local ok, result = pcall(function()
        local f, err, code = io.open(path, "r")
        if not f then
            assert(code == 2, err)
            return fn({})
        end
        local blob = f:read("*a")
        f:close()
        return fn(records(blob))
    end)
    if not ok and rollback then rollback() end
    uv.fs_close(fd)
    if not ok then error(result) end
    return result
end

local function owner_path(id)
    return path .. "." .. vim.fn.sha256(id)
end

function M.restore(accept)
    bind_account()
    if not uv.fs_stat(path) then return end
    local batch = {}
    local ok, err = pcall(function()
        locked(function(saved)
            for _, rec in ipairs(saved) do
                if not owners[rec.id] then
                    rec.fd = lock(owner_path(rec.id), LOCK_EX + LOCK_NB)
                    if rec.fd then batch[#batch + 1] = rec end
                end
            end
        end)
        for _, rec in ipairs(batch) do
            owners[rec.id], rec.fd = rec.fd, nil
            accept(rec.text)
        end
    end)
    if not ok then
        for _, rec in ipairs(batch) do
            if rec.fd then uv.fs_close(rec.fd) end
        end
        error(err)
    end
end

local function release(id)
    uv.fs_unlink(owner_path(id))
    uv.fs_close(owners[id])
    owners[id] = nil
end

function M.persist(blob)
    bind_account()
    local mine, merged, seen = {}, {}, {}
    local acquired = {}
    locked(function(saved)
        for _, rec in ipairs(records(blob)) do
            local id = rec.id
            if not owners[id] then
                owners[id] = assert(lock(owner_path(id), LOCK_EX + LOCK_NB))
                acquired[id] = true
            end
            mine[id] = rec.text
            saved[#saved + 1] = rec
        end
        for _, rec in ipairs(saved) do
            local id = rec.id
            if not seen[id] and (mine[id] or not owners[id]) then
                merged[#merged + 1] = mine[id] or rec.text
                seen[id] = true
            end
        end
        if #merged > 0 then
            local tmp = path .. ".new"
            local fd = assert(uv.fs_open(tmp, "w", 384))
            local data = table.concat(merged, "\29")
            local n, err = uv.fs_write(fd, data, 0)
            local closed, close_err = uv.fs_close(fd)
            if n ~= #data or not closed then
                uv.fs_unlink(tmp)
                error(err or close_err or "short outbox write")
            end
            local renamed, rename_err = uv.fs_rename(tmp, path)
            if not renamed then uv.fs_unlink(tmp) error(rename_err) end
        else
            local removed, err, code = uv.fs_unlink(path)
            assert(removed or code == "ENOENT", err)
        end
        for id in pairs(owners) do
            if not mine[id] then release(id) end
        end
    end, function()
        for id in pairs(acquired) do release(id) end
    end)
end

function M.shutdown()
    for _, fd in pairs(owners) do uv.fs_close(fd) end
    owners = {}
    path = nil
end

return M
