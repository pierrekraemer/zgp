const SurfaceMeshSelection = @This();

const std = @import("std");
const assert = std.debug.assert;
const gl = @import("gl");

const imgui_utils = @import("../ui/imgui.zig");
const zgp_log = std.log.scoped(.zgp);

const c = @import("c");

const AppContext = @import("../AppContext.zig");
const Module = @import("Module.zig");
const SurfaceMesh = @import("../models/surface/SurfaceMesh.zig");
const SurfaceMeshStdData = @import("../models/SurfaceMeshStore.zig").SurfaceMeshStdData;

const PointSphere = @import("../rendering/shaders/point_sphere/PointSphere.zig");
const LineCylinder = @import("../rendering/shaders/line_cylinder/LineCylinder.zig");
const TriFlat = @import("../rendering/shaders/tri_flat/TriFlat.zig");
const VBO = @import("../rendering/VBO.zig");
const IBO = @import("../rendering/IBO.zig");

const vec = @import("../geometry/vec.zig");
const Vec3f = vec.Vec3f;
const Vec4f = vec.Vec4f;
const mat = @import("../geometry/mat.zig");
const Mat4f = mat.Mat4f;

const color = @import("../utils/color.zig");
const selection = @import("../models/surface/selection.zig");

const min_selection_radius: f32 = 0.0005;
const max_selection_radius: f32 = 1.0;

const HoveredCell = union(enum) {
    vertex: SurfaceMesh.Vertex,
    edge: SurfaceMesh.Edge,
    face: SurfaceMesh.Face,

    fn eql(a: HoveredCell, b: HoveredCell) bool {
        return std.meta.eql(a, b);
    }
};

const SelectionData = struct {
    point_sphere_shader_parameters: PointSphere.Parameters,
    line_cylinder_shader_parameters: LineCylinder.Parameters,
    tri_flat_shader_parameters: TriFlat.Parameters,
    
    sel_ctx: selection.WithinSphereSelectionContext = .{},

    selected_vertex_set: ?*SurfaceMesh.VertexSet = null,
    selected_edge_set: ?*SurfaceMesh.EdgeSet = null,
    selected_face_set: ?*SurfaceMesh.FaceSet = null,

    selecting_cell_type: SurfaceMesh.CellType = .vertex,
    selection_mode: SelectionMode = .single,
    selection_radius: f32 = 0.05,

    pub fn init() SelectionData {
        var p = PointSphere.Parameters.init();
        p.sphere_radius = 0.002;
        p.sphere_color = .{ 0.0, 1.0, 0.0, 1.0 };
        var l = LineCylinder.Parameters.init();
        l.cylinder_radius = 0.0005;
        l.cylinder_color = .{ 0.0, 1.0, 0.0, 1.0 };
        var t = TriFlat.Parameters.init();
        t.vertex_color = .{ 0.0, 1.0, 0.0, 1.0 };
        return .{
            .point_sphere_shader_parameters = p,
            .line_cylinder_shader_parameters = l,
            .tri_flat_shader_parameters = t,
        };
    }

    pub fn deinit(sd: *SelectionData) void {
        sd.sel_ctx.deinit();
        sd.point_sphere_shader_parameters.deinit();
        sd.line_cylinder_shader_parameters.deinit();
        sd.tri_flat_shader_parameters.deinit();
    }

    fn hasSelectedCellSet(sd: *const SelectionData) bool {
        return switch (sd.selecting_cell_type) {
            .vertex => sd.selected_vertex_set != null,
            .edge => sd.selected_edge_set != null,
            .face => sd.selected_face_set != null,
            else => unreachable,
        };
    }
};

const SelectionMode = enum {
    single,
    within_sphere,
};

const SelectionAction = enum {
    add,
    remove,
};

app_ctx: *AppContext = undefined,
module: Module = .{
    .name = "Surface Mesh Selection",
    .supported_models = .{ .surface_mesh = true },
    .vtable = &.{
        .surfaceMeshCreated = surfaceMeshCreated,
        .surfaceMeshDestroyed = surfaceMeshDestroyed,
        .surfaceMeshConnectivityUpdated = surfaceMeshConnectivityUpdated,
        .surfaceMeshStdDataChanged = surfaceMeshStdDataChanged,
        .selectedModelChanged = selectedModelChanged,
        .draw = draw,
        .sdlEvent = sdlEvent,
        .rightPanel = rightPanel,
    },
},
surface_meshes_data: std.AutoHashMapUnmanaged(*SurfaceMesh, *SelectionData) = .empty,

selecting: bool = false,
hovered_cell: ?HoveredCell = null,
hovered_cell_ibo: IBO = undefined,

