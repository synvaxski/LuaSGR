/// Channel's queue based on Vyukov Bounded MPMC Queue
const std = @import("std");
const zlua = @import("zlua");
const init_manager = @import("../../manager/init_manager.zig");
const lua_manager = @import("../../manager/lua_manager.zig");
const LuaVm = lua_manager.LuaVm;
const Lua = zlua.Lua;

var gpa: std.mem.Allocator = undefined;

var lua_states: std.ArrayList(*LuaVm) = .empty;
var threads: std.ArrayList(std.Thread) = .empty;
var global_io: std.Io = undefined;
var th: std.Io.Threaded = undefined; // Don't use this for multithread

var initialized: bool = false;
pub fn init(lua: *Lua) void {
    if (initialized) return;
    initialized = true;

    gpa = init_manager.getGPA();
    th = .init(gpa, .{});
    global_io = th.io();

    lua.pushFunction(zlua.wrap(createThread));
    lua.setField(-2, "createThread");
}

pub fn deinit() void {
    if (!initialized) return;
    std.log.info("Deinitializing multithread(wait for child thread stop, remember stop it in lua if use)", .{});
    for (threads.items) |thread| {
        thread.join();
    }
    threads.deinit(gpa);
    threads = .empty;
    std.log.info("Deinitialized the child thread", .{});

    std.log.info("Deinitializing multithread(kill LuaVm)", .{});
    for (lua_states.items) |luavm| {
        luavm.deinit();
    }
    lua_states.deinit(gpa);
    lua_states = .empty;
    th.deinit();
    initialized = false;
}
// ==========================================
// Part 1: Create Thread and run
// ==========================================

/// This fn is push and load new lua state, then create thread and threadRun fn will run pcall
pub fn createThread(lua: *Lua) i32 {
    const fnbuf = lua.checkString(1);
    const args_bf = lua.toString(2) catch "";
    const name = lua.toString(3) catch "@workerthread";

    const newluavm = LuaVm.init(gpa) catch @panic("Out Of Memory");
    newluavm.load();

    const newlua = newluavm.lua;

    newlua.loadBuffer(fnbuf, name) catch |err| switch (err) {
        error.OutOfMemory => @panic("Out of memory"),
        error.LuaSyntax => {
            const mes = newlua.toString(-1) catch "Unknown Syntax Error";
            _ = lua.pushString(mes);
            newluavm.deinit();
            lua.raiseError();
        },
    };
    _ = newlua.pushString(args_bf);

    const thread = std.Thread.spawn(.{}, threadRun, .{newlua}) catch |err| {
        const meserr = switch (err) {
            error.ThreadQuotaExceeded => "Failed to create thread: The system thread quota has been exceeded.",
            error.SystemResources => "Insufficient system resources or memory to spawn a new thread. Please close other applications and try again.",
            error.LockedMemoryLimitExceeded => "Failed to create thread: Operating system locked memory limit exceeded.",
            error.OutOfMemory => @panic("Out of memory"),
            error.Unexpected => "An unexpected operating system error occurred while creating a new thread.",
        };
        _ = lua.pushString(meserr);
        newluavm.deinit();
        lua.raiseError();
    };
    threads.append(gpa, thread) catch @panic("Out of memory");
    lua_states.append(gpa, newluavm) catch @panic("Out of memory");
    return 0;
}

fn threadRun(lua: *Lua) void {
    lua.protectedCall(.{ .args = 1 }) catch |err| switch (err) {
        error.OutOfMemory => @panic("Out of memory"),
        error.LuaRuntime, error.LuaMsgHandler => {
            // Panic if child thread error
            const meserr = lua.toString(-1) catch "Unknown Error in child thread";
            std.debug.panic("Lua Error on child thread: \n{s}", .{meserr});
        },
    };
}

// ==========================================
// Group and channel
// ==========================================

const SGR_Group = extern struct {
    state_code: std.atomic.Value(u32) align(64) = .init(0),
    waiters_count: std.atomic.Value(u32) = .init(0),
    io: *std.Io,

    pub inline fn notify(self: *SGR_Group) void {
        _ = self.state_code.fetchAdd(1, .seq_cst);

        if (self.waiters_count.load(.seq_cst) > 0) {
            self.io.futexWake(u32, &self.state_code.raw, std.math.maxInt(u32));
        }
    }

    pub inline fn park(self: *SGR_Group, expected_state: u32, timeout: std.Io.Timeout) void {
        _ = self.waiters_count.fetchAdd(1, .seq_cst);
        defer _ = self.waiters_count.fetchSub(1, .monotonic);

        if (self.state_code.load(.seq_cst) != expected_state) return;

        if (timeout == .none) {
            self.io.futexWaitUncancelable(u32, &self.state_code.raw, expected_state);
        } else {
            self.io.futexWaitTimeout(u32, &self.state_code.raw, expected_state, timeout) catch {};
        }
    }
};

