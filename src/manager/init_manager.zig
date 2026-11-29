const std = @import("std");
const lua_manager = @import("./lua_manager.zig");
const zlua = @import("zlua");
const sgr_std = @import("../module/sgr/multithread.zig");

var gpa: ?std.mem.Allocator = null;
pub fn getGPA() std.mem.Allocator {
    return gpa.?;
}
var lua_vm: *lua_manager.LuaVm = undefined;

pub fn getLuaVm() *lua_manager.LuaVm {
    return lua_vm;
}

pub fn init(allocator: std.mem.Allocator) !void {
    gpa = allocator;
    lua_vm = try lua_manager.LuaVm.init(allocator);
}

pub fn deinit() void {
    std.log.info("init_manager: deinitializing the runtime", .{});
    sgr_std.deinit();
    lua_vm.deinit();
}
