-- tests/test_s2_prog.lua — offline Lua 5.1 mock tests for RAM-buffered lua/s2_prog.lua
-- Run from repo root: env -u NS2_CONSOLE -u NS2_HOST lua5.1 tests/test_s2_prog.lua
package.path = "./lua/?.lua;./?.lua;" .. package.path

local P = require("s2_prim")
local S2P = require("s2_prog")

local passed, failed = 0, 0
local function check(cond, msg)
    if cond then passed = passed + 1 else
        failed = failed + 1
        io.stderr:write("FAIL: " .. tostring(msg) .. "\n")
    end
end
local function section(name) io.write("# " .. name .. "\n") end

local SAVED_H = 0x1111
local MOUNT_H = 0x3333
local MOUNT_OBJ = 0x44
local CLONE_H = 0x5555
local PKT_BUF = 0x60000000
local DATA_BUF = 0x60010000
local FLUSH_CHUNK = 0x1000

local function make_env()
    local env = {
        now = 1000,
        io_calls = 0,
        time_calls = 0,
        events = {},
        commits = 0,
        writes = {},
        last_wr = {},
        allocs = {},
        frees = {},
        freed_set = {},
        closed = {},
        closed_set = {},
        files = {},
        handles = {},
        next_fh = 0x7000,
        fail_send_at = nil,
        send_count = 0,
        throw_send_at = nil,
        fail_commit = false,
        fail_open = false,
        fail_alloc_data = false,
        saved_touched = false,
        throw_now = false,
    }
    local function io_ev(name) env.io_calls = env.io_calls + 1; table.insert(env.events, name) end
    env.rt = {
        now_ms = function()
            env.time_calls = env.time_calls + 1
            if env.throw_now then error("mock now_ms throw") end
            return env.now
        end,
        get_mount_handle = function(name)
            io_ev("get_mount:" .. tostring(name))
            if name == "save" then return {handle = MOUNT_H, objId = MOUNT_OBJ} end
            return nil
        end,
        wr = function(addr, s)
            io_ev("wr:" .. tostring(addr))
            if addr == DATA_BUF and #s > FLUSH_CHUNK then error("data_buf overflow") end
            if addr == PKT_BUF and #s > 0x2000 then error("pkt_buf overflow") end
            env.last_wr[addr] = s
        end,
        alloc_page = function(size, track)
            io_ev("alloc:" .. tostring(size) .. ":" .. tostring(track))
            if size == 0x2000 then env.freed_set[PKT_BUF] = nil; return PKT_BUF, PKT_BUF end
            if size == FLUSH_CHUNK then
                if env.fail_alloc_data then return 0, 0 end
                env.freed_set[DATA_BUF] = nil
                return DATA_BUF, DATA_BUF
            end
            error("unexpected alloc size " .. tostring(size))
        end,
        free_raw = function(ptr)
            io_ev("free:" .. tostring(ptr))
            if env.freed_set[ptr] then error("double free " .. tostring(ptr)) end
            env.freed_set[ptr] = true
            table.insert(env.frees, ptr)
        end,
        close_handle = function(h)
            io_ev("close:" .. tostring(h))
            if h == SAVED_H then env.saved_touched = true; error("savedHandle must never be used") end
            if env.closed_set[h] then error("double close " .. tostring(h)) end
            env.closed_set[h] = true
            table.insert(env.closed, h)
            if env.handles[h] then env.handles[h].open = false end
        end,
    }
    env.fs = {}
    function env.fs.clone_object(h, obj)
        io_ev("clone:" .. tostring(h) .. ":" .. tostring(obj))
        if h == SAVED_H then env.saved_touched = true end
        env.closed_set[CLONE_H] = nil
        env.handles[CLONE_H] = {path = "<mount>", open = true}
        return CLONE_H
    end
    function env.fs.ipc_get_entry_type(h, path, xsz)
        io_ev("get:" .. tostring(path))
        if h == SAVED_H then env.saved_touched = true end
        if env.files[path] then return {transport = 0, error = 0, result = 0, type = 1} end
        return {transport = 0, error = 0x202, result = 0x202, type = 0}
    end
    function env.fs.ipc_delete_file(h, path)
        io_ev("delete:" .. tostring(path))
        if h == SAVED_H then env.saved_touched = true end
        env.files[path] = nil
        return 0, 0
    end
    function env.fs.ipc_create_file(h, path, size)
        io_ev("create:" .. tostring(path) .. ":" .. tostring(size))
        if h == SAVED_H then env.saved_touched = true end
        env.files[path] = {size = size, data = string.rep("\0", size)}
        return 0, 0
    end
    function env.fs.ipc_commit(h)
        env.commits = env.commits + 1
        io_ev("commit:" .. tostring(h))
        if h == SAVED_H then env.saved_touched = true end
        if env.fail_commit then return 1, 0 end
        return 0, 0
    end
    function env.fs.ipc_open_file(h, path, mode, xsz)
        io_ev("open:" .. tostring(path) .. ":" .. tostring(mode))
        if h == SAVED_H then env.saved_touched = true end
        if env.fail_open or not env.files[path] then return 0, 0x202 end
        env.next_fh = env.next_fh + 1
        local fh = env.next_fh
        env.handles[fh] = {path = path, mode = mode, open = true}
        return fh, 0
    end
    function env.fs.send_packet(fh, pkt, pkt_addr)
        env.send_count = env.send_count + 1
        io_ev("send:" .. tostring(fh))
        if env.throw_send_at and env.send_count == env.throw_send_at then error("mock send throw") end
        if env.fail_send_at and env.send_count >= env.fail_send_at then
            return {transport = 0x123, result = 0xFFFFFFFF}
        end
        local h = env.handles[fh]
        if not h or not h.open then error("send on closed/unknown handle") end
        if P.u32(pkt, 0x20) ~= P.SFCI_MAGIC then error("bad SFCI magic") end
        if P.u32(pkt, 0x28) ~= 1 then error("expected IFile::Write cmd 1, got " .. tostring(P.u32(pkt, 0x28))) end
        local option = P.u32(pkt, 0x30)
        local pad = P.u32(pkt, 0x34)
        local offset = P.u64(pkt, 0x38)
        local size = P.u64(pkt, 0x40)
        local desc_size = P.u32(pkt, 0x08)
        local desc_addr_lo = P.u32(pkt, 0x0C)
        local desc_w2 = P.u32(pkt, 0x10)
        check(option == 1, "WriteOption must be 1 (Flush)")
        check(pad == 0, "WriteOption pad must be 0")
        check(desc_size == size, "A descriptor size must equal write size")
        check(desc_addr_lo == DATA_BUF % 4294967296, "A descriptor addr must be flush data_buf")
        check((desc_w2 % 4) == 1, "A descriptor mode must be 1")
        local data = env.last_wr[DATA_BUF]
        check(type(data) == "string" and #data == size, "data_buf content length must equal write size")
        local file = env.files[h.path]
        check(file ~= nil, "trace file must exist")
        check(offset + size <= file.size, "write must not exceed file size")
        if file and data then file.data = P.put_bytes(file.data, offset, data) end
        table.insert(env.writes, {offset = offset, size = size, option = option, data = data})
        return {transport = 0, result = 0}
    end
    return env
end

local function reset_global()
    _G.S2_PROGRESS_FILE = nil
    _G.fsKaihen = nil
end

local function file_text(env, path)
    local f = env.files[path]
    if not f then return "" end
    return (f.data:gsub("%z+$", ""))
end

-- 1. Default off -------------------------------------------------------------------------------
section("default off")
do
    reset_global()
    S2P.reset()
    local env = make_env()
    check(S2P.enabled() == false, "enabled() false when nil")
    check(S2P.begin(env.rt, env.fs, SAVED_H) == false, "begin false when nil")
    check(env.io_calls == 0 and env.time_calls == 0, "zero io/time calls when disabled")
    S2P.log("X", "noop")
    S2P.t("noop")
    local poison = setmetatable({}, {__index = function() error("touched disabled arg") end})
    S2P.mr(poison, poison, poison)
    S2P.close()
    check(S2P.flush(env.rt, env.fs) == false, "flush false when disabled")
    check(env.io_calls == 0, "still zero io calls after no-op calls")

    _G.S2_PROGRESS_FILE = false
    check(S2P.enabled() == false, "enabled() false when false")
    _G.S2_PROGRESS_FILE = ""
    check(S2P.enabled() == false, "enabled() false when empty string")
    _G.S2_PROGRESS_FILE = true
    check(S2P.enabled() == true, "enabled() true when boolean true")
    _G.S2_PROGRESS_FILE = "save:/x.log"
    check(S2P.enabled() == true, "enabled() true when non-empty string")
    reset_global()
    S2P.reset()
end

-- 2. Zero fsp-srv I/O during promotion; flush only via M.flush --------------------------------
section("RAM-buffered promotion: zero IO until flush")
do
    reset_global()
    S2P.reset()
    _G.S2_PROGRESS_FILE = true
    local env = make_env()
    local log_seen = {}
    check(S2P.begin(env.rt, env.fs, SAVED_H, function(m) log_seen[#log_seen + 1] = m end) == true, "begin succeeds")
    check(env.io_calls == 0, "begin performs zero fs/rt-io calls (only now_ms allowed)")
    check(env.time_calls >= 1, "begin calls rt.now_ms")
    check(#log_seen == 1 and log_seen[1]:find("TRACE ON", 1, true) ~= nil, "begin mirrors TRACE ON to log_fn")
    env.now = env.now + 12.5
    S2P.log("P", "hello")
    env.now = env.now + 5.25
    S2P.t("world")
    S2P.mr({ok = true, str = string.rep("\0", 0x20) .. P.u64s(0x1234) .. P.u64s(0x1234) .. string.rep("\0", 0x10)},
        {ok = true, str = string.rep("\0", 0x20) .. P.u64s(0x1234) .. P.u64s(0x1234) .. string.rep("\0", 0x10)},
        {window = {anchorOffset = 0x20}, nodeAddress = 0x1234})
    S2P.close()
    check(env.io_calls == 0, "log/t/mr/close perform zero fs/rt-io calls")
    check(env.commits == 0, "no commits during promotion buffer phase")
    local txt = S2P.text()
    check(txt:find("0.0 TRACE BEGIN", 1, true) ~= nil, "buffer starts with 0.0 TRACE BEGIN")
    check(txt:find("12.5 P hello", 1, true) ~= nil, "buffer has 12.5 P hello")
    check(txt:find("17.8 P world", 1, true) ~= nil, "buffer has 17.8 P world")
    check(txt:find("META anchor ok", 1, true) ~= nil, "buffer has META anchor ok")
    check(not S2P.active(), "inactive after close")

    -- flush writes the buffer to save mount and commits once
    check(S2P.flush(env.rt, env.fs) == true, "flush succeeds")
    check(env.commits == 1, "flush commits exactly once")
    local commit_idx, first_send_idx
    for i, e in ipairs(env.events) do
        if e:match("^commit:") and not commit_idx then commit_idx = i end
        if e:match("^send:") and not first_send_idx then first_send_idx = i end
    end
    check(commit_idx and first_send_idx and first_send_idx < commit_idx, "writes happen before the single flush commit")
    check(env.files["/s2_prog.log"] ~= nil, "flush creates /s2_prog.log")
    check(file_text(env, "/s2_prog.log") == txt, "flushed file content equals buffered text")
    check(env.files["/s2_prog.log"].size == #txt, "file created with exact text size (not 0x4000)")
    check(env.saved_touched == false, "savedHandle never touched (fresh save mount used at flush)")
    check(#env.frees == 2 and env.frees[1] == PKT_BUF and env.frees[2] == DATA_BUF, "flush frees both buffers once")
    check(#env.closed == 2, "flush closes trace fh and mount handle once")
    check(S2P.text() == "", "buffer cleared after successful flush")
    local calls = env.io_calls
    check(S2P.flush(env.rt, env.fs) == false, "second flush is no-op after clear")
    check(env.io_calls == calls, "second flush performs no io")
    reset_global()
    S2P.reset()
end

-- 3. Path safety and fsKaihen refusal ---------------------------------------------------------
section("path safety")
do
    local cases = {
        {val = "sd:/evil.log", expect = "/s2_prog.log"},
        {val = "../../bad", expect = "/s2_prog.log"},
        {val = "save:/s2_prog.log", expect = "/s2_prog.log"},
        {val = "save:/custom.log", expect = "/custom.log"},
        {val = "custom.log", expect = "/custom.log"},
        {val = true, expect = "/s2_prog.log"},
    }
    for _, c in ipairs(cases) do
        reset_global()
        S2P.reset()
        _G.S2_PROGRESS_FILE = c.val
        local env = make_env()
        check(S2P.begin(env.rt, env.fs, SAVED_H) == true, "begin true for " .. tostring(c.val))
        S2P.log("P", "x")
        check(S2P.flush(env.rt, env.fs) == true, "flush true for " .. tostring(c.val))
        check(env.files[c.expect] ~= nil, "trace file created at " .. c.expect .. " for " .. tostring(c.val))
        check(env.files["sd:/evil.log"] == nil, "never creates sd path")
        check(env.saved_touched == false, "savedHandle never touched")
    end
    reset_global()
    S2P.reset()

    -- refuse when fsKaihen exists (post-promotion)
    _G.S2_PROGRESS_FILE = true
    _G.fsKaihen = {domainSession = {handle = 1, rootObj = 2}}
    local env = make_env()
    check(S2P.begin(env.rt, env.fs, SAVED_H) == false, "begin refuses when _G.fsKaihen exists")
    check(env.io_calls == 0, "zero io when refusing post-promotion trace")
    reset_global()
    S2P.reset()
end

-- 4. Buffer cap / oversize line / multiple attempts -------------------------------------------
section("buffer cap and attempts")
do
    reset_global()
    S2P.reset()
    _G.S2_PROGRESS_FILE = true
    local env = make_env()
    check(S2P.begin(env.rt, env.fs, SAVED_H) == true, "begin attempt 1")
    S2P.log("BIG", string.rep("A", 600))
    check(S2P.text() == "0.0 TRACE BEGIN\n", "oversized >512 line skipped")
    env.now = env.now + 10
    S2P.log("A", "first")
    S2P.close()
    env.now = env.now + 100
    check(S2P.begin(env.rt, env.fs, SAVED_H) == true, "begin attempt 2")
    check(S2P.text():find("\n\n0.0 TRACE BEGIN\n", 1, true) ~= nil, "attempt separator and reset timestamp on second begin")
    check(env.io_calls == 0, "no io across begin/log/close")
    for i = 1, 5000 do S2P.log("F", "line" .. i) end
    local _, count = S2P.text():gsub("\n", "\n")
    check(count <= 4096, "buffered line count capped at 4096, got " .. tostring(count))
    check(S2P.flush(env.rt, env.fs) == true, "flush capped buffer")
    check(env.files["/s2_prog.log"] ~= nil, "capped buffer flushed")
    reset_global()
    S2P.reset()
end

-- 5. Failure fail-safe during log and flush ----------------------------------------------------
section("failure fail-safe")
do
    reset_global()
    S2P.reset()
    _G.S2_PROGRESS_FILE = true
    local env = make_env()
    check(S2P.begin(env.rt, env.fs, SAVED_H) == true, "begin ok")
    env.throw_now = true
    local ok = pcall(function() S2P.log("A", "boom-time") end)
    check(ok == true, "M.log never throws when rt.now_ms throws")
    env.throw_now = false
    S2P.log("A", "after")
    S2P.close()

    -- flush write failure: returns false, frees buffers, closes handles, no commit, keeps buffer
    local before_text = S2P.text()
    env.fail_send_at = 1
    check(S2P.flush(env.rt, env.fs) == false, "flush false on write failure")
    check(env.commits == 0, "no commit on write failure")
    check(#env.frees == 2 and #env.closed == 2, "flush failure frees buffers and closes handles once")
    check(S2P.text() == before_text, "buffer retained after failed flush")
    env.fail_send_at = nil
    env.fail_commit = true
    check(S2P.flush(env.rt, env.fs) == false, "flush false on commit failure")
    check(S2P.text() == before_text, "buffer retained after commit failure")
    env.fail_commit = false
    check(S2P.flush(env.rt, env.fs) == true, "retry flush succeeds")
    check(S2P.text() == "", "buffer cleared after retry success")
    reset_global()
    S2P.reset()

    -- flush alloc failure: returns false cleanly, no leak/throw
    _G.S2_PROGRESS_FILE = true
    local env2 = make_env()
    check(S2P.begin(env2.rt, env2.fs, SAVED_H) == true, "begin ok allocfail")
    S2P.log("A", "x")
    S2P.close()
    env2.fail_alloc_data = true
    check(S2P.flush(env2.rt, env2.fs) == false, "flush false when data alloc fails")
    check(#env2.frees == 1 and env2.frees[1] == PKT_BUF, "only pkt_buf freed on alloc failure")
    check(#env2.closed == 1 and env2.closed[1] == CLONE_H, "mount clone closed once on alloc failure")
    check(env2.commits == 0, "no commit on alloc failure")
    reset_global()
    S2P.reset()
end

-- 6. M.mr anchor helper correctness ------------------------------------------------------------
section("M.mr anchor helper")
do
    reset_global()
    S2P.reset()
    local node = 0x12345678000
    local function mkstr(g1, g2)
        return string.rep("\0", 0x20) .. P.u64s(g1) .. P.u64s(g2) .. string.rep("\0", 0x10)
    end
    local anchor = {window = {anchorOffset = 0x20}, nodeAddress = node}
    local poison = setmetatable({}, {__index = function() error("touched when trace off") end})
    S2P.mr(poison, poison, poison)
    check(true, "mr early-returns without touching args when inactive")

    _G.S2_PROGRESS_FILE = true
    local env = make_env()
    check(S2P.begin(env.rt, env.fs, SAVED_H) == true, "begin ok mr")
    local good = {ok = true, str = mkstr(node, node)}
    S2P.mr(good, good, anchor)
    check(S2P.text():find("META anchor ok", 1, true) ~= nil, "mr logs anchor ok on matching triple")
    local badpb = {ok = true, str = mkstr(node + 0x1000, node + 0x1000)}
    S2P.mr(good, badpb, anchor)
    local txt = S2P.text()
    check(txt:find("META eqfail", 1, true) ~= nil, "mr logs eqfail on mismatch")
    check(txt:find(P.hex64(node), 1, true) ~= nil, "mr eqfail includes expected pointer hex")
    check(txt:find(P.hex64(node + 0x1000), 1, true) ~= nil, "mr eqfail includes mismatched pointer hex")
    local failpa = {ok = false, error = "read window remained poison"}
    S2P.mr(failpa, good, anchor)
    check(S2P.text():find("META readfail pa=false pb=true err=read window remained poison", 1, true) ~= nil,
        "mr logs readfail with error string")
    S2P.close()
    S2P.reset()
    reset_global()
end

io.write(string.format("test_s2_prog: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