export fn SGR_Thread_NewGroup() callconv(.c) *SGR_Group {
    const g = gpa.create(SGR_Group) catch @panic("Out of memory");
    g.* = .{ .io = &global_io };
    return g;
}
export fn SGR_Thread_DeleteGroup(g: ?*SGR_Group) callconv(.c) void {
    if (g == null) return;
    gpa.destroy(g.?);
}

const SGR_Channel = extern struct {
    enqueue: std.atomic.Value(usize) align(64) = .init(0),
    dequeue: std.atomic.Value(usize) align(64) = .init(0),

    mask: usize,

    slots: [*]Slot,
    capacity: usize,

    groups: [*]?*SGR_Group,
    groups_len: std.atomic.Value(usize) = .init(0),
    max_groups: usize,

    const Slot = struct {
        sequence: std.atomic.Value(usize),
        data: SGR_ByteSlice,
    };

    pub fn init(allocator: std.mem.Allocator, capacity: usize, max_groups: usize) error{OutOfMemory}!?*SGR_Channel {
        const cap = std.math.ceilPowerOfTwo(usize, @max(capacity, 2)) catch return null;
        const grp_cap = @max(max_groups, 1);

        const res = try allocator.create(SGR_Channel);
        errdefer allocator.destroy(res);

        const groups = try allocator.alloc(?*SGR_Group, grp_cap);
        errdefer allocator.free(groups);
        @memset(groups, null);

        const slots = try allocator.alloc(Slot, cap);
        errdefer allocator.free(slots);
        for (slots, 0..) |*slot, i| {
            slot.* = .{
                .sequence = .init(i),
                .data = .{ .ptr = null, .len = 0 },
            };
        }

        res.* = .{
            .mask = cap - 1,

            .slots = slots.ptr,
            .capacity = cap,

            .groups = groups.ptr,
            .max_groups = grp_cap,
        };
        return res;
    }

    pub fn push(self: *SGR_Channel, data: SGR_ByteSlice) bool {
        var pos = self.enqueue.load(.monotonic);
        while (true) {
            const slot = &self.slots[pos & self.mask];
            const seq = slot.sequence.load(.acquire);
            const dif: isize = @as(isize, @bitCast(seq)) -% @as(isize, @bitCast(pos));

            if (dif == 0) {
                if (self.enqueue.cmpxchgWeak(pos, pos +% 1, .monotonic, .monotonic)) |now_enqueue| {
                    pos = now_enqueue;
                    continue;
                }
                slot.data = data;
                slot.sequence.store(pos +% 1, .release);

                const group_count = self.groups_len.load(.acquire);
                for (self.groups[0..group_count]) |groupable| {
                    if (groupable) |g| g.notify();
                }
                return true;
            } else if (dif < 0) {
                return false;
            } else {
                pos = self.enqueue.load(.monotonic);
            }
        }
    }

    pub fn pop(self: *SGR_Channel, out: *SGR_ByteSlice) bool {
        var pos = self.dequeue.load(.monotonic);
        while (true) {
            const slot = &self.slots[pos & self.mask];
            const seq = slot.sequence.load(.acquire);
            const dif = @as(isize, @bitCast(seq)) -% @as(isize, @bitCast(pos +% 1));

            if (dif == 0) {
                if (self.dequeue.cmpxchgWeak(pos, pos +% 1, .monotonic, .monotonic)) |now_dequeue| {
                    pos = now_dequeue;
                    continue;
                }
                out.* = slot.data;
                slot.sequence.store(pos +% self.capacity, .release); // In original document, they use pos + mask + 1 but here we have cap so we use + cap
                return true;
            } else if (dif < 0) {
                return false;
            } else {
                pos = self.dequeue.load(.monotonic);
            }
        }
    }
    // Note: You have to call only before push/pop
    pub fn addGroup(self: *SGR_Channel, group: *SGR_Group) bool {
        var idx = self.groups_len.load(.monotonic);
        while (true) {
            if (idx >= self.max_groups) return false;
            if (self.groups_len.cmpxchgWeak(idx, idx + 1, .monotonic, .monotonic)) |now_idx| {
                idx = now_idx;
                continue;
            }
            break;
        }
        self.groups[idx] = group;
        return true;
    }

    pub inline fn isEmpty(self: *const SGR_Channel) bool {
        const pos = self.dequeue.load(.monotonic);
        const slot = &self.slots[pos & self.mask];
        const seq = slot.sequence.load(.acquire);
        return (@as(isize, @bitCast(seq)) -% @as(isize, @bitCast(pos +% 1))) < 0;
    }

    pub fn deinit(self: *SGR_Channel, allocator: std.mem.Allocator) void {
        allocator.free(self.slots[0..self.capacity]);
        allocator.free(self.groups[0..self.max_groups]);
        allocator.destroy(self);
    }
};