/// Modules are default-constructed in AppContext init function, and then initialized in AppContext wireUp function.
pub fn init(sms: *SurfaceMeshSelection, app_ctx: *AppContext) !void {
    sms.app_ctx = app_ctx;
    try app_ctx.surface_mesh_store.addListener(&sms.module);
    sms.hovered_cell_ibo = .init();
}

pub fn deinit(sms: *SurfaceMeshSelection) void {
    var smdata_it = sms.surface_meshes_data.valueIterator();
    while (smdata_it.next()) |sd_ptr| {
        const sd = sd_ptr.*;
        sd.deinit();
        sms.app_ctx.allocator.destroy(sd);
    }
    sms.surface_meshes_data.deinit(sms.app_ctx.allocator);
    sms.hovered_cell_ibo.deinit();
    sms.app_ctx.surface_mesh_store.removeListener(&sms.module);
}

fn resetHoverState(sms: *SurfaceMeshSelection) void {
    sms.selecting = false;
    sms.hovered_cell = null;
    sms.hovered_cell_ibo.fillFromIndexSlice(&.{}, &.{});
}

fn updateHoveredCell(sms: *SurfaceMeshSelection, sm: *SurfaceMesh, sd: *const SelectionData, mouse_x: f32, mouse_y: f32) void {
    const info = sms.app_ctx.surface_mesh_store.surfaceMeshInfo(sm);
    if (!info.bvh.initialized) {
        sms.hovered_cell = null;
        sms.hovered_cell_ibo.fillFromIndexSlice(&.{}, &.{});
        return;
    }

    const ray = sms.app_ctx.view.viewToWorldRay(mouse_x, mouse_y);
    sms.hovered_cell = switch (sd.selection_mode) {
        .within_sphere => if (info.bvh.intersectedVertex(ray)) |v| .{ .vertex = v } else null, // within sphere selection is always centered on a vertex
        .single => switch (sd.selecting_cell_type) {
            .vertex => if (info.bvh.intersectedVertex(ray)) |v| .{ .vertex = v } else null,
            .edge => if (info.bvh.intersectedEdge(ray)) |e| .{ .edge = e } else null,
            .face => if (info.bvh.intersectedTriangle(ray)) |f| .{ .face = f } else null,
            else => unreachable,
        },
    };

    if (sms.hovered_cell) |hovered| {
        const fill_result = switch (hovered) {
            .vertex => |v| sms.hovered_cell_ibo.fillFromSurfaceMeshCellSlice(sm, &[_]SurfaceMesh.Vertex{v}, sms.app_ctx.allocator),
            .edge => |e| sms.hovered_cell_ibo.fillFromSurfaceMeshCellSlice(sm, &[_]SurfaceMesh.Edge{e}, sms.app_ctx.allocator),
            .face => |f| sms.hovered_cell_ibo.fillFromSurfaceMeshCellSlice(sm, &[_]SurfaceMesh.Face{f}, sms.app_ctx.allocator),
        };
        fill_result catch |err| {
            zgp_log.err("Failed to fill selection hover cell IBO: {}", .{err});
            sms.hovered_cell = null;
            sms.hovered_cell_ibo.fillFromIndexSlice(&.{}, &.{});
        };
    } else {
        sms.hovered_cell_ibo.fillFromIndexSlice(&.{}, &.{});
    }
}

