-- tests/test_trace_wiring.lua — offline Lua 5.1 tests for s2_main trace wrappers and exploita2 flag
-- Run from repo root: env -u NS2_CONSOLE -u NS2_HOST lua5.1 tests/test_trace_wiring.lua
package.path = "./lua/?.lua;./?.lua;" .. package.path

local passed, failed = 0, 0
local function check(cond, msg)
    if cond then passed = passed + 1 else
        failed = failed + 1
        io.stderr:write("FAIL: " .. tostring(msg) .. "\n")
    end
end
local function section(name) io.write("# " .. name .. "\n") end

-- Shared mock state ---------------------------------------------------------------------------
local state = {
    events = {},
    screen = {},
    now = 1000,
    trace_begin_ret = false,
    trace_flush_ret = true,
    cleanup_safe = false,
    qualify_result = {ok = true, promotionRetained = true},
    qualify_throw = nil,
    qualify_args = nil,
    setup = nil,
    config = nil,
    campaign_state = nil,
    alias_res = nil,
    rel_res = nil,
    survey_result = nil,
}
local function ev(name) table.insert(state.events, name) end
local function reset_state()
    state.events = {}
    state.screen = {}
    state.now = 1000
    state.qualify_args = nil
    state.qualify_throw = nil
    state.trace_begin_ret = false
    state.trace_flush_ret = true
    state.cleanup_safe = false
    state.qualify_result = {ok = true, promotionRetained = true}
    state.setup = {ok = true, handles = {savedHandle = 0x2222}, pktBuf = 0x3000, SCRATCH_DIR = "/hole", waveData = {workers = {}}}
    state.config = {marker = "cfg"}
    state.campaign_state = {canaryQualified = true, workerStateSafe = true, waveRecords = {}}
    state.alias_res = {aliasInstalled = true, marker = "alias"}
    state.rel_res = {ok = true, pointerCandidates = {{target = 0x1234}}}
    state.survey_result = {cand = 1, alias_res = state.alias_res, rel_res = state.rel_res}
end

local rt = {
    now_ms = function() state.now = state.now + 1; return state.now end,
    begin_alloc_tracking = function() return {} end,
    end_alloc_tracking = function() end,
    free_tracked_allocs = function() end,
    wait_ms = function() end,
}
local fs = {}

-- Mock modules injected before s2_main loads ------------------------------------------------
package.loaded["s2_prim"] = {bind_n2h = function() return rt end}
package.loaded["s2_fs"] = {bind_fs = function() return fs end}
package.loaded["s2_race"] = {
    create_config = function() return state.config end,
    setup_attempt = function() ev("setup"); return state.setup end,
    run_control_wave_loop = function() ev("campaign"); return state.campaign_state end,
    prepare_and_install_alias = function() ev("alias_install"); return state.alias_res end,
    log_attempt_summary = function() ev("summary") end,
}
package.loaded["s2_promote"] = {
    prepare_release_neighbors = function() ev("neighbors") end,
    release_neighbors_and_find_pointers = function() ev("release"); return state.rel_res end,
    qualify_and_promote = function(...)
        ev("qualify")
        state.qualify_args = {n = select("#", ...), ...}
        if state.qualify_throw then error(state.qualify_throw) end
        return state.qualify_result
    end,
    retire_and_cleanup_attempt = function(rt_, fs_, setup_, config_, campaign_, alias_, promoted_, log_)
        ev("cleanup")
        return {ok = true, safeToRetry = state.cleanup_safe == true}
    end,
}
package.loaded["s2_prog"] = {
    begin = function(rt_, fs_, saved_, log_) ev("trace_begin"); return state.trace_begin_ret end,
    close = function() ev("trace_close") end,
    flush = function() ev("trace_flush"); return state.trace_flush_ret ~= false end,
    log = function() end,
    t = function() end,
    mr = function() end,
}
package.loaded["s2_seed"] = {
    survey_reset = function() ev("survey_reset") end,
    survey_step = function() ev("survey_step"); return state.survey_result end,
    fs_liveness = function() return true end,
}
package.loaded["s2_kaihen"] = {
    run_kaihen = function() ev("run_kaihen"); return {operation = 10} end,
}
package.loaded["s2_wavecore"] = {pause_summary = function() end, pause_continue = function() return false end}
package.loaded["s2_regime"] = {cleanup = function() end}

_G.S2_AUTORUN_MAIN = false
_G.n2h_clear = function() end
_G.n2h = {log = function(line) table.insert(state.screen, line) end}
local S2MAIN = require("s2_main")

local function events_string()
    return table.concat(state.events, ",")