export fn SGR_Thread_NewChannel(cap: usize, max_group: usize) callconv(.c) ?*SGR_Channel {
    return SGR_Channel.init(gpa, cap, max_group) catch @panic("OutOfMemory");
}
export fn SGR_Thread_DeleteChannel(channel: ?*SGR_Channel) callconv(.c) void {
    if (channel == null) return;
    channel.?.deinit(gpa);
}

export fn SGR_Thread_ChannelAddGroup(channel: ?*SGR_Channel, group: ?*SGR_Group) callconv(.c) bool {
    if (channel == null or group == null) return false;
    return channel.?.addGroup(group.?);
}

export fn SGR_Thread_PushToChannel(channel: ?*SGR_Channel, data: SGR_ByteSlice) callconv(.c) bool {
    if (channel) |ch| {
        return ch.push(data);
    }
    return false;
}
export fn SGR_Thread_PopInChannel(channel: ?*SGR_Channel, output: ?*SGR_ByteSlice) callconv(.c) bool {
    if (channel) |ch| if (output) |out| {
        return ch.pop(out);
    };
    return false;
}

export fn SGR_Thread_Wait(group: ?*SGR_Group, chans: [*c]?*SGR_Channel, count: usize, timeout_ms: u32) callconv(.c) bool {
    if (chans == null or count == 0 or group == null) return false;

    const channels = chans[0..count];
    const grp = group.?;

    const has_timeout = (timeout_ms != std.math.maxInt(u32) and timeout_ms > 0);
    const deadline: ?std.Io.Timestamp = if (has_timeout)
        std.Io.Timestamp.now(grp.io.*, .awake).addDuration(.fromMilliseconds(timeout_ms))
    else
        null;

    const wait_timeout: std.Io.Timeout = if (deadline) |d| .{
        .deadline = .{ .raw = d, .clock = .awake },
    } else .none;

    while (true) {
        const expected_state = grp.state_code.load(.acquire);
        for (channels) |maybe_ch| {
            if (maybe_ch) |ch| {
                if (!ch.isEmpty()) return true;
            }
        }
        if (timeout_ms == 0) return false;

        if (deadline) |d| {
            if (std.Io.Timestamp.now(grp.io.*, .awake).nanoseconds >= d.nanoseconds) {
                return false;
            }
        }

        grp.park(expected_state, wait_timeout);
    }
}

// ==========================================
// SGR_ByteSlice and memory allocator
// ==========================================

const c_alignment: std.mem.Alignment = .fromByteUnits(@alignOf(std.c.max_align_t));

/// Buffers returned by Lua / SGR_Memory_Alloc are allocated with c_alignment,
/// so they must be freed with the same alignment AND the same length.
fn freeAligned(slice: []const u8) void {
    if (slice.len == 0) return;
    gpa.rawFree(@constCast(slice), c_alignment, @returnAddress());
}

pub const SGR_ByteSlice = extern struct {
    ptr: ?[*]const u8,
    len: usize,

    pub fn get(slice: []const u8) SGR_ByteSlice {
        return .{
            .ptr = slice.ptr,
            .len = slice.len,
        };
    }
    pub fn toSlice(self: SGR_ByteSlice) []const u8 {
        if (self.ptr) |ptr| {
            return ptr[0..self.len];
        } else {
            return "";
        }
    }
};

export fn SGR_Memory_Alloc(size: usize) callconv(.c) SGR_ByteSlice {
    if (size == 0) return .{ .ptr = null, .len = 0 };
    const slice = gpa.alignedAlloc(u8, c_alignment, size) catch @panic("Out of memory");
    return SGR_ByteSlice.get(slice);
}

export fn SGR_Memory_Free(slice: SGR_ByteSlice) callconv(.c) void {
    freeAligned(slice.toSlice());
}

// ==========================================
// Unit Test (gen by claude)
// ==========================================

// ==========================================
// part 1: pure zig
// ==========================================

fn testSetup() void {
    gpa = std.testing.allocator;
    th = .init(gpa, .{});
    global_io = th.io();
}

fn testTeardown() void {
    th.deinit();
}

