const CLIArgs = @This();

const std = @import("std");
const scenarios = @import("../scenarios/registry.zig");

var program_name: []const u8 = "zgp";

const usage_fmt =
    \\Usage: {s} [global options] [-s|--scenario <name> [scenario args...]] ...
    \\
    \\Global options (before the first -s/--scenario):
    \\  -h, --help          Display this help message and exit
    \\  --list-scenarios    List available initialization scenarios and exit
    \\
    \\Scenario options:
    \\  -s, --scenario <name> [args...]   Queue a scenario to run after app initialization.
    \\                                    All arguments until the next -s/--scenario belong to it.
    \\                                    Pass -h/--help after a scenario name for its usage.
    \\
;

pub const Action = union(enum) {
    run: []const scenarios.Invocation,
    exit_ok,
};

pub const ArgParseError = error{ MissingArgs, InvalidArgs, UnknownScenario, OutOfMemory };

action: Action = .{ .run = &.{} },

pub fn deinit(self: *CLIArgs, allocator: std.mem.Allocator) void {
    switch (self.action) {
        .run => |invocations| {
            if (invocations.len > 0) {
                allocator.free(invocations);
            }
        },
        .exit_ok => {},
    }
}

pub fn display_usage() void {
    std.debug.print(usage_fmt, .{program_name});
    std.debug.print("\n", .{});
    display_scenarios();
}

pub fn display_scenarios() void {
    std.debug.print("Available scenarios:\n", .{});
    for (scenarios.all) |scenario| {
        if (scenario.description.len > 0) {
            std.debug.print("  {s:<22} {s}\n", .{ scenario.name, scenario.description });
        } else {
            std.debug.print("  {s}\n", .{scenario.name});
        }
    }
}

fn isScenarioFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "--scenario");
}

fn isHelpFlag(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help");
}

pub fn init(allocator: std.mem.Allocator, argv: []const [:0]const u8) ArgParseError!CLIArgs {
    if (argv.len > 0) {
        program_name = std.fs.path.basename(argv[0]);
    }
    if (argv.len <= 1) {
        return .{ .action = .{ .run = &.{} } };
    }

    var invocations: std.ArrayList(scenarios.Invocation) = .empty;
    errdefer invocations.deinit(allocator);

    var i: usize = 1;
    while (i < argv.len and !isScenarioFlag(argv[i])) : (i += 1) {
        const arg = argv[i];
        if (isHelpFlag(arg)) {
            display_usage();
            return .{ .action = .exit_ok };
        } else if (std.mem.eql(u8, arg, "--list-scenarios")) {
            display_scenarios();
            return .{ .action = .exit_ok };
        } else {
            display_usage();
            std.debug.print("Unexpected argument: {s}\n", .{arg});
            return error.InvalidArgs;
        }
    }

    while (i < argv.len) {
        // argv[i] is -s or --scenario
        if (i + 1 >= argv.len or isScenarioFlag(argv[i + 1])) {
            display_usage();
            std.debug.print("Missing scenario name after '{s}'\n", .{argv[i]});
            return error.MissingArgs;
        }
        const scenario_name = argv[i + 1];
        const scenario = scenarios.find(scenario_name) orelse {
            std.debug.print("Unknown scenario: '{s}'\n\n", .{scenario_name});
            display_scenarios();
            return error.UnknownScenario;
        };

        const args_start = i + 2;
        var args_end = args_start;
        while (args_end < argv.len and !isScenarioFlag(argv[args_end])) : (args_end += 1) {}
        const scenario_args = argv[args_start..args_end];

        for (scenario_args) |sarg| {
            if (isHelpFlag(sarg)) {
                invocations.deinit(allocator);
                std.debug.print("Scenario: {s}\n", .{scenario.name});
                if (scenario.description.len > 0) {
                    std.debug.print("{s}\n", .{scenario.description});
                }
                if (scenario.usage.len > 0) {
                    std.debug.print("\n{s}\n", .{scenario.usage});
                }
                return .{ .action = .exit_ok };
            }
        }

        try invocations.append(allocator, .{
            .scenario = scenario,
            .args = scenario_args,
        });
        i = args_end;
    }

    return .{ .action = .{ .run = try invocations.toOwnedSlice(allocator) } };
}

test "empty argv yields zero invocations" {
    const argv = [_][:0]const u8{"zgp"};
    var parsed = try CLIArgs.init(std.testing.allocator, &argv);
    defer parsed.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), parsed.action.run.len);
}

test "single scenario with flags and positional args" {
    const argv = [_][:0]const u8{ "zgp", "-s", "load_surface_mesh", "-n", "-c", "bunny.off" };
    var parsed = try CLIArgs.init(std.testing.allocator, &argv);
    defer parsed.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), parsed.action.run.len);
    try std.testing.expectEqualStrings("load_surface_mesh", parsed.action.run[0].scenario.name);
    try std.testing.expectEqual(@as(usize, 3), parsed.action.run[0].args.len);
    try std.testing.expectEqualStrings("-n", parsed.action.run[0].args[0]);
    try std.testing.expectEqualStrings("-c", parsed.action.run[0].args[1]);
    try std.testing.expectEqualStrings("bunny.off", parsed.action.run[0].args[2]);
}

test "chained scenarios" {
    const argv = [_][:0]const u8{
        "zgp",
        "-s",
        "load_surface_mesh",
        "-n",
        "a.off",
        "b.off",
        "--scenario",
        "compute_std_data",
        "--no-bvh",
    };
    var parsed = try CLIArgs.init(std.testing.allocator, &argv);
    defer parsed.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), parsed.action.run.len);
    try std.testing.expectEqualStrings("load_surface_mesh", parsed.action.run[0].scenario.name);
    try std.testing.expectEqual(@as(usize, 3), parsed.action.run[0].args.len);
    try std.testing.expectEqualStrings("compute_std_data", parsed.action.run[1].scenario.name);
    try std.testing.expectEqual(@as(usize, 1), parsed.action.run[1].args.len);
    try std.testing.expectEqualStrings("--no-bvh", parsed.action.run[1].args[0]);
}

test "help and list-scenarios return exit_ok" {
    const argv_help = [_][:0]const u8{ "zgp", "--help" };
    var p1 = try CLIArgs.init(std.testing.allocator, &argv_help);
    defer p1.deinit(std.testing.allocator);
    try std.testing.expect(p1.action == .exit_ok);

    const argv_list = [_][:0]const u8{ "zgp", "--list-scenarios" };
    var p2 = try CLIArgs.init(std.testing.allocator, &argv_list);
    defer p2.deinit(std.testing.allocator);
    try std.testing.expect(p2.action == .exit_ok);

    const argv_shelp = [_][:0]const u8{ "zgp", "-s", "load_surface_mesh", "--help" };
    var p3 = try CLIArgs.init(std.testing.allocator, &argv_shelp);
    defer p3.deinit(std.testing.allocator);
    try std.testing.expect(p3.action == .exit_ok);
}

test "invalid invocations return errors" {
    const stray = [_][:0]const u8{ "zgp", "bunny.off" };
    try std.testing.expectError(error.InvalidArgs, CLIArgs.init(std.testing.allocator, &stray));

    const missing_name = [_][:0]const u8{ "zgp", "-s" };
    try std.testing.expectError(error.MissingArgs, CLIArgs.init(std.testing.allocator, &missing_name));

    const unknown_name = [_][:0]const u8{ "zgp", "-s", "nope" };
    try std.testing.expectError(error.UnknownScenario, CLIArgs.init(std.testing.allocator, &unknown_name));
}
