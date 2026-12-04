-- =============================================================================
-- native_bridge.lua - mGBA <-> EmeraldClient for the NATIVE multiplayer ROM
-- =============================================================================
--
-- The native ROM (pokeemerald-multiplayer, branch native-multiplayer) detects
-- mGBA by itself and, instead of the link cable, exchanges 12-byte events with
-- a mailbox in EWRAM (src/remote_sio.c, magic 'OMB2'). This script is the host
-- side of that mailbox: it finds it, moves the events to the client over TCP and
-- puts what the client sends back into the game. It does not inject anything.
--
-- USE
--   1. Start the client with the TCP transport (same room as everybody else):
--        python client.py --transport tcp --listen 8123 --peer-id N --relay ...
--      (the client must be running BEFORE this script: socket.connect blocks)
--   2. Run the native ROM in mGBA 0.10 or newer, get into the game, then
--      Tools > Scripting > File > Load script... > native_bridge.lua
--      (or: mGBA --script native_bridge.lua pokeemerald.gba)
--
-- Several instances on one PC: each needs its own client (own --listen port and
-- --peer-id); set PORT below (or define NB_PORT before loading the script).

local HOST = NB_HOST or "127.0.0.1"
local PORT = NB_PORT or 8123

local MAGIC       = 0x324D424F        -- 'OMB2'
local EWRAM       = 0x02000000
local EWRAM_WORDS = 0x40000 // 4
local EVENT       = 12
-- struct EmuMailbox: magic, txHead, txTail, txSlots, rxHead, rxTail, rxSlots,
-- gameFrames, then tx[txSlots][12] and rx[rxSlots][12].
local O_TXHEAD, O_TXTAIL, O_TXSLOTS = 4, 8, 12
local O_RXHEAD, O_RXTAIL, O_RXSLOTS = 16, 20, 24
local O_FRAMES, O_TX = 28, 32

local mb = nil            -- address of the mailbox
local scan = 0            -- next word to look at while searching
local sock = nil
local inbox = ""
local retry = 0
local lastFrames, stall = 0, 0
local sent, got, dropped = 0, 0, 0

local function log(s) console:log("[bridge] " .. s) end

local function validMailbox(a)
    if emu:read32(a) ~= MAGIC then return false end
    local ts, rs = emu:read32(a + O_TXSLOTS), emu:read32(a + O_RXSLOTS)
    return ts >= 2 and ts <= 256 and rs >= 2 and rs <= 256
end

local function findMailbox()
    -- 8192 words a frame: the whole EWRAM in about 8 frames
    for _ = 1, 8192 do
        local a = EWRAM + scan * 4
        if emu:read32(a) == MAGIC and validMailbox(a) then
            mb = a
            log(string.format("mailbox found at 0x%08X", a))
            return
        end
        scan = scan + 1
        if scan >= EWRAM_WORDS then scan = 0 end
    end
end

local function closeSock(why)
    if sock then pcall(function() sock:close() end) end
    sock = nil
    inbox = ""
    if why then log("connection closed: " .. why) end
end

local function connect()
    -- socket.connect blocks until the client answers (it is on this PC)
    sock = socket.connect(HOST, PORT)
    if sock then
        log(string.format("connected to the client at %s:%d", HOST, PORT))
    else
        retry = 180      -- try again in about 3 seconds
    end
end

local function drainTx()
    local head = emu:read32(mb + O_TXHEAD)
    local tail = emu:read32(mb + O_TXTAIL)
    local slots = emu:read32(mb + O_TXSLOTS)
    local out = {}
    while tail ~= head and #out < slots do
        local base = mb + O_TX + tail * EVENT
        local b = {}
        for i = 0, EVENT - 1 do b[#b + 1] = string.char(emu:read8(base + i)) end
        out[#out + 1] = table.concat(b)
        tail = (tail + 1) % slots
    end
    emu:write32(mb + O_TXTAIL, tail)
    return out
end

local function deliverRx(raw)
    local head = emu:read32(mb + O_RXHEAD)
    local tail = emu:read32(mb + O_RXTAIL)
    local slots = emu:read32(mb + O_RXSLOTS)
    local nxt = (head + 1) % slots
    if nxt == tail then return false end
    local base = mb + O_TX + emu:read32(mb + O_TXSLOTS) * EVENT + head * EVENT
    for i = 1, EVENT do emu:write8(base + i - 1, raw:byte(i)) end
    emu:write32(mb + O_RXHEAD, nxt)
    return true
end

local function onFrame()
    if not mb then findMailbox(); return end

    -- the ROM was reset or another game was loaded: look again
    if not validMailbox(mb) then
        log("mailbox lost, searching again")
        mb, scan = nil, 0
        return
    end
    -- the game stops counting frames when it is not running the link
    local f = emu:read32(mb + O_FRAMES)
    if f == lastFrames then stall = stall + 1 else stall, lastFrames = 0, f end

    if not sock then
        if retry > 0 then retry = retry - 1 else connect() end
        -- keep the game's queue from overflowing while there is no client
        drainTx()
        return
    end

    -- game -> client
    for _, raw in ipairs(drainTx()) do
        local ok, err = sock:send(raw)
        if not ok then closeSock("send failed: " .. tostring(err)); return end
        sent = sent + 1
    end

    -- client -> game
    while sock:hasdata() do
        local data, err = sock:receive(1024)
        if not data then
            if err then closeSock(tostring(err)) end
            break
        end
        inbox = inbox .. data
    end
    while #inbox >= EVENT do
        local raw = inbox:sub(1, EVENT)
        if not deliverRx(raw) then dropped = dropped + 1; break end  -- game queue full: keep it for next frame
        inbox = inbox:sub(EVENT + 1)
        got = got + 1
    end

    if emu:currentFrame() % 1800 == 0 then
        log(string.format("to client %d | from client %d | game queue full %d | game %s",
            sent, got, dropped, stall > 120 and "NOT RUNNING THE LINK" or "ok"))
    end
end

callbacks:add("frame", onFrame)
callbacks:add("stop", function() closeSock() end)
log(string.format("waiting for the native ROM's mailbox; client expected at %s:%d", HOST, PORT))