fn testElapsedMs(start: std.Io.Timestamp) i96 {
    const now = std.Io.Timestamp.now(global_io, .awake);
    return @divTrunc(now.nanoseconds - start.nanoseconds, std.time.ns_per_ms);
}

/// The queue never dereferences ptr, so tests can carry an ID in len.
fn testMsg(id: usize) SGR_ByteSlice {
    return .{ .ptr = null, .len = id };
}

// ---------- Channel ----------

test "channel: capacity and max_groups are normalized" {
    const alloc = std.testing.allocator;
    const cases = [_][2]usize{ .{ 0, 2 }, .{ 1, 2 }, .{ 2, 2 }, .{ 3, 4 }, .{ 4, 4 }, .{ 5, 8 } };
    for (cases) |case| {
        const ch = (try SGR_Channel.init(alloc, case[0], 0)).?;
        defer ch.deinit(alloc);
        try std.testing.expectEqual(case[1], ch.capacity);
        try std.testing.expectEqual(case[1] - 1, ch.mask);
        try std.testing.expectEqual(@as(usize, 1), ch.max_groups);
    }
}

test "channel: too large capacity returns null" {
    const ch = try SGR_Channel.init(std.testing.allocator, std.math.maxInt(usize), 1);
    try std.testing.expect(ch == null);
}

fn testAllocChannel(alloc: std.mem.Allocator) !void {
    const ch = (try SGR_Channel.init(alloc, 8, 2)).?;
    ch.deinit(alloc);
}

test "channel: no leak on any allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, testAllocChannel, .{});
}

test "channel: FIFO, full, empty over many rounds" {
    const alloc = std.testing.allocator;
    const ch = (try SGR_Channel.init(alloc, 4, 1)).?;
    defer ch.deinit(alloc);

    var out = testMsg(0);
    try std.testing.expect(ch.isEmpty());
    try std.testing.expect(!ch.pop(&out));

    for (0..10) |_| {
        for (0..4) |i| try std.testing.expect(ch.push(testMsg(i)));
        try std.testing.expect(!ch.push(testMsg(99)));
        try std.testing.expect(!ch.isEmpty());

        for (0..4) |i| {
            try std.testing.expect(ch.pop(&out));
            try std.testing.expectEqual(i, out.len);
        }
        try std.testing.expect(ch.isEmpty());
        try std.testing.expect(!ch.pop(&out));
    }
}

test "channel: positions wrap around usize" {
    const alloc = std.testing.allocator;
    const ch = (try SGR_Channel.init(alloc, 4, 1)).?;
    defer ch.deinit(alloc);

    const start: usize = std.math.maxInt(usize) - 1;
    ch.enqueue.store(start, .monotonic);
    ch.dequeue.store(start, .monotonic);
    for (0..ch.capacity) |i| {
        const pos = start +% i;
        ch.slots[pos & ch.mask].sequence.store(pos, .monotonic);
    }

    var out = testMsg(0);
    for (0..3) |_| {
        try std.testing.expect(ch.isEmpty());
        for (0..4) |i| try std.testing.expect(ch.push(testMsg(i)));
        try std.testing.expect(!ch.push(testMsg(99)));
        for (0..4) |i| {
            try std.testing.expect(!ch.isEmpty());
            try std.testing.expect(ch.pop(&out));
            try std.testing.expectEqual(i, out.len);
        }
        try std.testing.expect(!ch.pop(&out));
    }
}

// ---------- Group ----------

test "group: addGroup limit and notify on successful push only" {
    testSetup();
    defer testTeardown();

    const a = SGR_Thread_NewGroup();
    defer SGR_Thread_DeleteGroup(a);
    const b = SGR_Thread_NewGroup();
    defer SGR_Thread_DeleteGroup(b);
    const extra = SGR_Thread_NewGroup();
    defer SGR_Thread_DeleteGroup(extra);

    const ch = SGR_Thread_NewChannel(2, 2).?;
    defer SGR_Thread_DeleteChannel(ch);

    try std.testing.expect(SGR_Thread_ChannelAddGroup(ch, a));
    try std.testing.expect(SGR_Thread_ChannelAddGroup(ch, b));
    try std.testing.expect(!SGR_Thread_ChannelAddGroup(ch, extra));

    try std.testing.expect(ch.push(testMsg(1)));
    try std.testing.expect(ch.push(testMsg(2)));
    try std.testing.expect(!ch.push(testMsg(3)));

    try std.testing.expectEqual(@as(u32, 2), a.state_code.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 2), b.state_code.load(.monotonic));
    try std.testing.expectEqual(@as(u32, 0), extra.state_code.load(.monotonic));
}

