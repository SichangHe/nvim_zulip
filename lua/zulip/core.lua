--- The voice core: Verus-checked Rust state machines shared with the voice web app, loaded through LuaJIT FFI.
--- 🧑 "Keep the core in agent manager. And. Produce public. Binarys releases through GitHub actions. And then. The Zulip plugin would just. Download that binary."
--- Source: `zulip-voice/core` in github.com/SichangHe/agent_manager (`src/ffi.rs` documents every function below).
--- The library comes from that repository's public release `voice-core-abi<ABI>`; `build.lua` downloads it on install and update.
local M = {}

--- Must equal `ABI` in `src/ffi.rs`; the release of this number has the functions declared below.
local ABI = 7
local REPO = "SichangHe/agent_manager"

--- The release asset for this machine; the library files live in `dir`.
-- 🧑 2026-12-02 "name the loaded library by content hash": the release asset changes on almost every release while the ABI number stays,
-- and a C library cannot be unloaded, so each content is kept as its own file `abi<ABI>-<sha256 prefix>-<asset>` and `abi<ABI>-<asset>.current` names the newest.
-- A process loads a new file beside the old one, so a core change needs no restart.
local function files()
    local u = vim.uv.os_uname()
    local arch = (u.machine == "arm64" or u.machine == "aarch64") and "aarch64" or "x86_64"
    local asset = u.sysname == "Darwin" and arch .. "-apple-darwin-libvoice_core.dylib" or arch .. "-unknown-linux-gnu-libvoice_core.so"
    local dir = vim.fs.joinpath(vim.fn.stdpath("data"), "zulip")
    return asset, vim.fs.joinpath(dir, ("abi%d-%s"):format(ABI, asset)), dir
end

--- The library file to use: the one picked with `:ZulipVoiceCore` (`.pinned`), else the newest downloaded (`.current`), else the
--- unversioned file of older installs.
-- 🧑 2026-12-20 "we need some way for the user to. Switch back to an earlier version of the core ... it needs to be very easy too. Like perhaps, like a picker."
local function current_path()
    local asset, legacy, dir = files()
    local p = io.open(legacy .. ".pinned")
    if p then
        local name = vim.trim(p:read("*a"))
        p:close()
        local path = vim.fs.joinpath(dir, name)
        if name ~= "" and vim.uv.fs_stat(path) then
            return path
        end
    end
    local f = io.open(legacy .. ".current")
    if f then
        local name = vim.trim(f:read("*a"))
        f:close()
        local path = vim.fs.joinpath(dir, name)
        if name ~= "" and vim.uv.fs_stat(path) then
            return path
        end
    end
    return vim.uv.fs_stat(legacy) and legacy or nil
end

local function run(cmd, on_done)
    if on_done then
        vim.system(cmd, { text = true }, vim.schedule_wrap(on_done))
    else
        return cmd and vim.system(cmd, { text = true }):wait()
    end
end

--- Downloads the library for this machine (at most 60 s) unless the release asset is unchanged, and keeps it as a file named by its content.
--- Blocking, returning an error string or nil; with `on_done(err, changed)` it runs in the background.
function M.download(on_done, force)
    local asset, legacy, dir = files()
    vim.fn.mkdir(dir, "p")
    local url = ("https://github.com/%s/releases/download/voice-core-abi%d/%s"):format(REPO, ABI, asset)
    local part, have = legacy .. ".part", current_path()
    os.remove(part)
    local cmd = { "curl", "-fsSL", "--max-time", "60", "-o", part }
    if have and not force then -- a conditional request: nothing is sent when the asset is older than our copy
        vim.list_extend(cmd, { "-z", have })
    end
    table.insert(cmd, url)
    local function finish(r_curl, r_sum)
        local hash = r_sum and r_sum.code == 0 and r_sum.stdout:match("^(%x+)")
        if not hash then
            os.remove(part)
            return "hashing the voice core failed: " .. vim.trim(r_sum and r_sum.stderr or "")
        end
        local final = vim.fs.joinpath(dir, ("abi%d-%s-%s"):format(ABI, hash:sub(1, 16), asset))
        local ok, err = true, nil
        if vim.uv.fs_stat(final) then
            os.remove(part)
        else
            ok, err = vim.uv.fs_rename(part, final)
        end
        if not ok then
            return err
        end
        local f = io.open(legacy .. ".current", "w")
        if f then
            f:write(vim.fs.basename(final), "\n")
            f:close()
        end
    end
    local function hash_cmd()
        -- macOS without coreutils: `shasum -a 256` (an `unpack` before the last field kept only "-a", and the hash failed)
        return vim.fn.executable("sha256sum") == 1 and { "sha256sum", part } or { "shasum", "-a", "256", part }
    end
    local function after_curl(r)
        if r.code ~= 0 then
            os.remove(part)
            return "downloading the voice core from " .. url .. " failed: " .. vim.trim(r.stderr or "")
        end
        if not vim.uv.fs_stat(part) then -- not modified
            return nil, false
        end
    end
    if on_done then
        vim.system(cmd, { text = true }, vim.schedule_wrap(function(r)
            local err, unchanged = after_curl(r)
            if err or unchanged == false then
                return on_done(err, false)
            end
            vim.system(hash_cmd(), { text = true }, vim.schedule_wrap(function(sum)
                local ferr = finish(r, sum)
                on_done(ferr, ferr == nil and current_path() ~= M.loaded_path)
            end))
        end))
        return
    end
    local err, unchanged = after_curl(vim.system(cmd, { text = true }):wait())
    if err or unchanged == false then
        return err
    end
    return finish(nil, vim.system(hash_cmd(), { text = true }):wait())
