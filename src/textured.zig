const std = @import("std");
const c = @import("c");
const zstbi = @import("zstbi");
const AppContext = @import("AppContext.zig");
const imgui = @import("ui/imgui.zig");

pub const std_options: std.Options = .{ .log_level = .debug };
var minimum_distance: f32 = 0.03;

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var mesh: [:0]const u8 = "../off/pot.off";
    var i: usize = 1;
    if (i < args.len and std.mem.eql(u8, args[i], "--minimum-distance")) {
        i += 1;
        if (i == args.len) return usage();
        minimum_distance = std.fmt.parseFloat(f32, args[i]) catch return usage();
        if (!std.math.isFinite(minimum_distance) or minimum_distance <= 0) return usage();
        i += 1;
    }
    if (i < args.len) {
        if (args.len - i != 1 or std.mem.startsWith(u8, args[i], "-")) return usage();
        mesh = args[i];
    }
    c.SDL_SetMainReady();
    defer c.SDL_Quit();
    zstbi.init(init.io, init.gpa);
    defer zstbi.deinit();

    var ctx = try AppContext.init(init.io, init.gpa);
    try ctx.wireUp();
    defer ctx.deinit();
    defer imgui.deinit();
    try ctx.readArgs(.{ .center = true, .normalize = true, .mesh_files = &.{mesh} });
    try prepare(&ctx);

    while (true) {
        var event: c.SDL_Event = undefined;
        while (c.SDL_PollEvent(&event)) {
            if (event.type == c.SDL_EVENT_QUIT or
                (event.type == c.SDL_EVENT_KEY_DOWN and event.key.key == c.SDLK_ESCAPE)) return 0;
            ctx.sdlEvent(&event);
        }
        if (!try ctx.mainUI()) return 0;
    }
}

fn usage() u8 {
    std.debug.print("Usage: zgp-textured [--minimum-distance positive-number] [mesh-file]\n", .{});
    return 1;
}

fn prepare(ctx: *AppContext) !void {
    const sm = ctx.surface_mesh_store.surface_meshes.values()[0];
    ctx.selected_model = .{ .surface_mesh = sm };
    for (ctx.modules.items) |module| module.selectedModelChanged();

    if (sm.nbCells(.face) == 0) return error.EmptyMesh;
    var faces = sm.faceIterator();
    while (faces.next()) |face| {
        const d = sm.dart(face);
        if (sm.phi1(sm.phi1(d)) != sm.phi_1(d)) return error.ExpectedTriangleMesh;
    }

    const info = ctx.surface_mesh_store.surfaceMeshInfo(sm);
    const positions = info.std_datas.vertex_position.?;
    info.bvh = try @TypeOf(info.bvh).init(sm, positions);
    info.bvh_last_update = std.Io.Timestamp.now(ctx.io, .real);
    ctx.surface_mesh_std_datas.updateComputableStdDatas(sm);

    // Make a given mesh and spacing reproduce the same patches on each launch.
    ctx.rng = .init(42);
    const pd = ctx.surface_mesh_parameterization.surfaceMeshParameterizationData(sm);
    try pd.generateSamples(&info.bvh, positions, info.std_datas.face_normal.?, minimum_distance, null);
    if (pd.samples.?.nbPoints() < 3) return error.TooFewSamples;
    pd.connectSamples(positions, info.std_datas.edge_length.?, info.std_datas.corner_angle.?) catch |err| {
        std.log.err("Connect samples failed at distance {d}: {t}", .{ minimum_distance, err });
        return err;
    };
    pd.parameterizeSamplePatches(positions, .{}) catch |err| {
        std.log.err("Parameterize sample patches failed at distance {d}: {t}", .{ minimum_distance, err });
        return err;
    };
    try ctx.surface_mesh_procedural_texturing.initializeData(sm);
    try ctx.surface_mesh_procedural_texturing.initializeTexture(sm);
    ctx.view.requestRedraw();
}