test "group: park returns on stale state and on timeout" {
    testSetup();
    defer testTeardown();

    const grp = SGR_Thread_NewGroup();
    defer SGR_Thread_DeleteGroup(grp);

    // State differs from expected: must return without sleeping.
    grp.park(1, .none);
    try std.testing.expectEqual(@as(u32, 0), grp.waiters_count.load(.monotonic));

    grp.park(0, .{ .duration = .{ .raw = .fromMilliseconds(20), .clock = .awake } });
    try std.testing.expectEqual(@as(u32, 0), grp.waiters_count.load(.monotonic));
}

// ---------- Wait ----------

test "wait: invalid arguments" {
    testSetup();
    defer testTeardown();

    const grp = SGR_Thread_NewGroup();
    defer SGR_Thread_DeleteGroup(grp);
    var chans = [_]?*SGR_Channel{null};

    try std.testing.expect(!SGR_Thread_Wait(null, &chans, 1, 0));
    try std.testing.expect(!SGR_Thread_Wait(grp, null, 1, 0));
    try std.testing.expect(!SGR_Thread_Wait(grp, &chans, 0, 0));
    // Only null channels: times out.
    try std.testing.expect(!SGR_Thread_Wait(grp, &chans, 1, 10));
}

test "wait: zero timeout, finite timeout, data already there" {
    testSetup();
    defer testTeardown();

    const grp = SGR_Thread_NewGroup();
    defer SGR_Thread_DeleteGroup(grp);
    const ch = SGR_Thread_NewChannel(2, 1).?;
    defer SGR_Thread_DeleteChannel(ch);
    try std.testing.expect(ch.addGroup(grp));
    var chans = [_]?*SGR_Channel{ null, ch };

    try std.testing.expect(!SGR_Thread_Wait(grp, &chans, chans.len, 0));

    const start = std.Io.Timestamp.now(global_io, .awake);
    try std.testing.expect(!SGR_Thread_Wait(grp, &chans, chans.len, 50));
    try std.testing.expect(testElapsedMs(start) >= 50);

    try std.testing.expect(ch.push(testMsg(1)));
    try std.testing.expect(SGR_Thread_Wait(grp, &chans, chans.len, 0));
    try std.testing.expect(SGR_Thread_Wait(grp, &chans, chans.len, 1000));
    try std.testing.expect(SGR_Thread_Wait(grp, &chans, chans.len, std.math.maxInt(u32)));
}

fn testPushWhenParked(grp: *SGR_Group, ch: *SGR_Channel) void {
    while (grp.waiters_count.load(.seq_cst) == 0) {
        std.Thread.yield() catch {};
    }
    _ = ch.push(testMsg(7));
}

test "wait: woken by another thread" {
    testSetup();
    defer testTeardown();

    const grp = SGR_Thread_NewGroup();
    defer SGR_Thread_DeleteGroup(grp);
    const first = SGR_Thread_NewChannel(2, 1).?;
    defer SGR_Thread_DeleteChannel(first);
    const second = SGR_Thread_NewChannel(2, 1).?;
    defer SGR_Thread_DeleteChannel(second);
    try std.testing.expect(first.addGroup(grp));
    try std.testing.expect(second.addGroup(grp));
    var chans = [_]?*SGR_Channel{ first, second };

    for (0..100) |_| {
        const producer = try std.Thread.spawn(.{}, testPushWhenParked, .{ grp, second });
        const start = std.Io.Timestamp.now(global_io, .awake);
        const ready = SGR_Thread_Wait(grp, &chans, chans.len, 5000);
        const elapsed = testElapsedMs(start);
        producer.join();

        try std.testing.expect(ready);
        // A lost wake-up still returns true after the deadline, so check time too.
        try std.testing.expect(elapsed < 2500);

        var out = testMsg(0);
        try std.testing.expect(second.pop(&out));
        try std.testing.expectEqual(@as(usize, 7), out.len);
    }
}

// ---------- Export functions and memory ----------

test "export: null pointers are ignored" {
    var out = testMsg(0);
    SGR_Thread_DeleteGroup(null);
    SGR_Thread_DeleteChannel(null);
    try std.testing.expect(!SGR_Thread_ChannelAddGroup(null, null));
    try std.testing.expect(!SGR_Thread_PushToChannel(null, out));
    try std.testing.expect(!SGR_Thread_PopInChannel(null, &out));
}

