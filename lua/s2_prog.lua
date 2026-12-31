-- s2_prog.lua — [S2_TRACE_REMOVE] temporary default-off Stage B progress trace.
-- Buffers milestones in RAM during promotion (zero fsp-srv I/O) and flushes to
-- /s2_prog.log on save: only via M.flush(rt, fs) at a safe end-of-run point.
-- Trace stays OFF unless _G.S2_PROGRESS_FILE is set (boolean true or path on save:).
-- Never opens SD (cmd 18) and never uses Stage A root sessions.

local P = require("s2_prim")
local str_format = string.format
local math_min = math.min

local M = {}

local MAX_LINES = 4096
local MAX_LINE_BYTES = 512
local FLUSH_CHUNK = 0x1000

local st = {
    active = false,
    t0 = 0,
    rt = nil,
    lines = {},
    nlines = 0,
}

function M.enabled()
    local v = _G.S2_PROGRESS_FILE
    return v == true or (type(v) == "string" and #v > 0)
end

function M.active()
    return st.active == true
end

function M.reset()
    st.active, st.t0, st.rt = false, 0, nil
    st.lines, st.nlines = {}, 0
end

local function trace_path()
    local v = _G.S2_PROGRESS_FILE
    if type(v) ~= "string" then return "/s2_prog.log" end
    if v:sub(1, 6) == "save:/" then v = v:sub(6) end
    if v:sub(1, 1) ~= "/" then v = "/" .. v end
    if not v:match("^/[%w._-]+$") or v:find("%.%.") then return "/s2_prog.log" end
    return v
end

function M.begin(rt, fs, saved_h, log_fn)
    M.close()
    if not M.enabled() or _G.fsKaihen ~= nil or not rt then return false end
    if st.nlines > 0 and st.nlines < MAX_LINES then
        st.nlines = st.nlines + 1
        st.lines[st.nlines] = "\n"
    end
    st.active, st.rt, st.t0 = true, rt, rt.now_ms()
    M.log("TRACE", "BEGIN")
    if log_fn then pcall(log_fn, "TRACE ON (RAM-buffered; flushed at safe end)") end
    return true
end

function M.log(tag, msg)
    if not st.active then return end
    if st.nlines >= MAX_LINES then return end
    local ok, line = pcall(function()
        return str_format("%.1f %s %s\n", st.rt.now_ms() - st.t0, tostring(tag), tostring(msg))
    end)
    if not ok or type(line) ~= "string" or #line > MAX_LINE_BYTES then return end
    st.nlines = st.nlines + 1
    st.lines[st.nlines] = line
end

function M.t(msg)
    if not st.active then return end
    M.log("P", msg)
end

function M.mr(pa, pb, anchor)
    if not st.active then return end
    pcall(function()
        local aoff = anchor.window.anchorOffset
        if not pa.ok or not pb.ok then
            M.log("META", str_format("readfail pa=%s pb=%s err=%s",
                tostring(pa.ok), tostring(pb.ok), tostring(pa.error or pb.error)))
            return
        end
        local g1 = P.u64(pa.str, aoff)
        local g2 = P.u64(pa.str, aoff + 8)
        local g3 = P.u64(pb.str, aoff)
        local w = anchor.nodeAddress
        if g1 == w and g2 == w and g3 == w then
            M.log("META", "anchor ok")
        else
            M.log("META", str_format("eqfail g1=%s g2=%s g3=%s w=%s",
                P.hex64(g1), P.hex64(g2), P.hex64(g3), P.hex64(w)))
        end
    end)
end

function M.close()
    st.active = false
end

function M.text()
    return table.concat(st.lines)
end

function M.flush(rt, fs)
    if not M.enabled() or st.nlines == 0 then return false end
    local text = table.concat(st.lines)
    local path = trace_path()
    local ok, res = pcall(function()
        local m = rt.get_mount_handle("save")
        if not m or not m.handle or m.handle == 0 then return false end
        local h = fs.clone_object(m.handle, m.objId)
        if h == 0 then return false end
        local pkt_buf = rt.alloc_page(0x2000, false)
        local data_buf = rt.alloc_page(FLUSH_CHUNK, false)
        local okw = false
        local okp = pcall(function()
            if pkt_buf == 0 or data_buf == 0 then return end
            local ex = fs.ipc_get_entry_type(h, path, 0x301)
            if ex and ex.transport == 0 and ex.result == 0 then
                fs.ipc_delete_file(h, path)
            end
            if fs.ipc_create_file(h, path, #text) ~= 0 then return end
            local fh = fs.ipc_open_file(h, path, 3, 0x301)
            if fh == 0 then return end
            local at = 0
            local write_ok = true
            while at < #text do
                local take = math_min(FLUSH_CHUNK, #text - at)
                local part = text:sub(at + 1, at + take)
                rt.wr(data_buf, part)
                local pkt = P.packet(1, P.u32s(1) .. P.u32s(0) .. P.u64s(at) .. P.u64s(take),
                    {a = {{addr = data_buf, size = take, mode = 1}}})
                local rep = fs.send_packet(fh, pkt, pkt_buf)
                if not rep or rep.transport ~= 0 or rep.result ~= 0 then
                    write_ok = false
                    break
                end
                at = at + take
            end
            rt.close_handle(fh)
            if not write_ok or at < #text then return end
            if fs.ipc_commit(h) ~= 0 then return end
            okw = true
        end)
        if pkt_buf ~= 0 then rt.free_raw(pkt_buf) end
        if data_buf ~= 0 then rt.free_raw(data_buf) end
        rt.close_handle(h)
        return okp and okw
    end)
    if ok and res then
        st.lines, st.nlines = {}, 0
        return true
    end
    return false
end

return M