fn applySelectionAtHoveredCell(sms: *SurfaceMeshSelection, sm: *SurfaceMesh, sd: *SelectionData) void {
    const hovered = sms.hovered_cell orelse return;
    const sm_store = &sms.app_ctx.surface_mesh_store;

    const mod_state = c.SDL_GetModState();
    const action: SelectionAction = if (mod_state & c.SDL_KMOD_SHIFT != 0) .remove else .add;

    switch (sd.selection_mode) {
        .single => {
            switch (hovered) {
                .vertex => |v| {
                    const vertex_set = sd.selected_vertex_set orelse return;
                    switch (action) {
                        .add => vertex_set.add(v) catch |err| {
                            zgp_log.err("Failed to add vertex to vertex_set: {}", .{err});
                            return;
                        },
                        .remove => vertex_set.remove(v),
                    }
                    sm_store.surfaceMeshCellSetUpdated(sm, .vertex, vertex_set);
                },
                .edge => |e| {
                    const edge_set = sd.selected_edge_set orelse return;
                    switch (action) {
                        .add => edge_set.add(e) catch |err| {
                            zgp_log.err("Failed to add edge to edge_set: {}", .{err});
                            return;
                        },
                        .remove => edge_set.remove(e),
                    }
                    sm_store.surfaceMeshCellSetUpdated(sm, .edge, edge_set);
                },
                .face => |f| {
                    const face_set = sd.selected_face_set orelse return;
                    switch (action) {
                        .add => face_set.add(f) catch |err| {
                            zgp_log.err("Failed to add face to face_set: {}", .{err});
                            return;
                        },
                        .remove => face_set.remove(f),
                    }
                    sm_store.surfaceMeshCellSetUpdated(sm, .face, face_set);
                },
            }
        },
        .within_sphere => {
            const v = switch (hovered) {
                .vertex => |vertex| vertex,
                else => return,
            };
            const vertex_position = sm_store.surfaceMeshInfo(sm).std_datas.vertex_position orelse return;
            if (!sd.sel_ctx.initialized) {
                sd.sel_ctx.init(sm, vertex_position) catch |err| {
                    zgp_log.err("Failed to initialize selection context: {}", .{err});
                    return;
                };
            } else {
                sd.sel_ctx.vertex_position = vertex_position;
            }
            sd.sel_ctx.cellsWithinSphereAroundVertex(v, sd.selection_radius) catch |err| {
                zgp_log.err("Failed to select cells within sphere: {}", .{err});
                return;
            };
            switch (sd.selecting_cell_type) {
                .vertex => {
                    const vertex_set = sd.selected_vertex_set orelse return;
                    switch (action) {
                        .add => for (sd.sel_ctx.vertex_buffer.items) |cell_in_sphere| {
                            vertex_set.add(cell_in_sphere) catch |err| {
                                zgp_log.err("Failed to add vertex to vertex_set: {}", .{err});
                                break;
                            };
                        },
                        .remove => for (sd.sel_ctx.vertex_buffer.items) |cell_in_sphere| {
                            vertex_set.remove(cell_in_sphere);
                        },
                    }
                    sm_store.surfaceMeshCellSetUpdated(sm, .vertex, vertex_set);
                },
                .edge => {
                    const edge_set = sd.selected_edge_set orelse return;
                    switch (action) {
                        .add => for (sd.sel_ctx.edge_buffer.items) |cell_in_sphere| {
                            edge_set.add(cell_in_sphere) catch |err| {
                                zgp_log.err("Failed to add edge to edge_set: {}", .{err});
                                break;
                            };
                        },
                        .remove => for (sd.sel_ctx.edge_buffer.items) |cell_in_sphere| {
                            edge_set.remove(cell_in_sphere);
                        },
                    }
                    sm_store.surfaceMeshCellSetUpdated(sm, .edge, edge_set);
                },
                .face => {
                    const face_set = sd.selected_face_set orelse return;
                    switch (action) {
                        .add => for (sd.sel_ctx.face_buffer.items) |cell_in_sphere| {
                            face_set.add(cell_in_sphere) catch |err| {
                                zgp_log.err("Failed to add face to face_set: {}", .{err});
                                break;
                            };
                        },
                        .remove => for (sd.sel_ctx.face_buffer.items) |cell_in_sphere| {
                            face_set.remove(cell_in_sphere);
                        },
                    }
                    sm_store.surfaceMeshCellSetUpdated(sm, .face, face_set);
                },
                else => unreachable,
            }
        },
    }

    sms.app_ctx.view.requestRedraw();
}

/// Part of the Module interface.
/// Create and store a SelectionData for the created SurfaceMesh.
pub fn surfaceMeshCreated(m: *Module, surface_mesh: *SurfaceMesh) void {
    const sms: *SurfaceMeshSelection = @alignCast(@fieldParentPtr("module", m));
    const sd = sms.app_ctx.allocator.create(SelectionData) catch |err| {
        zgp_log.err("Failed to allocate SelectionData for new SurfaceMesh: {}", .{err});
        return;
    };
    sd.* = SelectionData.init();
    sms.surface_meshes_data.put(sms.app_ctx.allocator, surface_mesh, sd) catch |err| {
        sd.deinit();
        sms.app_ctx.allocator.destroy(sd);
        zgp_log.err("Failed to store SelectionData for new SurfaceMesh: {}", .{err});
        return;
    };
}

/// Part of the Module interface.
/// Remove the SelectionData associated to the destroyed SurfaceMesh.
pub fn surfaceMeshDestroyed(m: *Module, surface_mesh: *SurfaceMesh) void {
    const sms: *SurfaceMeshSelection = @alignCast(@fieldParentPtr("module", m));
    if (sms.app_ctx.selected_model.modelType() != .surface_mesh or
        sms.app_ctx.selected_model.surface_mesh == surface_mesh)
    {
        sms.resetHoverState();
    }
    if (sms.surface_meshes_data.fetchRemove(surface_mesh)) |kv| {
        kv.value.deinit();
        sms.app_ctx.allocator.destroy(kv.value);
    }
}