test "export: channel round trip with owned buffer" {
    testSetup();
    defer testTeardown();

    try std.testing.expect(SGR_Thread_NewChannel(std.math.maxInt(usize), 1) == null);

    const ch = SGR_Thread_NewChannel(2, 1).?;
    defer SGR_Thread_DeleteChannel(ch);
    try std.testing.expect(!SGR_Thread_ChannelAddGroup(ch, null));
    try std.testing.expect(!SGR_Thread_PopInChannel(ch, null));

    const buf = SGR_Memory_Alloc(5);
    @memcpy(@constCast(buf.toSlice()), "hello");
    try std.testing.expect(SGR_Thread_PushToChannel(ch, buf));

    var out = testMsg(0);
    try std.testing.expect(SGR_Thread_PopInChannel(ch, &out));
    try std.testing.expectEqualStrings("hello", out.toSlice());
    SGR_Memory_Free(out);
}

test "memory: alloc, alignment, free" {
    gpa = std.testing.allocator;

    const empty = SGR_Memory_Alloc(0);
    try std.testing.expect(empty.ptr == null);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    SGR_Memory_Free(empty);

    for ([_]usize{ 1, 7, 16, 33, 4096 }) |size| {
        const buf = SGR_Memory_Alloc(size);
        defer SGR_Memory_Free(buf);
        try std.testing.expectEqual(size, buf.len);
        try std.testing.expect(std.mem.isAligned(@intFromPtr(buf.ptr.?), @alignOf(std.c.max_align_t)));
        @memset(@constCast(buf.toSlice()), 0xAA);
    }
}

test "byteslice: get and toSlice" {
    const text: []const u8 = "abc";
    const s = SGR_ByteSlice.get(text);
    try std.testing.expectEqual(text.len, s.len);
    try std.testing.expectEqualStrings(text, s.toSlice());
    try std.testing.expectEqualStrings("", testMsg(10).toSlice());
}

// ---------- MPMC stress ----------

const TestStress = struct {
    const producer_count = 4;
    const consumer_count = 4;
    const per_producer = 20_000;
    const total = producer_count * per_producer;
    const limit_ms = 30_000;

    ch: *SGR_Channel,
    grp: *SGR_Group,
    seen: []std.atomic.Value(u32),
    received: std.atomic.Value(usize) = .init(0),
    start: std.Io.Timestamp,

    fn produce(self: *TestStress, index: usize) void {
        for (0..per_producer) |i| {
            while (!self.ch.push(testMsg(index * per_producer + i))) {
                if (testElapsedMs(self.start) > limit_ms) return;
                std.Thread.yield() catch {};
            }
        }
    }

    fn consume(self: *TestStress) void {
        var chans = [_]?*SGR_Channel{self.ch};
        var out = testMsg(0);
        while (self.received.load(.monotonic) < total) {
            if (testElapsedMs(self.start) > limit_ms) return;
            if (self.ch.pop(&out)) {
                // Out of range IDs are not counted, so the test fails below.
                if (out.len >= total) continue;
                _ = self.seen[out.len].fetchAdd(1, .monotonic);
                _ = self.received.fetchAdd(1, .monotonic);
            } else {
                _ = SGR_Thread_Wait(self.grp, &chans, chans.len, 10);
            }
        }
    }
};

test "stress: MPMC delivers every message exactly once" {
    testSetup();
    defer testTeardown();

    const grp = SGR_Thread_NewGroup();
    defer SGR_Thread_DeleteGroup(grp);
    const ch = SGR_Thread_NewChannel(64, 1).?;
    defer SGR_Thread_DeleteChannel(ch);
    try std.testing.expect(ch.addGroup(grp));

    const seen = try std.testing.allocator.alloc(std.atomic.Value(u32), TestStress.total);
    defer std.testing.allocator.free(seen);
    @memset(seen, .init(0));

    var ctx: TestStress = .{
        .ch = ch,
        .grp = grp,
        .seen = seen,
        .start = std.Io.Timestamp.now(global_io, .awake),
    };

    var consumers: [TestStress.consumer_count]std.Thread = undefined;
    for (&consumers) |*t| t.* = try std.Thread.spawn(.{}, TestStress.consume, .{&ctx});

    var producers: [TestStress.producer_count]std.Thread = undefined;
    for (&producers, 0..) |*t, i| t.* = try std.Thread.spawn(.{}, TestStress.produce, .{ &ctx, i });

    for (producers) |t| t.join();
    for (consumers) |t| t.join();

    try std.testing.expectEqual(@as(usize, TestStress.total), ctx.received.load(.monotonic));
    for (seen) |*count| try std.testing.expectEqual(@as(u32, 1), count.load(.monotonic));
    try std.testing.expect(ch.isEmpty());
}

// ==========================================
// part 2: lua
// ==========================================

