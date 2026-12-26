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

local function valid_key(key)
    return key:match("^s:%d+:") or (key:match("^d:%d[%d,]*$") and not key:find(",,") and not key:find(",$"))
end

--- Old queues lack account identity. Only show them for manual recovery.
function M.legacy(notify)
    local old = vim.fs.joinpath(vim.fn.stdpath("state"), "zulip_outbox2.txt")
    if not uv.fs_stat(old) then return {} end
    local blob = table.concat(vim.fn.readfile(old, "b"), "\n")
    local replies, missing, fresh = {}, {}, {}
    local marker = old .. ".seen"
    local writable, fd = pcall(function() return notify and lock(marker, LOCK_EX) end)
    if not writable then fd = nil end
    local ok, err = pcall(function()
        local seen = notify and uv.fs_stat(marker) and table.concat(vim.fn.readfile(marker), "\n") or ""
        for rec in vim.gsplit(blob, "\29", { plain = true, trimempty = true }) do
            local hash = vim.fn.sha256(rec)
            if not notify or not seen:find(hash, 1, true) then
                fresh[#fresh + 1] = hash
                local f = vim.split(rec, "\31", { plain = true })
                local key = f[2] or ""
                local valid = valid_key(key)
                local name = key:gsub("^s:(%d+):", "channel %1 / "):gsub("^d:", "DM with ")
                if valid and #f == 6 and f[6] ~= "" then
                    replies[#replies + 1] = { key = key, name = name, text = f[6] }
                else
                    missing[#missing + 1] = valid and name or "unknown conversation"
                end
            end
        end
        if notify and #fresh > 0 then
            local msg = "zulip: old outbox."
            if #replies > 0 then msg = msg .. " Review old replies with :ZulipRecover. Verify account and delivery first." end
            if #missing > 0 then msg = msg .. " Replies may be missing (" .. table.concat(missing, ", ") .. ")." end
            vim.notify(msg, vim.log.levels.WARN)
            if fd then vim.fn.writefile(fresh, marker, "a") end
        end
    end)
    if fd then uv.fs_close(fd) end
    if not ok then error(err) end
    return replies
end

local function records(blob)
    local result, seen = {}, {}
    if blob == "" then return result end
    for rec in vim.gsplit(blob, "\29", { plain = true }) do
        local id, key = rec:match("^([^\31]+)\31([^\31]+)\31[01]\31%d+\31%d+\31[^\31]+$")
        assert(id and valid_key(key) and not rec:find("\30") and (not seen[id] or seen[id] == rec),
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
