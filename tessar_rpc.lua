-- Discord Rich Presence over local IPC. Each client owns its connection.
local ffi = require("ffi")
local rpc = {}

function rpc.new(options)
    local app_id, image_url = options.app_id, options.image_url
    local pipes, pid, pipe, started
    local ready, buffer, status = false, "", nil
    local next_poll, retry_at, deadline, sequence = 0, 0, 0, 0
    local pending, last_state, next_update = nil, nil, 0

    local function show(text)
        if status ~= text then
            options.status(text)
            status = text
        end
    end

    local function uint32(value)
        return string.char(value % 256, math.floor(value / 256) % 256,
            math.floor(value / 65536) % 256, math.floor(value / 16777216) % 256)
    end

    local function read_uint32(data, offset)
        local a, b, c, d = data:byte(offset, offset + 3)
        return a + b * 256 + c * 65536 + d * 16777216
    end

    local function send(opcode, payload)
        local frame = uint32(opcode) .. uint32(#payload) .. payload
        assert(pipe:write(frame) == #frame, "Incomplete Discord write")
    end

    local function disconnect()
        if pipe then
            if ready then
                pcall(send, 1, string.format('{"cmd":"SET_ACTIVITY","args":{"pid":%d,"activity":null},"nonce":"clear"}', pid))
            end
            pcall(pipe.close, pipe)
        end
        pipe, ready, buffer = nil, false, ""
        pending, last_state, next_update = nil, nil, 0
    end

    local pid_error
    local function process_id()
        local declared, err = pcall(ffi.cdef, "unsigned long __stdcall GetCurrentProcessId(void);")
        local ok, value = pcall(function() return tonumber(ffi.C.GetCurrentProcessId()) end)
        if ok and value and value > 0 then return value end
        local loaded, result = pcall(function()
            local kernel = ffi.load("kernel32")
            return tonumber(kernel.GetCurrentProcessId())
        end)
        if loaded and result and result > 0 then return result end
        local errors = {}
        local reason = "PID module load failed"
        for _, name in ipairs({"tessar_rpc_pipes", "lib/tessar_rpc_pipes", "gamesense/tessar_rpc_pipes"}) do
            local found, module = pcall(require, name)
            if found and type(module) == "table" and type(module.current_process_id) == "function" then
                local success, current = pcall(module.current_process_id)
                if success and type(current) == "number" and current > 0 then return current end
                reason = "PID call failed"
                errors[#errors + 1] = name .. ": " .. tostring(current)
                break
            end
            errors[#errors + 1] = name .. ": " .. (found and "missing current_process_id" or tostring(module))
        end
        return nil, table.concat(errors, " | ") .. (declared and "" or " cdef=" .. tostring(err))
            .. " ffi.C=" .. tostring(value) .. " kernel32=" .. tostring(result), reason
    end

    local function connect(now)
        retry_at = now + 5
        if not pipes then
            local ok, module = pcall(require, "gamesense/named_pipes")
            if not ok then
                show("named_pipes unavailable")
                return
            end
            pipes = module
        end
        if not pid then
            local value, err, reason = process_id()
            if not value then
                if pid_error ~= err then
                    pid_error = err
                    client.color_log(255, 185, 90, "[Tessar RPC] " .. err)
                end
                show(reason .. " - retrying")
                return
            end
            pid, pid_error = value, nil
        end
        for i = 0, 9 do
            local ok, connection = pcall(pipes.open_pipe, [[\\?\pipe\discord-ipc-]] .. i)
            if ok and connection then
                pipe = connection
                deadline = now + 10
                send(0, json.stringify({v = 1, client_id = app_id}))
                show("Connecting")
                return
            end
        end
        show("Waiting for Discord")
    end

    local function receive()
        local chunk = pipe:read()
        if not chunk then return end
        buffer = buffer .. chunk
        while #buffer >= 8 do
            local opcode, size = read_uint32(buffer, 1), read_uint32(buffer, 5)
            assert(size <= 1048576, "Invalid Discord frame")
            if #buffer < size + 8 then return end
            local payload = buffer:sub(9, size + 8)
            buffer = buffer:sub(size + 9)
            if opcode == 3 then
                send(4, payload)
            elseif opcode == 2 then
                error("Discord closed connection", 0)
            elseif opcode == 1 then
                local response = json.parse(payload)
                if response.evt == "ERROR" then
                    error("Discord error " .. tostring(response.data and response.data.code or "?"), 0)
                elseif response.evt == "READY" then
                    ready = true
                elseif pending and response.nonce == pending and response.cmd == "SET_ACTIVITY" then
                    pending = nil
                    show("Connected")
                end
            end
        end
    end

    local function update(now)
        started = started or client.unix_time()
        if not pipe then
            if now >= retry_at then connect(now) end
            return
        end
        receive()
        if not ready or pending then
            if now >= deadline then error("Discord timeout", 0) end
            return
        end
        local state = options.state()
        if state == last_state or now < next_update then return end

        sequence = sequence + 1
        pending = tostring(sequence)
        local activity = {
            details = options.name, state = state,
            timestamps = {start = started},
            assets = {large_image = image_url, large_text = options.name}
        }
        send(1, json.stringify({cmd = "SET_ACTIVITY", args = {pid = pid, activity = activity}, nonce = pending}))
        deadline, next_update, last_state = now + 10, now + 15, state
        show("Updating")
    end

    local function reset()
        disconnect()
        pid, pid_error = nil, nil
        started, next_poll, retry_at = nil, 0, 0
        status = nil
    end

    local function poll()
        local now = globals.realtime()
        if now < next_poll then return end
        next_poll = now + 0.25
        local ok, err = pcall(update, now)
        if not ok then
            disconnect()
            retry_at = now + 10
            show(tostring(err):match("^Discord .+") or "Disconnected, retrying")
        end
    end

    return {poll = poll, close = reset}
end

return rpc