/// Part of the Module interface.
/// Clear hover state and reset cached selection context when topology changes.
pub fn surfaceMeshConnectivityUpdated(m: *Module, surface_mesh: *SurfaceMesh) void {
    const sms: *SurfaceMeshSelection = @alignCast(@fieldParentPtr("module", m));
    if (sms.surface_meshes_data.get(surface_mesh)) |sd| {
        sd.sel_ctx.deinit();
    }
    if (sms.app_ctx.selected_model.modelType() == .surface_mesh and
        sms.app_ctx.selected_model.surface_mesh == surface_mesh)
    {
        sms.resetHoverState();
    }
}

/// Part of the Module interface.
/// Update the SurfaceMeshRendererParameters when a standard data of the SurfaceMesh changes.
pub fn surfaceMeshStdDataChanged(
    m: *Module,
    surface_mesh: *SurfaceMesh,
    std_data: SurfaceMeshStdData,
) void {
    const sms: *SurfaceMeshSelection = @alignCast(@fieldParentPtr("module", m));
    const sd = sms.surface_meshes_data.get(surface_mesh) orelse return;
    switch (std_data) {
        .vertex_position => |maybe_vertex_position| {
            if (maybe_vertex_position) |vertex_position| {
                const position_vbo: VBO = sms.app_ctx.surface_mesh_store.dataVBO(vertex_position.gen());
                sd.point_sphere_shader_parameters.setVertexAttribArray(.position, position_vbo, 0, 0);
                sd.line_cylinder_shader_parameters.setVertexAttribArray(.position, position_vbo, 0, 0);
                sd.tri_flat_shader_parameters.setVertexAttribArray(.position, position_vbo, 0, 0);
                if (sd.sel_ctx.initialized) {
                    sd.sel_ctx.vertex_position = vertex_position;
                }
            } else {
                sd.point_sphere_shader_parameters.unsetVertexAttribArray(.position);
                sd.line_cylinder_shader_parameters.unsetVertexAttribArray(.position);
                sd.tri_flat_shader_parameters.unsetVertexAttribArray(.position);
                sd.sel_ctx.deinit();
            }
        },
        else => return, // Ignore other standard data changes
    }
}

/// Part of the Module interface.
pub fn selectedModelChanged(m: *Module) void {
    const sms: *SurfaceMeshSelection = @alignCast(@fieldParentPtr("module", m));
    sms.resetHoverState();
}