/// Shared Lua helpers, prepended to the scripts below.
const test_lua_prelude =
    \\local sgr = require("sgr_std")
    \\local ffi = require("ffi")
    \\local ByteSlice = sgr.type.byteslice
    \\
    \\local function send(ch, str)
    \\    local buf = sgr.memory.alloc(#str)
    \\    if #str > 0 then ffi.copy(buf.ptr, str, #str) end
    \\    assert(ch:push(buf), "channel is full")
    \\end
    \\
    \\-- Returns nil when the channel is empty
    \\local function recv(ch)
    \\    local out = ByteSlice()
    \\    if not ch:pop(out) then return nil end
    \\    local str = out.len > 0 and ffi.string(out.ptr, out.len) or ""
    \\    sgr.memory.free(out)
    \\    return str
    \\end
    \\
    \\local function recvWait(group, ch)
    \\    local arr, count = sgr.thread.createChannelsArray(ch)
    \\    while true do
    \\        local str = recv(ch)
    \\        if str then return str end
    \\        assert(sgr.thread.wait(group, arr, count, 5000), "timeout")
    \\    end
    \\end
    \\
    \\local function toAddr(ptr)
    \\    return string.format("%.0f", tonumber(ffi.cast("uintptr_t", ptr)))
    \\end
    \\
    \\local function fromAddr(ctype, str)
    \\    return ffi.cast(ctype, ffi.cast("uintptr_t", tonumber(str)))
    \\end
    \\
;

fn testRunLua(lua: *Lua, code: [:0]const u8) !void {
    errdefer std.debug.print("Lua test error: {s}\n", .{lua.toString(-1) catch "unknown"});
    try lua.loadBuffer(code, "@test");
    try lua.protectedCall(.{});
}

/// Channels and groups may only be deleted after the child threads stop using them.
fn testJoinThreads() void {
    for (threads.items) |thread| {
        thread.join();
    }
    threads.clearRetainingCapacity();
}

test "lua: only the first VM gets createThread" {
    try init_manager.init(std.testing.allocator);
    defer init_manager.deinit();
    const main_vm = init_manager.getLuaVm();
    main_vm.load();

    try testRunLua(main_vm.lua,
        \\local sgr = require("sgr_std")
        \\assert(type(sgr.thread.createThread) == "function")
        \\assert(sgr.thread.newGroup ~= nil)
    );

    const other = try LuaVm.init(std.testing.allocator);
    defer other.deinit();
    other.load();

    try testRunLua(other.lua,
        \\local sgr = require("sgr_std")
        \\assert(sgr.thread.createThread == nil)
        \\assert(sgr.thread.newGroup ~= nil)
        \\assert(sgr.thread.newChannel ~= nil)
        \\assert(sgr.thread.wait ~= nil)
    );

    // The second load must not break the first VM.
    try testRunLua(main_vm.lua,
        \\local sgr = require("sgr_std")
        \\assert(type(sgr.thread.createThread) == "function")
    );
}

test "lua: group and channel through FFI" {
    try init_manager.init(std.testing.allocator);
    defer init_manager.deinit();
    const main_vm = init_manager.getLuaVm();
    main_vm.load();

    try testRunLua(main_vm.lua, test_lua_prelude ++
        \\local g = sgr.thread.newGroup()
        \\local ch = sgr.thread.newChannel(2, 1)
        \\assert(ch ~= nil)
        \\assert(ch:addGroup(g) == true)
        \\assert(ch:addGroup(g) == false)
        \\
        \\local arr, count = sgr.thread.createChannelsArray(ch)
        \\assert(count == 1)
        \\assert(sgr.thread.wait(g, arr, count, 0) == false)
        \\assert(sgr.thread.wait(g, arr, count, 10) == false)
        \\assert(recv(ch) == nil)
        \\
        \\send(ch, "first")
        \\send(ch, "a\0b")
        \\local extra = sgr.memory.alloc(1)
        \\assert(ch:push(extra) == false)
        \\sgr.memory.free(extra)
        \\
        \\assert(sgr.thread.wait(g, arr, count, 0) == true)
        \\assert(recv(ch) == "first")
        \\assert(recv(ch) == "a\0b")
        \\assert(recv(ch) == nil)
        \\
        \\sgr.thread.deleteChannel(ch)
        \\sgr.thread.deleteGroup(g)
    );
}

test "lua: memory alloc and both free branches" {
    try init_manager.init(std.testing.allocator);
    defer init_manager.deinit();
    const main_vm = init_manager.getLuaVm();
    main_vm.load();

    // A leak or a wrong length is reported by std.testing.allocator.
    try testRunLua(main_vm.lua, test_lua_prelude ++
        \\local empty = sgr.memory.alloc(0)
        \\assert(empty.ptr == nil and empty.len == 0)
        \\sgr.memory.free(empty)
        \\
        \\local a = sgr.memory.alloc(32)
        \\assert(a.ptr ~= nil and a.len == 32)
        \\ffi.fill(a.ptr, a.len, 0xAA)
        \\sgr.memory.free(a)
        \\
        \\local b = sgr.memory.alloc(33)
        \\sgr.memory.free(b.ptr, b.len)
        \\
        \\local d = sgr.memory.alloc(17)
        \\sgr.memory.free(ffi.cast("char*", d.ptr), d.len)
        \\
        \\assert(pcall(sgr.memory.free, "not cdata", 1) == false)
    );
}

test "lua: createThread reports bad input" {
    try init_manager.init(std.testing.allocator);
    defer init_manager.deinit();
    const main_vm = init_manager.getLuaVm();
    main_vm.load();

    try testRunLua(main_vm.lua,
        \\local sgr = require("sgr_std")
        \\local ok, err = pcall(sgr.thread.createThread, "this is not lua (", "", "@broken")
        \\assert(ok == false)
        \\assert(type(err) == "string" and err:find("broken", 1, true), tostring(err))
        \\assert(pcall(sgr.thread.createThread) == false)
    );

    try std.testing.expectEqual(@as(usize, 0), threads.items.len);
    try std.testing.expectEqual(@as(usize, 0), lua_states.items.len);
}

// Note: a Lua error inside a child thread panics the whole test process.
test "lua: createThread without args passes an empty string" {
    try init_manager.init(std.testing.allocator);
    defer init_manager.deinit();
    const main_vm = init_manager.getLuaVm();
    main_vm.load();

    try testRunLua(main_vm.lua,
        \\local sgr = require("sgr_std")
        \\sgr.thread.createThread([[
        \\    local args = ...
        \\    assert(args == "", "expected empty args")
        \\]])
    );

    try std.testing.expectEqual(@as(usize, 1), threads.items.len);
    try std.testing.expectEqual(@as(usize, 1), lua_states.items.len);
}

test "lua: workers exchange data through channels" {
    try init_manager.init(std.testing.allocator);
    defer init_manager.deinit();
    const main_vm = init_manager.getLuaVm();
    main_vm.load();

    const worker = test_lua_prelude ++
        \\local args = ...
        \\local a, b, c = args:match("^(%d+),(%d+),(%d+)$")
        \\local jobs = fromAddr("SGR_Channel*", a)
        \\local results = fromAddr("SGR_Channel*", b)
        \\local group = fromAddr("SGR_Group*", c)
        \\
        \\assert(sgr.thread.createThread == nil, "child must not create threads")
        \\
        \\while true do
        \\    local job = recvWait(group, jobs)
        \\    if job == "stop" then break end
        \\    send(results, tostring(tonumber(job) * 2))
        \\end
    ;
    _ = main_vm.lua.pushString(worker);
    main_vm.lua.setGlobal("WORKER_CODE");

    try testRunLua(main_vm.lua, test_lua_prelude ++
        \\local workers, total = 4, 200
        \\jobGroup = sgr.thread.newGroup()
        \\resultGroup = sgr.thread.newGroup()
        \\jobs = sgr.thread.newChannel(256, 1)
        \\results = sgr.thread.newChannel(256, 1)
        \\-- addGroup before any thread starts
        \\assert(jobs:addGroup(jobGroup))
        \\assert(results:addGroup(resultGroup))
        \\
        \\local args = toAddr(jobs) .. "," .. toAddr(results) .. "," .. toAddr(jobGroup)
        \\for _ = 1, workers do
        \\    sgr.thread.createThread(WORKER_CODE, args, "@worker")
        \\end
        \\
        \\for i = 1, total do send(jobs, tostring(i)) end
        \\
        \\local seen = {}
        \\for _ = 1, total do
        \\    local value = tonumber(recvWait(resultGroup, results))
        \\    assert(not seen[value], "duplicated result")
        \\    seen[value] = true
        \\end
        \\for i = 1, total do assert(seen[i * 2], "missing result") end
        \\
        \\for _ = 1, workers do send(jobs, "stop") end
    );

    try std.testing.expectEqual(@as(usize, 4), threads.items.len);
    testJoinThreads();

    try testRunLua(main_vm.lua,
        \\local sgr = require("sgr_std")
        \\sgr.thread.deleteChannel(jobs)
        \\sgr.thread.deleteChannel(results)
        \\sgr.thread.deleteGroup(jobGroup)
        \\sgr.thread.deleteGroup(resultGroup)
    );
}