end

--- The newest library file on disk (nil when none).
M.current_path = current_path

--- Every kept library file for this ABI, newest first: `{ path, mtime, pinned, newest }` (`newest`: the one `.current` names).
function M.versions()
    local asset, legacy, dir = files()
    local read = function(f) local h = io.open(f); if not h then return nil end local s = vim.trim(h:read("*a")); h:close(); return s end
    local cur, pin = read(legacy .. ".current"), read(legacy .. ".pinned")
    local out = {}
    for name, kind in vim.fs.dir(dir) do
        if kind == "file" and name:match(("^abi%d%%-%%x+%%-"):format(ABI)) and name:sub(-#asset) == asset then
            local path = vim.fs.joinpath(dir, name)
            out[#out + 1] = { path = path, mtime = vim.uv.fs_stat(path).mtime.sec, pinned = name == pin, newest = name == cur }
        end
    end
    table.sort(out, function(a, b) return a.mtime > b.mtime end)
    return out
end
--- Use the library file `path` from now on, never a newer download (`nil`: follow the newest again).
function M.pin(path)
    local _, legacy = files()
    if not path then return os.remove(legacy .. ".pinned") end
    local f = assert(io.open(legacy .. ".pinned", "w"))
    f:write(vim.fs.basename(path), "\n")
    f:close()
end

--- Whether a newer library file than the loaded one is on disk.
function M.changed()
    return M.loaded_path ~= nil and current_path() ~= M.loaded_path
end

local lib, declared, failed_at, last_err
--- The loaded library; downloads it first when missing. Raises when it cannot be had: nothing works without it.
function M.lib()
    if lib then
        return lib
    end
    local ffi = require("ffi")
    if not declared then
        declared = true
        ffi.cdef([[
            uint32_t vc_abi(void);
            uint32_t app_after_switch(uint32_t bits);
            uint32_t app_arrival(uint32_t bits);
            uint32_t dict_send_now(uint32_t has_content, uint32_t was_playing);
            uint32_t tap_new(void);
            uint32_t tap_step(uint32_t h, uint32_t tag, uint32_t status, uint32_t bits, double now);
            uint32_t pace_batch(const uint8_t *p, uint32_t len, uint32_t mode);
            uint32_t pace_first(uint32_t total, uint32_t cold);
            uint32_t pace_source(uint32_t bits);
            uint32_t pace_warm(const uint8_t *p, uint32_t len);
            uint32_t pace_ahead(const uint8_t *p, uint32_t len);
            const uint8_t *pace_out(void);
            double pace_const(uint32_t which);
            uint32_t pace_boundary(double pos, double end_, double next_start);
            double pace_warm_wait(uint32_t bits);
            uint32_t rs_reload(const uint8_t *p, uint32_t len);
            const uint8_t *msg_out(void);
            uint32_t msg_chunks(const uint8_t *p, uint32_t len, uint32_t flags);
            uint32_t msg_speech(const uint8_t *p, uint32_t len);
            double out_a(void);
            uint32_t out_b(void);
            uint32_t conn_new(void);
            uint32_t conn_step(uint32_t h, uint32_t tag, double a, double now);
            uint32_t conn_status(uint32_t h);
            double conn_wait_until(uint32_t h);
            uint32_t rate_new(uint32_t cap, uint32_t low_cap, double window_ms);
            double rate_take(uint32_t h, double now, uint32_t low);
            void rate_pause(uint32_t h, double until);
            uint32_t snd_new(void);
            const uint8_t *snd_out(void);
            uint32_t snd_waiting(uint32_t h);
            uint32_t snd_step(uint32_t h, uint32_t tag, const uint8_t *p, uint32_t len, double a, double b, double now);
            uint32_t rs_new(void);
            const uint8_t *rs_out(void);
            uint32_t rs_ours(uint32_t h, double id, double now);
            uint32_t rs_step(uint32_t h, uint32_t tag, const uint8_t *p, uint32_t len, double id, double thread, uint32_t flag, double at, double now);
            uint32_t play_new(void);
            uint32_t play_step(uint32_t h, uint32_t tag, double a, double b, uint32_t may_play, double now);
            uint32_t pl_pause_audio(void);
            uint32_t pl_interrupt(void);
            double pl_ended(void);
            double pl_started(void);
            uint32_t pl_status(uint32_t h);
            double pl_index(uint32_t h);
            double pl_gen(uint32_t h);
            uint32_t rc_new(double max_bytes, double min_ms);
            uint32_t rc_add(uint32_t h, double start, double end, double bytes);
            double rc_oldest(uint32_t h);
            double rc_locate(uint32_t h, double t);
            uint32_t rc_count(uint32_t h);
            double rc_bytes(uint32_t h);
            void rc_clear(uint32_t h);
            uint32_t rc_upload(uint32_t enabled, uint32_t segments, uint32_t net);
            uint32_t nav_new(void);
            const uint8_t *nav_out(void);
            uint32_t nav_step(uint32_t h, const uint8_t *p, uint32_t len, double now);
            uint32_t hold_new(void);
            uint32_t hold_step(uint32_t h, uint32_t tag, double a, double b, double now);
            uint32_t hold_state(uint32_t h);
            uint32_t au_new(void);
            uint32_t au_step(uint32_t h, uint32_t tag, double id, uint32_t holds, uint32_t msg_playing, uint32_t msg_may_resume);
            uint32_t au_kind(uint32_t i);
            double au_id(uint32_t i);
            double au_current(uint32_t h);
            uint32_t st_new(double now);
            const uint8_t *st_out(void);
            uint32_t st_step(uint32_t h, uint32_t tag, const uint8_t *p, uint32_t len, double a, double now);
            uint32_t st_busy(uint32_t h, double now);
            double st_quiet_ms(uint32_t h, double now);
            double st_id(uint32_t h);
            uint32_t vs_new(void);
            uint32_t vs_step(uint32_t h, uint32_t tag, const uint8_t *p, uint32_t len, double a, double b, double c, double d, double now);
            const uint8_t *vs_out(void);
            uint32_t vs_state(uint32_t h);
            uint32_t vs_threads(uint32_t h);
            uint32_t vs_redirect(uint32_t h, const uint8_t *p, uint32_t len);
            uint32_t vs_retire(const uint8_t *p, uint32_t len, double now_s);
            uint32_t vs_owns_sounds(void);
            uint32_t vs_mic_events(void);
            uint32_t vs_replaces(void);
        ]])
    end
    local path = vim.env.ZULIP_VOICE_CORE_LIB or current_path()   -- tests and development: a library built from a checkout
    if not path or not vim.uv.fs_stat(path) then
        if failed_at and vim.uv.now() - failed_at < 60000 then -- the download blocks; try at most once a minute
            error(last_err, 0)
        end
        local err = M.download()
        path = vim.env.ZULIP_VOICE_CORE_LIB or current_path()
        if err or not path then
            failed_at, last_err = vim.uv.now(), "zulip: " .. (err or "no voice core file")
            error(last_err, 0)
        end
    end
    local loaded = ffi.load(path)
    if loaded.vc_abi() ~= ABI then
        error(("zulip: the voice core at %s has ABI %d, expected %d; delete it to download again"):format(path, loaded.vc_abi(), ABI))
    end
    lib = loaded
    M.loaded_path = path
    -- a library of the same ABI from before the audio actor (`au_new`) or voice control (`vs_new`) lacks it: fetch the current release in the background,
    -- kept as a new file, loaded by the next update check or start
    if not pcall(function() return loaded.au_new and loaded.vs_new and loaded.hold_new and loaded.st_new and loaded.snd_new and loaded.rs_new and loaded.nav_new and loaded.pace_boundary and loaded.pace_warm_wait and loaded.rs_reload end) and not M.refreshing then
        M.refreshing = true
        vim.schedule(function() M.download(function() end, true) end)
    end
    return lib
end

--- Milliseconds on the clock all core calls share.
function M.now()
    return vim.uv.now()
end

return M