/// Part of the Module interface.
/// Render the selected cells of the currently selected SurfaceMesh & CellSet.
pub fn draw(m: *Module, view_matrix: Mat4f, projection_matrix: Mat4f) void {
    const sms: *SurfaceMeshSelection = @alignCast(@fieldParentPtr("module", m));
    const sm_store = &sms.app_ctx.surface_mesh_store;

    // only draw selection for the currently selected SurfaceMesh & CellSet
    if (sms.app_ctx.selected_model.modelType() != .surface_mesh) return;
    const sm = sms.app_ctx.selected_model.surface_mesh;
    const sd = sms.surface_meshes_data.get(sm) orelse return;

    if (!sd.hasSelectedCellSet()) return;
    const vertex_position = sm_store.surfaceMeshInfo(sm).std_datas.vertex_position orelse return;
    sm_store.syncDataVBO(.vertex, Vec3f, vertex_position);

    switch (sd.selecting_cell_type) {
        .vertex => {
            sd.point_sphere_shader_parameters.model_view_matrix = @bitCast(view_matrix);
            sd.point_sphere_shader_parameters.projection_matrix = @bitCast(projection_matrix);
            sd.point_sphere_shader_parameters.draw(sm_store.cellSetIBO(.vertex, sd.selected_vertex_set.?));
        },
        .edge => {
            sd.line_cylinder_shader_parameters.model_view_matrix = @bitCast(view_matrix);
            sd.line_cylinder_shader_parameters.projection_matrix = @bitCast(projection_matrix);
            sd.line_cylinder_shader_parameters.draw(sm_store.cellSetIBO(.edge, sd.selected_edge_set.?));
        },
        .face => {
            gl.Enable(gl.POLYGON_OFFSET_FILL);
            gl.PolygonOffset(1.0, 0.0);
            sd.tri_flat_shader_parameters.model_view_matrix = @bitCast(view_matrix);
            sd.tri_flat_shader_parameters.projection_matrix = @bitCast(projection_matrix);
            sd.tri_flat_shader_parameters.draw(sm_store.cellSetIBO(.face, sd.selected_face_set.?));
            gl.Disable(gl.POLYGON_OFFSET_FILL);
        },
        else => unreachable,
    }

    // draw currently hovered cell
    if (sms.selecting and sms.hovered_cell_ibo.nb_indices > 0) {
        if (sms.hovered_cell) |hovered| {
            const mod_state = c.SDL_GetModState();
            const action: SelectionAction = if (mod_state & c.SDL_KMOD_SHIFT != 0) .remove else .add;
            switch (hovered) {
                .vertex => {
                    const sphere_radius_backup = sd.point_sphere_shader_parameters.sphere_radius;
                    switch (sd.selection_mode) {
                        .single => sd.point_sphere_shader_parameters.sphere_radius *= 1.1,
                        .within_sphere => sd.point_sphere_shader_parameters.sphere_radius = sd.selection_radius,
                    }
                    const sphere_color_backup = sd.point_sphere_shader_parameters.sphere_color;
                    const sphere_color_basis = switch (sd.selecting_cell_type) {
                        .vertex => sd.point_sphere_shader_parameters.sphere_color,
                        .edge => sd.line_cylinder_shader_parameters.cylinder_color,
                        .face => sd.tri_flat_shader_parameters.vertex_color,
                        else => unreachable,
                    };
                    const sphere_color: Vec4f = switch (action) {
                        .add => .{ sphere_color_basis[0], sphere_color_basis[1], sphere_color_basis[2], 0.5 },
                        .remove => blk: {
                            const opposite_color = color.perceptualOppositeRGB(.{ sphere_color_basis[0], sphere_color_basis[1], sphere_color_basis[2] });
                            break :blk .{ opposite_color[0], opposite_color[1], opposite_color[2], 0.8 };
                        },
                    };
                    sd.point_sphere_shader_parameters.sphere_color = sphere_color;
                    sd.point_sphere_shader_parameters.model_view_matrix = @bitCast(view_matrix);
                    sd.point_sphere_shader_parameters.projection_matrix = @bitCast(projection_matrix);
                    gl.Enable(gl.BLEND);
                    gl.BlendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA);
                    sd.point_sphere_shader_parameters.draw(sms.hovered_cell_ibo);
                    gl.Disable(gl.BLEND);
                    sd.point_sphere_shader_parameters.sphere_radius = sphere_radius_backup;
                    sd.point_sphere_shader_parameters.sphere_color = sphere_color_backup;
                },
                .edge => {
                    const cylinder_radius_backup = sd.line_cylinder_shader_parameters.cylinder_radius;
                    sd.line_cylinder_shader_parameters.cylinder_radius *= 1.1;
                    const cylinder_color_backup = sd.line_cylinder_shader_parameters.cylinder_color;
                    const cylinder_color: Vec4f = switch (action) {
                        .add => .{ cylinder_color_backup[0], cylinder_color_backup[1], cylinder_color_backup[2], 0.5 },
                        .remove => blk: {
                            const opposite_color = color.perceptualOppositeRGB(.{ cylinder_color_backup[0], cylinder_color_backup[1], cylinder_color_backup[2] });
                            break :blk .{ opposite_color[0], opposite_color[1], opposite_color[2], 0.8 };
                        },
                    };
                    sd.line_cylinder_shader_parameters.cylinder_color = cylinder_color;
                    sd.line_cylinder_shader_parameters.model_view_matrix = @bitCast(view_matrix);
                    sd.line_cylinder_shader_parameters.projection_matrix = @bitCast(projection_matrix);
                    gl.Enable(gl.BLEND);
                    gl.BlendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA);
                    sd.line_cylinder_shader_parameters.draw(sms.hovered_cell_ibo);
                    gl.Disable(gl.BLEND);
                    sd.line_cylinder_shader_parameters.cylinder_radius = cylinder_radius_backup;
                    sd.line_cylinder_shader_parameters.cylinder_color = cylinder_color_backup;
                },
                .face => {
                    const vertex_color_backup = sd.tri_flat_shader_parameters.vertex_color;
                    const vertex_color: Vec4f = switch (action) {
                        .add => vec.mulScalar(vertex_color_backup, 0.75),
                        .remove => blk: {
                            const opposite_color = color.perceptualOppositeRGB(.{ vertex_color_backup[0], vertex_color_backup[1], vertex_color_backup[2] });
                            break :blk .{ opposite_color[0], opposite_color[1], opposite_color[2], 0.75 };
                        },
                    };
                    sd.tri_flat_shader_parameters.vertex_color = vertex_color;
                    sd.tri_flat_shader_parameters.model_view_matrix = @bitCast(view_matrix);
                    sd.tri_flat_shader_parameters.projection_matrix = @bitCast(projection_matrix);
                    gl.Enable(gl.POLYGON_OFFSET_FILL);
                    gl.PolygonOffset(0.5, 0.0);
                    sd.tri_flat_shader_parameters.draw(sms.hovered_cell_ibo);
                    gl.Disable(gl.POLYGON_OFFSET_FILL);
                    sd.tri_flat_shader_parameters.vertex_color = vertex_color_backup;
                },
            }
        }
    }
}

