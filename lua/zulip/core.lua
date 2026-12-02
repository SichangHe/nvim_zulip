--- The voice core: Verus-checked Rust state machines shared with the voice web app, loaded through LuaJIT FFI.
--- 🧑 "Keep the core in agent manager. And. Produce public. Binarys releases through GitHub actions. And then. The Zulip plugin would just. Download that binary."
--- Source: `zulip-voice/core` in github.com/SichangHe/agent_manager (`src/ffi.rs` documents every function below).
--- The library comes from that repository's public release `voice-core-abi<ABI>`; `build.lua` downloads it on install and update.
local M = {}

--- Must equal `ABI` in `src/ffi.rs`; the release of this number has the functions declared below.
local ABI = 1
local REPO = "SichangHe/agent_manager"

--- The release asset for this machine, and where it is kept.
local function files()
    local u = vim.uv.os_uname()
    local arch = (u.machine == "arm64" or u.machine == "aarch64") and "aarch64" or "x86_64"
    local asset = u.sysname == "Darwin" and arch .. "-apple-darwin-libvoice_core.dylib" or arch .. "-unknown-linux-gnu-libvoice_core.so"
    return asset, vim.fs.joinpath(vim.fn.stdpath("data"), "zulip", ("abi%d-%s"):format(ABI, asset))
end

--- Downloads the library for this machine (blocking, at most 60 s); returns an error string on failure.
function M.download()
    local asset, path = files()
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local url = ("https://github.com/%s/releases/download/voice-core-abi%d/%s"):format(REPO, ABI, asset)
    local r = vim.system({ "curl", "-fsSL", "--max-time", "60", "-o", path .. ".part", url }):wait()
    if r.code ~= 0 then
        return "downloading the voice core from " .. url .. " failed: " .. vim.trim(r.stderr)
    end
    local ok, err = vim.uv.fs_rename(path .. ".part", path)
    if not ok then
        return err
    end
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
            double out_a(void);
            uint32_t out_b(void);
            uint32_t conn_new(void);
            uint32_t conn_step(uint32_t h, uint32_t tag, double a, double now);
            uint32_t conn_status(uint32_t h);
            double conn_wait_until(uint32_t h);
            uint32_t rate_new(uint32_t cap, uint32_t low_cap, double window_ms);
            double rate_take(uint32_t h, double now, uint32_t low);
            void rate_pause(uint32_t h, double until);
            uint32_t outbox_step(uint32_t tag, double attempt, double not_before, double x, uint32_t ev, double a, double now);
            double ob_out(uint32_t i);
            uint32_t play_new(void);
            uint32_t play_step(uint32_t h, uint32_t tag, double a, double b, uint32_t may_play, double now);
            uint32_t pl_pause_audio(void);
            uint32_t pl_interrupt(void);
            double pl_ended(void);
            double pl_started(void);
            uint32_t pl_status(uint32_t h);
            double pl_index(uint32_t h);
            double pl_gen(uint32_t h);
            uint32_t au_new(void);
            uint32_t au_step(uint32_t h, uint32_t tag, double id, uint32_t holds, uint32_t msg_playing, uint32_t msg_may_resume);
            uint32_t au_kind(uint32_t i);
            double au_id(uint32_t i);
            double au_current(uint32_t h);
            uint32_t vs_new(void);
            uint32_t vs_step(uint32_t h, uint32_t tag, const uint8_t *p, uint32_t len, double a, double b, double c, double d, double now);
            const uint8_t *vs_out(void);
            uint32_t vs_state(uint32_t h);
        ]])
    end
    local _, path = files()
    path = vim.env.ZULIP_VOICE_CORE_LIB or path   -- tests and development: a library built from a checkout
    if not vim.uv.fs_stat(path) then
        if failed_at and vim.uv.now() - failed_at < 60000 then -- the download blocks; try at most once a minute
            error(last_err, 0)
        end
        local err = M.download()
        if err then
            failed_at, last_err = vim.uv.now(), "zulip: " .. err
            error(last_err, 0)
        end
    end
    local loaded = ffi.load(path)
    if loaded.vc_abi() ~= ABI then
        error(("zulip: the voice core at %s has ABI %d, expected %d; delete it to download again"):format(path, loaded.vc_abi(), ABI))
    end
    lib = loaded
    -- a library of the same ABI from before the audio actor (`au_new`) or voice control (`vs_new`) lacks it: fetch the current release in the background, used from the next start
    if not pcall(function() return loaded.au_new and loaded.vs_new end) and not M.refreshing then
        M.refreshing = true
        vim.schedule(function()
            vim.system({ "curl", "-fsSL", "--max-time", "60", "-o", path .. ".part", ("https://github.com/%s/releases/download/voice-core-abi%d/%s"):format(REPO, ABI, (files())) }, {}, function(r)
                if r.code == 0 then vim.uv.fs_rename(path .. ".part", path) end
            end)
        end)
    end
    return lib
end

--- Milliseconds on the clock all core calls share.
function M.now()
    return vim.uv.now()
end

return M
