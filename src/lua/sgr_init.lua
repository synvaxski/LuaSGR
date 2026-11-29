local sgr = require("sgr_std")

-- Wrapper sgr
local isffi, ffi = pcall(require, "ffi")
if not isffi then
    return "Env isn't support ffi!"
end
ffi.cdef[[
    typedef struct {
        uint8_t* ptr;
        size_t len;
    } SGR_ByteSlice;

    typedef struct SGR_Group SGR_Group;
    typedef struct SGR_Channel SGR_Channel;

    SGR_Group* SGR_Thread_NewGroup();
    void SGR_Thread_DeleteGroup(SGR_Group* g);

    SGR_Channel* SGR_Thread_NewChannel(size_t cap, size_t max_group);
    void SGR_Thread_DeleteChannel(SGR_Channel* channel);

    bool SGR_Thread_ChannelAddGroup(SGR_Channel* channel, SGR_Group* group);
    bool SGR_Thread_PushToChannel(SGR_Channel* channel, SGR_ByteSlice data);
    bool SGR_Thread_PopInChannel(SGR_Channel* channel, SGR_ByteSlice* output);
    bool SGR_Thread_Wait(SGR_Group* group, SGR_Channel** channels, size_t count, uint32_t timeout_ms);

    SGR_ByteSlice SGR_Memory_Alloc(size_t size);
    void SGR_Memory_Free(SGR_ByteSlice slice);
]]
sgr.original_ffiload = ffi.load -- If you don't want this wrappper, keep replace with "ffi.load = sgr.original_ffiload"
if sgr.noshared then
    ffi.load = function ()
        print("Can't open extern library, fallback to ffi.C")
        return ffi.C -- ffi.load can't use, so we return ffi.C when load
    end
end

sgr.thread.newGroup = ffi.C.SGR_Thread_NewGroup
sgr.thread.deleteGroup = ffi.C.SGR_Thread_DeleteGroup

sgr.thread.newChannel = ffi.C.SGR_Thread_NewChannel
sgr.thread.deleteChannel = ffi.C.SGR_Thread_DeleteChannel

function sgr.thread.createChannelsArray(...)
    local count = select('#', ...)
    local channels = ffi.new("SGR_Channel*[?]", count)
    for i = 0, count - 1 do
        channels[i] = select(i + 1, ...)
    end
    return channels, count
end

local ChannelMT = {
    addGroup = ffi.C.SGR_Thread_ChannelAddGroup,
    push = ffi.C.SGR_Thread_PushToChannel,
    pop = ffi.C.SGR_Thread_PopInChannel,
}
ChannelMT.__index = ChannelMT
sgr.thread.channel = ffi.metatype("SGR_Channel", ChannelMT)

sgr.thread.wait = ffi.C.SGR_Thread_Wait


sgr.type = {}
sgr.type.byteslice = ffi.typeof("SGR_ByteSlice")
local ByteSlice = sgr.type.byteslice

sgr.memory = {}
sgr.memory.alloc = ffi.C.SGR_Memory_Alloc -- Cast .ptr to some type to use
sgr.memory.free = function (raw, len)
    assert(type(raw) == "cdata")
    if ffi.istype(ByteSlice, raw) then
        ffi.C.SGR_Memory_Free(raw)
    else -- The else branch is not recommended
        ffi.C.SGR_Memory_Free(ByteSlice( ffi.cast("uint8_t*", raw), len ))
    end
end