/// Part of the Module interface.
/// Manage SDL events.
pub fn sdlEvent(m: *Module, event: *const c.SDL_Event) bool {
    const sms: *SurfaceMeshSelection = @alignCast(@fieldParentPtr("module", m));
    const view = &sms.app_ctx.view;

    assert(sms.app_ctx.selected_model.modelType() == .surface_mesh);
    const sm = sms.app_ctx.selected_model.surface_mesh;
    const sd = sms.surface_meshes_data.get(sm) orelse return false;

    if (!sd.hasSelectedCellSet()) {
        if (sms.selecting) {
            sms.resetHoverState();
            view.requestRedraw();
        }
        return false;
    }

    return switch (event.type) {
        c.SDL_EVENT_KEY_DOWN => blk: {
            switch (event.key.key) {
                c.SDLK_S => {
                    if (!sms.selecting) {
                        sms.selecting = true;
                        var mx: f32 = 0.0;
                        var my: f32 = 0.0;
                        _ = c.SDL_GetMouseState(&mx, &my);
                        sms.updateHoveredCell(sm, sd, mx, my);
                        view.requestRedraw();
                    }
                    break :blk true;
                },
                c.SDLK_LSHIFT, c.SDLK_RSHIFT => {
                    if (sms.selecting) {
                        view.requestRedraw(); // shift toggles between add and remove
                    }
                },
                else => {},
            }
            break :blk false;
        },
        c.SDL_EVENT_KEY_UP => blk: {
            switch (event.key.key) {
                c.SDLK_S => {
                    if (sms.selecting) {
                        sms.resetHoverState();
                        view.requestRedraw();
                    }
                    break :blk true;
                },
                c.SDLK_LSHIFT, c.SDLK_RSHIFT => {
                    if (sms.selecting) {
                        view.requestRedraw(); // shift toggles between add and remove
                    }
                },
                else => {},
            }
            break :blk false;
        },
        c.SDL_EVENT_MOUSE_MOTION => blk: {
            if (!sms.selecting) break :blk false;
            const prev_hovered = sms.hovered_cell;
            sms.updateHoveredCell(sm, sd, event.motion.x, event.motion.y);
            if ((event.motion.state & c.SDL_BUTTON_LMASK) != 0) {
                if (sms.hovered_cell) |curr| {
                    const changed = if (prev_hovered) |prev| !prev.eql(curr) else true;
                    if (changed) {
                        sms.applySelectionAtHoveredCell(sm, sd);
                    }
                }
            }
            view.requestRedraw();
            break :blk true;
        },
        c.SDL_EVENT_MOUSE_BUTTON_DOWN => blk: {
            if (!sms.selecting or event.button.button != c.SDL_BUTTON_LEFT) break :blk false;
            if (sms.hovered_cell != null) {
                sms.applySelectionAtHoveredCell(sm, sd);
            }
            break :blk true;
        },
        c.SDL_EVENT_MOUSE_WHEEL => blk: {
            if (!sms.selecting or sd.selection_mode != .within_sphere) break :blk false;
            sd.selection_radius = std.math.clamp(
                sd.selection_radius * std.math.pow(f32, 1.1, event.wheel.y),
                min_selection_radius,
                max_selection_radius,
            );
            view.requestRedraw();
            break :blk true;
        },
        else => false,
    };
}

