local has_ffi, ffi = pcall(require, "ffi")

local M = {}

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

    local function trace(fh, tag, value)
        if not fh then
            return
        end
        fh:write(string.format("%.6f %s %02X\n", os.clock(), tag, value % 0x100))
    end

    local adapter = {
        ready = false
    }

    adapter.write_byte = function(b)
        trace(tx_trace, "TX", b)
        io.write(string.char(b % 0x100))
        io.flush()
    end

    adapter.try_read_byte = function()
        return nil
    end

    if not has_ffi then
        return adapter
    end

    ffi.cdef[[
        int fcntl(int fd, int cmd, ...);
        long read(int fd, void *buf, unsigned long count);
    ]]

    local F_GETFL = 3
    local F_SETFL = 4
    local O_NONBLOCK = 0x0004

    local flags = ffi.C.fcntl(0, F_GETFL, 0)
    if flags >= 0 then
        ffi.C.fcntl(0, F_SETFL, bit.bor(flags, O_NONBLOCK))
        adapter.ready = true
    end

    local inbuf = ffi.new("uint8_t[1]")

    adapter.try_read_byte = function()
        if not adapter.ready then
            return nil
        end
        local n = tonumber(ffi.C.read(0, inbuf, 1))
        if n and n > 0 then
            local b = tonumber(inbuf[0])
            trace(rx_trace, "RX", b)
            return b
        end
        return nil
    end

    return adapter
end

return M
