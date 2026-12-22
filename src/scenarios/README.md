# Initialization Scenarios

Scenarios are small Zig modules executed at startup to load data, compute derived attributes, configure module parameters, or set up repeatable workflows.

## Overview & Lifecycle

1. **CLI validation (before SDL starts)**: `CLIArgs.init` parses `-s`/`--scenario` invocations and checks scenario names against `registry.zig`. `--help`, `--list-scenarios`, `-s <name> --help`, and invalid/unknown invocations exit before creating the SDL/OpenGL window.
2. **Execution (after `wireUp()`)**: Inside `sdlAppInit`, `app_ctx.runScenarios(...)` runs queued scenarios sequentially right after `app_ctx.wireUp()`. At that point SDL, OpenGL 4.1, `View`, ImGui, all model stores, and all modules are initialized and wired up.
3. **Final redraw**: After the last scenario returns without error, `runScenarios` calls `app_ctx.view.requestRedraw()`. If any scenario returns an error, execution stops immediately and logs which scenario failed.

## Running & Chaining from the CLI

With no arguments, `zgp` opens an empty viewport. Use `-s` or `--scenario` to queue scenarios; every argument until the next `-s`/`--scenario` belongs to that scenario.

```sh
# List registered scenarios
./zig-out/bin/zgp --list-scenarios

# General help or help for a specific scenario
./zig-out/bin/zgp --help
./zig-out/bin/zgp -s load_surface_mesh --help

# Single scenario
./zig-out/bin/zgp -s load_surface_mesh -n -c bunny.off

# Chained scenarios (note: `zig build run -- ...` works cleanly with -s)
./zig-out/bin/zgp -s load_surface_mesh -n -c bunny.off -s compute_std_data
./zig-out/bin/zgp -s load_surface_mesh -n a.off b.off -s compute_std_data --all --no-bvh
```

## Creating & Registering a New Scenario

1. Create `src/scenarios/<name>.zig`.
2. Expose the required `run` function (and optional `description` / `usage` strings):
   - `pub fn run(app_ctx: *AppContext, args: []const [:0]const u8) !void` *(required — checked at comptime)*
   - `pub const description: []const u8` *(optional — shown by `--list-scenarios` and `--help`)*
   - `pub const usage: []const u8` *(optional — shown by `-s <name> --help`)*
3. Add one line to `scenario_modules` in [`registry.zig`](registry.zig):

```zig
const scenario_modules = .{
    .load_surface_mesh = @import("load_surface_mesh.zig"),
    .compute_std_data = @import("compute_std_data.zig"),
    .my_scenario = @import("my_scenario.zig"),
};
```

The field name in `scenario_modules` becomes the CLI name used with `-s <name>`.

### Minimal Template

```zig
const std = @import("std");
const zgp_log = std.log.scoped(.zgp);

const AppContext = @import("../AppContext.zig");

pub const description: []const u8 = "Short summary shown in --list-scenarios.";

pub const usage: []const u8 =
    \\Usage: -s my_scenario [--flag] [--value <float>]
    \\
    \\Options:
    \\  --flag             Enable some behavior
    \\  --value <float>    Numeric parameter (default: 1.0)
;

pub fn run(app_ctx: *AppContext, args: []const [:0]const u8) !void {
    var flag = false;
    var value: f32 = 1.0;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--flag")) {
            flag = true;
        } else if (std.mem.eql(u8, arg, "--value")) {
            if (i + 1 >= args.len) {
                zgp_log.err("my_scenario: option '--value' requires a number", .{});
                return error.MissingArgs;
            }
            i += 1;
            value = std.fmt.parseFloat(f32, args[i]) catch {
                zgp_log.err("my_scenario: invalid float '{s}'", .{args[i]});
                return error.InvalidArgs;
            };
        } else {
            zgp_log.err("my_scenario: unknown argument '{s}'", .{arg});
            return error.InvalidArgs;
        }
    }

    _ = flag;
    _ = value;
    _ = app_ctx;
}
```

> Note: `-h` and `--help` inside a scenario's arguments are intercepted by `CLIArgs` to print `description` and `usage` without calling `run`.

## What a Scenario Can Do

Because scenarios are compiled Zig code receiving `*AppContext`, they have full type-safe access to:

- **Model stores**: `app_ctx.surface_mesh_store`, `app_ctx.point_cloud_store`, `app_ctx.incidence_graph_store`
- **Concrete modules**: e.g. `app_ctx.surface_mesh_std_datas`, `app_ctx.surface_mesh_renderer`, `app_ctx.surface_mesh_parameterization`, `app_ctx.surface_mesh_procedural_texturing`, etc.
- **View & runtime utilities**: `app_ctx.view`, `app_ctx.io`, `app_ctx.allocator`, `app_ctx.rng`

Keep `zgp`'s store invariants in mind when mutating models:

- After writing to a `CellData`/`PointData` column, call the corresponding `store.*DataUpdated(...)`.
- After modifying topology, call `store.*ConnectivityUpdated(...)`.
- After modifying a `SurfaceMesh.CellSet`, call `surface_mesh_store.surfaceMeshCellSetUpdated(...)`.
- `runScenarios` automatically calls `app_ctx.view.requestRedraw()` after all scenarios finish, though calling it inside a scenario is also safe.
- Log diagnostics with `zgp_log` (`std.log.scoped(.zgp)`) instead of `std.debug.print`.

## Working with `selected_model`

Scenarios pass context to subsequent scenarios primarily through `app_ctx.selected_model`.

- `app_ctx.selected_model` holds at most **one** selected model at a time.
- **Always use `app_ctx.selectModel(model)`** instead of assigning `app_ctx.selected_model` directly. It updates `selected_model`, calls `selectedModelChanged()` on every module, and requests a redraw.
- **Producers** (like [`load_surface_mesh.zig`](load_surface_mesh.zig)) select the model they create or load via `app_ctx.selectModel(.{ .surface_mesh = sm })`. When loading multiple meshes, only the **last** loaded mesh remains selected.
- **Consumers** (like [`compute_std_data.zig`](compute_std_data.zig)) operate on `app_ctx.selected_model` by default, and optionally offer flags like `--mesh <name>` (looking up `app_ctx.surface_mesh_store.surface_meshes.get(name)`) or `--all` for targeting multiple models explicitly.

## Composing Scenarios in Zig

A scenario can directly `@import` sibling scenario files and call their `run` functions to build reusable multi-step presets without long command lines:

```zig
const std = @import("std");
const AppContext = @import("../AppContext.zig");

const load_surface_mesh = @import("load_surface_mesh.zig");
const compute_std_data = @import("compute_std_data.zig");

pub const description: []const u8 = "Load a normalized, centered mesh and compute its std datas and BVH.";

pub const usage: []const u8 =
    \\Usage: -s setup_mesh <mesh_file>
;

pub fn run(app_ctx: *AppContext, args: []const [:0]const u8) !void {
    if (args.len != 1) return error.InvalidArgs;

    try load_surface_mesh.run(app_ctx, &.{ "-n", "-c", args[0] });
    try compute_std_data.run(app_ctx, &.{});
}
```

Registering `setup_mesh` in `registry.zig` lets you run `./zig-out/bin/zgp -s setup_mesh bunny.off` as a single step, and it can still be chained with other scenarios on the CLI.