/// Part of the Module interface.
/// Show a UI panel to control the selected cells of the selected SurfaceMesh.
pub fn rightPanel(m: *Module) void {
    const sms: *SurfaceMeshSelection = @alignCast(@fieldParentPtr("module", m));
    const sm_store = &sms.app_ctx.surface_mesh_store;

    assert(sms.app_ctx.selected_model.modelType() == .surface_mesh);
    const sm = sms.app_ctx.selected_model.surface_mesh;
    const info = sm_store.surfaceMeshInfo(sm);
    const sd = sms.surface_meshes_data.get(sm) orelse return;

    const UiData = struct {
        var cell_set_name_buf: [32]u8 = @splat(0);
    };

    const style = c.ImGui_GetStyle();

    c.ImGui_PushItemWidth(c.ImGui_GetWindowWidth() - style.*.ItemSpacing.x * 2);
    defer c.ImGui_PopItemWidth();

    if (!info.bvh.initialized) {
        c.ImGui_TextWrapped("A BVH must exist on the SurfaceMesh to select cells");
    } else {
        c.ImGui_TextWrapped(
            \\ Hold:
            \\ - 'S' + click/drag to select cells
            \\ - 'Shift+S' + click/drag to deselect cells
            \\ - 'S' + scroll to adjust sphere radius
        );
    }

    c.ImGui_SeparatorText("Cell type");
    c.ImGui_NewLine();
    inline for ([_]SurfaceMesh.CellType{ .vertex, .edge, .face }) |cell_type| {
        c.ImGui_SameLine();
        if (c.ImGui_RadioButton(@tagName(cell_type), sd.selecting_cell_type == cell_type)) {
            sd.selecting_cell_type = cell_type;
            if (sms.selecting) {
                sms.resetHoverState();
            }
            const cell_sets = sm.cellSetContainerPtr(cell_type);
            // if the selected CellSet of the new cell type is null, select the first CellSet of that type if it exists
            switch (cell_type) {
                .vertex => if (sd.selected_vertex_set == null and cell_sets.count() > 0) {
                    var it = cell_sets.valueIterator();
                    sd.selected_vertex_set = it.next().?;
                },
                .edge => if (sd.selected_edge_set == null and cell_sets.count() > 0) {
                    var it = cell_sets.valueIterator();
                    sd.selected_edge_set = it.next().?;
                },
                .face => if (sd.selected_face_set == null and cell_sets.count() > 0) {
                    var it = cell_sets.valueIterator();
                    sd.selected_face_set = it.next().?;
                },
                else => unreachable,
            }
            sms.app_ctx.view.requestRedraw();
        }
    }

    c.ImGui_SeparatorText("Selection mode");
    if (c.ImGui_RadioButton("Single", sd.selection_mode == .single)) {
        sd.selection_mode = .single;
        if (sms.selecting) {
            sms.resetHoverState();
            sms.app_ctx.view.requestRedraw();
        }
    }
    c.ImGui_SameLine();
    if (c.ImGui_RadioButton("Within Sphere", sd.selection_mode == .within_sphere)) {
        sd.selection_mode = .within_sphere;
        if (sms.selecting) {
            sms.resetHoverState();
            sms.app_ctx.view.requestRedraw();
        }
    }

    c.ImGui_SeparatorText("Cell set");
    {
        c.ImGui_Text("Cell set creation");
        {
            c.ImGui_PushItemWidth(c.ImGui_GetContentRegionAvail().x / 2.0 - style.*.ItemSpacing.x * 2);
            defer c.ImGui_PopItemWidth();
            _ = c.ImGui_InputText("##Name", &UiData.cell_set_name_buf, UiData.cell_set_name_buf.len, c.ImGuiInputTextFlags_CharsNoBlank);
        }
        const cell_set_name = std.mem.sliceTo(&UiData.cell_set_name_buf, 0);
        const disabled = cell_set_name.len == 0;
        if (disabled) {
            c.ImGui_BeginDisabled(true);
        }
        c.ImGui_SameLine();
        if (c.ImGui_ButtonEx("Create", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            inline for ([_]SurfaceMesh.CellType{ .vertex, .edge, .face }) |cell_type| {
                if (cell_type == sd.selecting_cell_type) {
                    const cell_set = sm.addCellSet(cell_type, cell_set_name) catch |err| {
                        zgp_log.err("Error adding cell set: {}", .{err});
                        return;
                    };
                    switch (cell_type) {
                        .vertex => sd.selected_vertex_set = cell_set,
                        .edge => sd.selected_edge_set = cell_set,
                        .face => sd.selected_face_set = cell_set,
                        else => unreachable,
                    }
                }
            }
            UiData.cell_set_name_buf = @splat(0);
            sms.app_ctx.view.requestRedraw();
        }
        if (disabled) {
            imgui_utils.tooltip("Requires a cell set name");
            c.ImGui_EndDisabled();
        }

        c.ImGui_Separator();

        c.ImGui_Text("Cell set selection");
        c.ImGui_PushID("cell set");
        inline for ([_]SurfaceMesh.CellType{ .vertex, .edge, .face }) |cell_type| {
            if (cell_type == sd.selecting_cell_type) {
                switch (imgui_utils.surfaceMeshCellSetComboBox(sm, cell_type, switch (cell_type) {
                    .vertex => sd.selected_vertex_set,
                    .edge => sd.selected_edge_set,
                    .face => sd.selected_face_set,
                    else => unreachable,
                })) {
                    .unchanged => {},
                    .cleared => {
                        switch (cell_type) {
                            .vertex => sd.selected_vertex_set = null,
                            .edge => sd.selected_edge_set = null,
                            .face => sd.selected_face_set = null,
                            else => unreachable,
                        }
                        if (sms.selecting) {
                            sms.resetHoverState();
                        }
                        sms.app_ctx.view.requestRedraw();
                    },
                    .changed => |cell_set| {
                        switch (cell_type) {
                            .vertex => sd.selected_vertex_set = cell_set,
                            .edge => sd.selected_edge_set = cell_set,
                            .face => sd.selected_face_set = cell_set,
                            else => unreachable,
                        }
                        sms.app_ctx.view.requestRedraw();
                    },
                }
            }
        }
        c.ImGui_PopID();
    }

    switch (sd.selecting_cell_type) {
        .vertex => {
            if (sd.selected_vertex_set) |vertex_set| {
                var buf: [64]u8 = undefined;
                const text = std.fmt.bufPrintSentinel(&buf, "#selected: {d}", .{vertex_set.cells.items.len}, 0) catch "";
                c.ImGui_Text(text);
                c.ImGui_SameLine();
                const disabled = vertex_set.cells.items.len == 0;
                if (disabled) {
                    c.ImGui_BeginDisabled(true);
                }
                if (c.ImGui_Button(if (!disabled) "Clear selection" else "No selection to clear")) {
                    vertex_set.clear();
                    sm_store.surfaceMeshCellSetUpdated(sm, .vertex, vertex_set);
                    sms.app_ctx.view.requestRedraw();
                }
                if (disabled) {
                    c.ImGui_EndDisabled();
                }
            } else {
                c.ImGui_Text("No cell set selected");
            }
        },
        .edge => {
            if (sd.selected_edge_set) |edge_set| {
                var buf: [64]u8 = undefined;
                const text = std.fmt.bufPrintSentinel(&buf, "#selected: {d}", .{edge_set.cells.items.len}, 0) catch "";
                c.ImGui_Text(text);
                c.ImGui_SameLine();
                const disabled = edge_set.cells.items.len == 0;
                if (disabled) {
                    c.ImGui_BeginDisabled(true);
                }
                if (c.ImGui_Button(if (!disabled) "Clear selection" else "No selection to clear")) {
                    edge_set.clear();
                    sm_store.surfaceMeshCellSetUpdated(sm, .edge, edge_set);
                    sms.app_ctx.view.requestRedraw();
                }
                if (disabled) {
                    c.ImGui_EndDisabled();
                }
            } else {
                c.ImGui_Text("No cell set selected");
            }
        },
        .face => {
            if (sd.selected_face_set) |face_set| {
                var buf: [64]u8 = undefined;
                const text = std.fmt.bufPrintSentinel(&buf, "#selected: {d}", .{face_set.cells.items.len}, 0) catch "";
                c.ImGui_Text(text);
                c.ImGui_SameLine();
                const disabled = face_set.cells.items.len == 0;
                if (disabled) {
                    c.ImGui_BeginDisabled(true);
                }
                if (c.ImGui_Button(if (!disabled) "Clear selection" else "No selection to clear")) {
                    face_set.clear();
                    sm_store.surfaceMeshCellSetUpdated(sm, .face, face_set);
                    sms.app_ctx.view.requestRedraw();
                }
                if (disabled) {
                    c.ImGui_EndDisabled();
                }
            } else {
                c.ImGui_Text("No cell set selected");
            }
        },
        else => unreachable,
    }

    c.ImGui_SeparatorText("Display");

    switch (sd.selecting_cell_type) {
        .vertex => {
            c.ImGui_Text("Size");
            c.ImGui_PushID("DrawSelectedVerticesSize");
            if (c.ImGui_SliderFloatEx("", &sd.point_sphere_shader_parameters.sphere_radius, 0.0001, 0.1, "%.4f", c.ImGuiSliderFlags_Logarithmic)) {
                sms.app_ctx.view.requestRedraw();
            }
            c.ImGui_PopID();
            if (c.ImGui_ColorEdit3("Color##SelectedVerticesColorEdit", &sd.point_sphere_shader_parameters.sphere_color, c.ImGuiColorEditFlags_NoInputs)) {
                sms.app_ctx.view.requestRedraw();
            }
        },
        .edge => {
            c.ImGui_Text("Size");
            c.ImGui_PushID("DrawSelectedEdgesSize");
            if (c.ImGui_SliderFloatEx("", &sd.line_cylinder_shader_parameters.cylinder_radius, 0.0001, 0.1, "%.4f", c.ImGuiSliderFlags_Logarithmic)) {
                sms.app_ctx.view.requestRedraw();
            }
            c.ImGui_PopID();
            if (c.ImGui_ColorEdit3("Color##SelectedEdgesColorEdit", &sd.line_cylinder_shader_parameters.cylinder_color, c.ImGuiColorEditFlags_NoInputs)) {
                sms.app_ctx.view.requestRedraw();
            }
        },
        .face => {
            if (c.ImGui_ColorEdit4("Global color##SelectedFacesColorEdit", &sd.tri_flat_shader_parameters.vertex_color, c.ImGuiColorEditFlags_NoInputs)) {
                sms.app_ctx.view.requestRedraw();
            }
        },
        else => unreachable,
    }
}
