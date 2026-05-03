local has_ffi, ffi = pcall(require, "ffi")

local M = {}

local function shell_escape_single(s)
    return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function configure_pty_slave(path)
    if not path or #path == 0 then
        return false
    end
    local quoted = shell_escape_single(path)
    local cmd
    if jit and jit.os == "OSX" then
        cmd = "stty -f " .. quoted .. " raw -echo -icrnl -inlcr -igncr -ixon -ixoff min 1 time 0"
    else
        cmd = "stty -F " .. quoted .. " raw -echo -icrnl -inlcr -igncr -ixon -ixoff min 1 time 0"
    end
    local ok = os.execute(cmd)
    if type(ok) == "number" then
        return ok == 0
    end
    return ok == true
end

local function open_trace(path)
    if not path or #path == 0 then
        return nil
    end
    local fh = io.open(path, "w")
    if fh then
        fh:setvbuf("line")
    end
    return fh
end

function M.new()
    local tx_trace = open_trace(os.getenv("ACIA_TX_TRACE_FILE"))
    local rx_trace = open_trace(os.getenv("ACIA_RX_TRACE_FILE"))
    local rx_raw_trace = open_trace(os.getenv("ACIA_RX_RAW_TRACE_FILE"))

    local function trace(fh, tag, value)
        if not fh then
            return
        end
        fh:write(string.format("%.6f %s %02X\n", os.clock(), tag, value % 0x100))
    end

    local adapter = {
        ready = false,
        pty_path = nil
    }

    local enforce_interval = tonumber(os.getenv("M6800_PTY_ENFORCE_SEC")) or 0.0
    local last_enforce = 0.0
    local normalize_eol = os.getenv("M6800_PTY_NORMALIZE_EOL") == "1"
    local eol_collapse_window = tonumber(os.getenv("M6800_PTY_EOL_WINDOW")) or 0.03
    local last_eol_at = nil
    local deeho_window = tonumber(os.getenv("M6800_PTY_DEECHO_SEC")) or 0.0
    local last_raw_byte = nil
    local last_raw_at = nil

    adapter.write_byte = function(b)
        trace(tx_trace, "TX", b)
    end

    adapter.try_read_byte = function()
        return nil
    end

    adapter.close = function()
    end

    if not has_ffi then
        return nil, "io_pty requires LuaJIT FFI"
    end

    ffi.cdef[[
        int fcntl(int fd, int cmd, ...);
        long read(int fd, void *buf, unsigned long count);
        long write(int fd, const void *buf, unsigned long count);
        int close(int fd);
        int grantpt(int fd);
        int unlockpt(int fd);
        char *ptsname(int fd);
        int posix_openpt(int oflag);
        int openpty(int *amaster, int *aslave, char *name, void *termp, void *winp);
    ]]

    local F_GETFL = 3
    local F_SETFL = 4
    local O_NONBLOCK = 0x0004
    local O_RDWR = 0x0002
    local O_NOCTTY = 0x0200

    local master_fd = -1

    local function try_openpty_api()
        local am = ffi.new("int[1]")
        local as = ffi.new("int[1]")
        local name = ffi.new("char[128]")
        local ok, rc = pcall(function()
            return ffi.C.openpty(am, as, name, nil, nil)
        end)
        if not ok or tonumber(rc) ~= 0 then
            return false
        end

        master_fd = tonumber(am[0])
        local slave_fd = tonumber(as[0])
        if slave_fd >= 0 then
            ffi.C.close(slave_fd)
        end
        local p = ffi.string(name)
        if p and #p > 0 then
            adapter.pty_path = p
            if not configure_pty_slave(adapter.pty_path) then
                io.stderr:write("warning: failed to configure PTY slave mode for " .. adapter.pty_path .. "\n")
            end
            last_enforce = os.clock()
        end
        return master_fd >= 0
    end

    local function try_posix_openpt_api()
        local ok, fd = pcall(function()
            return ffi.C.posix_openpt(bit.bor(O_RDWR, O_NOCTTY))
        end)
        if not ok then
            return false
        end
        master_fd = tonumber(fd)
        if master_fd < 0 then
            return false
        end
        if tonumber(ffi.C.grantpt(master_fd)) ~= 0 then
            ffi.C.close(master_fd)
            master_fd = -1
            return false
        end
        if tonumber(ffi.C.unlockpt(master_fd)) ~= 0 then
            ffi.C.close(master_fd)
            master_fd = -1
            return false
        end
        local p = ffi.C.ptsname(master_fd)
        if p ~= nil then
            adapter.pty_path = ffi.string(p)
            if not configure_pty_slave(adapter.pty_path) then
                io.stderr:write("warning: failed to configure PTY slave mode for " .. adapter.pty_path .. "\n")
            end
            last_enforce = os.clock()
        end
        return true
    end

    if not try_openpty_api() then
        if not try_posix_openpt_api() then
            return nil, "failed to create PTY"
        end
    end

    local flags = ffi.C.fcntl(master_fd, F_GETFL, 0)
    if tonumber(flags) >= 0 then
        ffi.C.fcntl(master_fd, F_SETFL, bit.bor(flags, O_NONBLOCK))
    end

    local inbuf = ffi.new("uint8_t[1]")
    local outbuf = ffi.new("uint8_t[1]")

    adapter.write_byte = function(b)
        trace(tx_trace, "TX", b)
        outbuf[0] = b % 0x100
        ffi.C.write(master_fd, outbuf, 1)
    end

    adapter.try_read_byte = function()
        if adapter.pty_path and enforce_interval > 0 then
            local now = os.clock()
            if (now - last_enforce) >= enforce_interval then
                configure_pty_slave(adapter.pty_path)
                last_enforce = now
            end
        end
        local n = tonumber(ffi.C.read(master_fd, inbuf, 1))
        if n and n > 0 then
            local b = tonumber(inbuf[0])
            local now = os.clock()
            trace(rx_raw_trace, "RX_RAW", b)

            -- Drop very-fast same-byte duplicates that are likely PTY echo artifacts.
            if deeho_window > 0 and last_raw_byte == b and last_raw_at and (now - last_raw_at) < deeho_window then
                trace(rx_trace, "RX_DROP_DUP", b)
                last_raw_byte = b
                last_raw_at = now
                return nil
            end

            last_raw_byte = b
            last_raw_at = now

            if normalize_eol and (b == 0x0A or b == 0x0D) then
                if last_eol_at and (now - last_eol_at) < eol_collapse_window then
                    trace(rx_trace, "RX_DROP_EOL", b)
                    return nil
                end
                last_eol_at = now
                b = 0x0D
            end
            trace(rx_trace, "RX", b)
            return b
        end
        return nil
    end

    adapter.ready = true
    adapter.close = function()
        if master_fd >= 0 then
            ffi.C.close(master_fd)
            master_fd = -1
        end
        if tx_trace then
            tx_trace:close()
            tx_trace = nil
        end
        if rx_trace then
            rx_trace:close()
            rx_trace = nil
        end
        if rx_raw_trace then
            rx_raw_trace:close()
            rx_raw_trace = nil
        end
    end

    return adapter
end

return M
