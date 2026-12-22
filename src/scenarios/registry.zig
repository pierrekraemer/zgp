const std = @import("std");
const AppContext = @import("../AppContext.zig");

// Register new scenarios here (1 line per file in src/scenarios/).
const scenario_modules = .{
    .load_surface_mesh = @import("load_surface_mesh.zig"),
    .compute_std_data = @import("compute_std_data.zig"),
};

pub const RunFn = *const fn (app_ctx: *AppContext, args: []const [:0]const u8) anyerror!void;

pub const Scenario = struct {
    name: []const u8,
    description: []const u8,
    usage: []const u8,
    run: RunFn,
};

pub const Invocation = struct {
    scenario: *const Scenario,
    args: []const [:0]const u8,
};

pub const all: []const Scenario = blk: {
    const field_names = @typeInfo(@TypeOf(scenario_modules)).@"struct".field_names;
    var list: [field_names.len]Scenario = undefined;
    for (field_names, 0..) |name, i| {
        const Mod = @field(scenario_modules, name);
        if (!@hasDecl(Mod, "run")) {
            @compileError("Scenario '" ++ name ++ "' must declare `pub fn run(app_ctx: *AppContext, args: []const [:0]const u8) !void`.");
        }
        const Wrapper = struct {
            fn call(app_ctx: *AppContext, args: []const [:0]const u8) anyerror!void {
                try Mod.run(app_ctx, args);
            }
        };
        list[i] = .{
            .name = name,
            .description = if (@hasDecl(Mod, "description")) Mod.description else "",
            .usage = if (@hasDecl(Mod, "usage")) Mod.usage else "",
            .run = &Wrapper.call,
        };
    }
    const final = list;
    break :blk &final;
};

pub fn find(name: []const u8) ?*const Scenario {
    for (all) |*scenario| {
        if (std.mem.eql(u8, scenario.name, name)) {
            return scenario;
        }
    }
    return null;
}

test "registry finds registered scenarios" {
    try std.testing.expect(find("load_surface_mesh") != null);
    try std.testing.expect(find("compute_std_data") != null);
    try std.testing.expect(find("nonexistent") == null);
}