end
local function has_event(name)
    for _, e in ipairs(state.events) do if e == name then return true end end
    return false
end
local function index_of(name)
    for i, e in ipairs(state.events) do if e == name then return i end end
    return nil
end
local function screen_contains(substr)
    for _, ln in ipairs(state.screen) do
        if tostring(ln):find(substr, 1, true) then return true end
    end
    return false
end

-- 1. Sync M.run wrapper tests -----------------------------------------------------------------
section("s2_main M.run wrapper")

-- trace disabled: begin called (returns false), close NOT called, args identical, cleanup after qualify
do
    reset_state()
    state.trace_begin_ret = false
    _G.fsKaihen = nil
    local out = {}
    local res = S2MAIN.run({skipKaihen = true, sdLog = false, log = function(ln) out[#out + 1] = ln end})
    check(res.ok == true and res.promoted == true, "M.run success returns promoted")
    check(events_string() == "setup,campaign,alias_install,summary,neighbors,release,trace_begin,qualify,cleanup,trace_flush",
        "M.run disabled event order: " .. events_string())
    check(not has_event("trace_close"), "M.run disabled does not call trace close")
    local a = state.qualify_args
    check(a and a.n == 9, "qualify_and_promote receives 9 args")
    check(a[1] == rt and a[2] == fs and a[3] == state.setup and a[4] == state.config and a[5] == state.campaign_state,
        "qualify args 1-5 identical to HEAD")
    check(a[6] == state.alias_res and a[7] == state.rel_res.pointerCandidates, "qualify args 6-7 identical to HEAD")
    check(type(a[8]) == "function" and type(a[9]) == "function", "qualify args 8-9 are functions")
end

-- trace enabled, success: begin -> qualify -> close -> cleanup
do
    reset_state()
    state.trace_begin_ret = true
    _G.fsKaihen = nil
    local res = S2MAIN.run({skipKaihen = true, sdLog = false, log = function() end})
    check(res.ok == true and res.promoted == true, "M.run trace-on success promoted")
    local i_b, i_q, i_c, i_cl, i_fl = index_of("trace_begin"), index_of("qualify"), index_of("trace_close"), index_of("cleanup"), index_of("trace_flush")
    check(i_b and i_q and i_c and i_cl and i_fl and i_b < i_q and i_q < i_c and i_c < i_cl and i_cl < i_fl,
        "M.run trace-on order begin<qualify<close<cleanup<flush: " .. events_string())
end

-- trace enabled, qualify returns ok=false: begin -> qualify -> close -> cleanup, PROMOTE FAIL logged
do
    reset_state()
    state.trace_begin_ret = true
    state.qualify_result = {ok = false, failureReason = "x"}
    _G.fsKaihen = nil
    local out = {}
    local res = S2MAIN.run({skipKaihen = true, sdLog = false, log = function(ln) out[#out + 1] = ln end})
    check(res.ok == false and res.unsafeToRetry == true, "M.run failed promotion returns unsafe")
    local i_b, i_q, i_c, i_cl = index_of("trace_begin"), index_of("qualify"), index_of("trace_close"), index_of("cleanup")
    check(i_b and i_q and i_c and i_cl and i_b < i_q and i_q < i_c and i_c < i_cl,
        "M.run fail order begin<qualify<close<cleanup: " .. events_string())
    local found = false
    for _, ln in ipairs(out) do if ln == "PROMOTE FAIL: x" then found = true end end
    check(found, "M.run failure logs PROMOTE FAIL: x")
    check(not has_event("trace_flush"), "M.run unsafe failure does not flush trace")
end

-- trace enabled, qualify fails and cleanup verifies safe with maxAttempts=1 -> exhausted -> flush
do
    reset_state()
    state.trace_begin_ret = true
    state.cleanup_safe = true
    state.qualify_result = {ok = false, failureReason = "x"}
    _G.fsKaihen = nil
    local out = {}
    local res = S2MAIN.run({maxAttempts = 1, skipKaihen = true, sdLog = false, log = function(ln) out[#out + 1] = ln end})
    check(res.ok == false and res.exhausted == true, "M.run safe exhausted returns exhausted")
    local i_q, i_c, i_cl, i_fl = index_of("qualify"), index_of("trace_close"), index_of("cleanup"), index_of("trace_flush")
    check(i_q and i_c and i_cl and i_fl and i_q < i_c and i_c < i_cl and i_cl < i_fl,
        "M.run exhausted flush occurs after cleanup: " .. events_string())
    local found = false
    for _, ln in ipairs(out) do if tostring(ln):find("STATE IS SAFE TO POWER OFF: attempts exhausted", 1, true) then found = true end end
    check(found, "M.run exhausted logs SAFE TO POWER OFF")
end

-- trace enabled, qualify throws: begin -> qualify -> close -> cleanup, ATTEMPT ERROR message preserved
do
    reset_state()
    state.trace_begin_ret = true
    state.qualify_throw = "boom"
    _G.fsKaihen = nil
    local out = {}
    local res = S2MAIN.run({skipKaihen = true, sdLog = false, log = function(ln) out[#out + 1] = ln end})
    check(res.ok == false and res.unsafeToRetry == true, "M.run thrown error returns unsafe")
    local i_b, i_q, i_c, i_cl = index_of("trace_begin"), index_of("qualify"), index_of("trace_close"), index_of("cleanup")
    check(i_b and i_q and i_c and i_cl and i_b < i_q and i_q < i_c and i_c < i_cl,
        "M.run throw order begin<qualify<close<cleanup: " .. events_string())
    local found = false
    for _, ln in ipairs(out) do
        if tostring(ln):find("ATTEMPT ERROR:", 1, true) and tostring(ln):find("boom", 1, true) then found = true end
    end
    check(found, "M.run thrown error preserves ATTEMPT ERROR ... boom")
end

-- 2. Frame runner wrapper tests ----------------------------------------------------------------
section("s2_main frame runner wrapper")

local frame_handler = nil
_G.e = {
    isDown = function() return false end,
    setEventHandler = function(self, h) frame_handler = h end,
}

local function run_frames(max_frames)
    local frames = 0
    for _ = 1, max_frames or 20 do
        if type(_G.s2_step_frame) ~= "function" then break end
        frames = frames + 1
        _G.s2_step_frame()
    end
    return frames
end

-- trace disabled, success
do
    reset_state()
    state.trace_begin_ret = false
    _G.fsKaihen = nil
    S2MAIN.start_frame_runner()
    run_frames(20)
    check(has_event("run_kaihen"), "frame disabled success reaches run_kaihen")
    check(not has_event("trace_close"), "frame disabled no trace close")
    local i_b, i_q, i_cl, i_k, i_fl = index_of("trace_begin"), index_of("qualify"), index_of("cleanup"), index_of("run_kaihen"), index_of("trace_flush")
    check(i_b and i_q and i_cl and i_k and i_fl and i_b < i_q and i_q < i_cl and i_cl < i_k and i_k < i_fl,
        "frame disabled order begin<qualify<cleanup<kaihen<flush: " .. events_string())
    local a = state.qualify_args
    check(a and a.n == 9, "frame qualify receives 9 args")
    check(a[1] == rt and a[2] == fs and a[3] == state.setup and a[4] == state.config and a[5] == state.campaign_state,
        "frame qualify args 1-5 identical to HEAD")
    check(a[6] == state.alias_res and a[7] == state.rel_res.pointerCandidates, "frame qualify args 6-7 identical to HEAD")
    check(type(a[8]) == "function" and type(a[9]) == "function", "frame qualify args 8-9 are functions")
    check(screen_contains("STAGE B COMPLETE"), "frame success logs STAGE B COMPLETE")
end

-- trace enabled, success
do
    reset_state()
    state.trace_begin_ret = true
    _G.fsKaihen = nil
    S2MAIN.start_frame_runner()
    run_frames(20)
    local i_b, i_q, i_c, i_cl, i_k, i_fl = index_of("trace_begin"), index_of("qualify"), index_of("trace_close"), index_of("cleanup"), index_of("run_kaihen"), index_of("trace_flush")
    check(i_b and i_q and i_c and i_cl and i_k and i_fl and i_b < i_q and i_q < i_c and i_c < i_cl and i_cl < i_k and i_k < i_fl,
        "frame trace-on order begin<qualify<close<cleanup<kaihen<flush: " .. events_string())
    check(screen_contains("STAGE B COMPLETE"), "frame trace-on success logs STAGE B COMPLETE")
end

-- trace enabled, qualify returns ok=false
do
    reset_state()
    state.trace_begin_ret = true
    state.qualify_result = {ok = false, failureReason = "x"}
    _G.fsKaihen = nil
    S2MAIN.start_frame_runner()
    run_frames(20)
    local i_b, i_q, i_c, i_cl = index_of("trace_begin"), index_of("qualify"), index_of("trace_close"), index_of("cleanup")
    check(i_b and i_q and i_c and i_cl and i_b < i_q and i_q < i_c and i_c < i_cl,
        "frame fail order begin<qualify<close<cleanup: " .. events_string())
    check(not has_event("run_kaihen"), "frame fail does not reach kaihen")
    check(screen_contains("PROMOTE FAIL: x"), "frame failure logs PROMOTE FAIL: x")
    check(not has_event("trace_flush"), "frame unsafe failure does not flush trace")
end

-- trace enabled, qualify throws
do
    reset_state()
    state.trace_begin_ret = true
    state.qualify_throw = "boom"
    _G.fsKaihen = nil
    S2MAIN.start_frame_runner()
    run_frames(20)
    local i_b, i_q, i_c, i_cl = index_of("trace_begin"), index_of("qualify"), index_of("trace_close"), index_of("cleanup")
    check(i_b and i_q and i_c and i_cl and i_b < i_q and i_q < i_c and i_c < i_cl,
        "frame throw order begin<qualify<close<cleanup: " .. events_string())
    check(not has_event("run_kaihen"), "frame throw does not reach kaihen")
    local fatal_boom = false
    for _, ln in ipairs(state.screen) do
        if tostring(ln):find("FATAL:", 1, true) and tostring(ln):find("boom", 1, true) then fatal_boom = true end
    end
    check(fatal_boom, "frame thrown error logs FATAL ... boom")
    check(not has_event("trace_flush"), "frame thrown error does not flush trace")
end

-- trace enabled, all 3 attempts fail pre-endpoint and cleanup verifies safe -> one flush at exhausted
do
    reset_state()
    state.trace_begin_ret = true
    state.cleanup_safe = true
    state.qualify_result = {ok = false, failureReason = "x"}
    _G.fsKaihen = nil
    S2MAIN.start_frame_runner()
    run_frames(80)
    local function count_ev(name)
        local n = 0
        for _, e in ipairs(state.events) do if e == name then n = n + 1 end end
        return n
    end
    check(count_ev("trace_begin") == 3, "frame exhausted: 3 trace begins (got " .. count_ev("trace_begin") .. ")")
    check(count_ev("trace_close") == 3, "frame exhausted: 3 trace closes")
    check(count_ev("cleanup") == 3, "frame exhausted: 3 cleanups")
    check(count_ev("trace_flush") == 1, "frame exhausted: exactly one trace flush (got " .. count_ev("trace_flush") .. ")")
    check(index_of("trace_flush") > 0 and index_of("trace_flush") == #state.events, "frame exhausted: flush is last event")
    check(screen_contains("STATE IS SAFE TO POWER OFF: attempts exhausted"), "frame exhausted logs SAFE TO POWER OFF")
    check(not has_event("run_kaihen"), "frame exhausted does not reach kaihen")
end

-- 3. exploita2.lua Button A flag hook tests ---------------------------------------------------
section("exploita2 flag hook")
local function run_exploita2(flag_present, pre_set)
    local saved_io, saved_n2h, saved_ran, saved_prog = _G.io, _G.n2h, _G.__s2_ran_from_core2, _G.S2_PROGRESS_FILE
    local opened, closed = {}, {}
    _G.io = {
        open = function(path, mode)
            table.insert(opened, {path = path, mode = mode})
            if flag_present and path == "save:/s2_trace_on.flag" then
                return {close = function() table.insert(closed, path) end}
            end
            return nil
        end,
    }
    _G.n2h = {} -- skip save:/core.lua loading block in exploita2
    _G.__s2_ran_from_core2 = true -- skip dofile("save:/s2_main.lua")
    _G.S2_PROGRESS_FILE = pre_set
    local chunk, err = loadfile("lua/exploita2.lua")
    assert(chunk, err)
    chunk()
    local res = {opened = opened, closed = closed, val = _G.S2_PROGRESS_FILE}
    _G.io, _G.n2h, _G.__s2_ran_from_core2, _G.S2_PROGRESS_FILE = saved_io, saved_n2h, saved_ran, saved_prog
    return res
end

do
    local r = run_exploita2(false, nil)
    check(r.val == nil, "flag absent leaves S2_PROGRESS_FILE nil")
    check(#r.opened == 1 and r.opened[1].path == "save:/s2_trace_on.flag", "flag absent probes only flag path")
    check(#r.closed == 0, "flag absent closes nothing")

    r = run_exploita2(true, nil)
    check(r.val == true, "flag present sets S2_PROGRESS_FILE true")
    check(#r.closed == 1 and r.closed[1] == "save:/s2_trace_on.flag", "flag present closes temp handle")

    r = run_exploita2(true, false)
    check(r.val == false, "pre-set false is respected (not overridden)")
    check(#r.opened == 0, "pre-set false skips flag probe")
    check(#r.closed == 0, "pre-set false closes nothing")
end

io.write(string.format("test_trace_wiring: %d passed, %d failed\n", passed, failed))
if failed > 0 then os.exit(1) end
