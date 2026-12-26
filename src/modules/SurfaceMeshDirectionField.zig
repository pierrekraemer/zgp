const SurfaceMeshDirectionField = @This();

const std = @import("std");
const assert = std.debug.assert;
const gl = @import("gl");

const imgui_utils = @import("../ui/imgui.zig");
const zgp_log = std.log.scoped(.zgp);

const c = @import("c");

const AppContext = @import("../AppContext.zig");
const Module = @import("Module.zig");
const SurfaceMesh = @import("../models/surface/SurfaceMesh.zig");
const SurfaceMeshStore = @import("../models/SurfaceMeshStore.zig");
const SurfaceMeshStdData = SurfaceMeshStore.SurfaceMeshStdData;
const DataGen = @import("../utils/data.zig").DataGen;

const PointSphere = @import("../rendering/shaders/point_sphere/PointSphere.zig");
const PointVector = @import("../rendering/shaders/point_vector/PointVector.zig");
const VBO = @import("../rendering/VBO.zig");
const IBO = @import("../rendering/IBO.zig");

const vec = @import("../geometry/vec.zig");
const Vec3f = vec.Vec3f;
const Vec4f = vec.Vec4f;
const mat = @import("../geometry/mat.zig");
const Mat4f = mat.Mat4f;
const bvh = @import("../geometry/bvh.zig");

const color = @import("../utils/color.zig");

const direction_field = @import("../models/surface/direction_field.zig");
const intrinsic_triangulation = @import("../models/surface/intrinsic_triangulation.zig");
const gradient = @import("../models/surface/gradient.zig");
const filtering = @import("../models/surface/filtering.zig");

const DirectionFieldData = struct {
    app_ctx: *AppContext,
    surface_mesh: *SurfaceMesh,

    vertex_scalar_field: ?SurfaceMesh.VertexData(f32) = null,
    vertex_direction_field: ?SurfaceMesh.VertexData(Vec3f) = null,

    anchors: std.AutoArrayHashMapUnmanaged(SurfaceMesh.Vertex, f64) = .empty,
    vertex_angle_field: ?SurfaceMesh.VertexData(f32) = null,
    operator: direction_field.SmoothDirectionFieldContext.Operator = .laplacian,
    auto_update: bool = false,

    show_anchors: bool = true,
    anchor_size: f32 = 0.0025,
    wheel_angle_step_deg: f32 = 5.0,

    anchor_sphere_params: PointSphere.Parameters,
    anchor_vector_params: PointVector.Parameters,
    hover_sphere_params: PointSphere.Parameters,
    anchor_positions_vbo: VBO,
    anchor_vectors_vbo: VBO,
    anchor_ibo: IBO,
    anchor_buffers_dirty: bool = true,

    sdf_ctx: ?direction_field.SmoothDirectionFieldContext = null,
    // maybe there will be other direction field computation contexts in the future

    it_ctx: ?intrinsic_triangulation.ITContext = null,

    fn applyAnchorSize(dfd: *DirectionFieldData) void {
        dfd.anchor_sphere_params.sphere_radius = dfd.anchor_size;
        dfd.hover_sphere_params.sphere_radius = dfd.anchor_size;
        dfd.anchor_vector_params.cone_radius = dfd.anchor_size * 0.5;
        dfd.anchor_vector_params.vector_scale = dfd.anchor_size * 6.0;
    }

    fn init(app_ctx: *AppContext, surface_mesh: *SurfaceMesh) DirectionFieldData {
        var anchor_sphere_params = PointSphere.Parameters.init();
        anchor_sphere_params.sphere_color = .{ 1.0, 0.55, 0.0, 1.0 };

        var anchor_vector_params = PointVector.Parameters.init();
        anchor_vector_params.vector_color = .{ 1.0, 0.55, 0.0, 1.0 };

        var hover_sphere_params = PointSphere.Parameters.init();
        hover_sphere_params.sphere_color = .{ 1.0, 0.55, 0.0, 0.5 };

        const anchor_positions_vbo: VBO = .init();
        const anchor_vectors_vbo: VBO = .init();
        var anchor_ibo: IBO = .init();
        anchor_ibo.primitive = .points;

        anchor_sphere_params.setVertexAttribArray(.position, anchor_positions_vbo, 0, 0);
        anchor_vector_params.setVertexAttribArray(.position, anchor_positions_vbo, 0, 0);
        anchor_vector_params.setVertexAttribArray(.vector, anchor_vectors_vbo, 0, 0);

        const info = app_ctx.surface_mesh_store.surfaceMeshInfo(surface_mesh);
        if (info.std_datas.vertex_position) |vertex_position| {
            const position_vbo = app_ctx.surface_mesh_store.dataVBO(vertex_position.gen());
            hover_sphere_params.setVertexAttribArray(.position, position_vbo, 0, 0);
        }

        var dfd: DirectionFieldData = .{
            .app_ctx = app_ctx,
            .surface_mesh = surface_mesh,
            .anchor_sphere_params = anchor_sphere_params,
            .anchor_vector_params = anchor_vector_params,
            .hover_sphere_params = hover_sphere_params,
            .anchor_positions_vbo = anchor_positions_vbo,
            .anchor_vectors_vbo = anchor_vectors_vbo,
            .anchor_ibo = anchor_ibo,
        };
        dfd.applyAnchorSize();
        return dfd;
    }

    fn initSmoothDirectionFieldContext(
        dfd: *DirectionFieldData,
        edge_length: SurfaceMesh.EdgeData(f32),
        corner_angle: SurfaceMesh.CornerData(f32),
    ) !void {
        assert(dfd.sdf_ctx == null);
        assert(dfd.it_ctx == null);

        dfd.it_ctx = try .init(
            dfd.app_ctx.allocator,
            dfd.app_ctx.rng.random(),
            dfd.surface_mesh,
            edge_length,
            corner_angle,
        );
        errdefer {
            dfd.it_ctx.?.deinit();
            dfd.it_ctx = null;
        }
        try dfd.it_ctx.?.flipToDelaunay();
        dfd.sdf_ctx = try .init(
            dfd.app_ctx.allocator,
            &dfd.it_ctx.?,
            dfd.operator,
        );
        dfd.syncAllAnchorsToSolver();
    }

    fn syncAllAnchorsToSolver(dfd: *DirectionFieldData) void {
        const sdf_ctx = &(dfd.sdf_ctx orelse return);
        if (dfd.surface_mesh.nbCells(.vertex) != sdf_ctx.nb_vertices) return;
        for (dfd.anchors.keys(), dfd.anchors.values()) |v, angle| {
            sdf_ctx.setAnchor(v, angle) catch |err| {
                zgp_log.err("Failed to set anchor on vertex {d}: {}", .{ v.index, err });
            };
        }
    }

    fn setAnchor(dfd: *DirectionFieldData, v: SurfaceMesh.Vertex, angle_rad: f64) !void {
        const wrapped = direction_field.wrapAngleRad(angle_rad);
        try dfd.anchors.put(dfd.app_ctx.allocator, v, wrapped);
        if (dfd.sdf_ctx) |*sdf_ctx| {
            try sdf_ctx.setAnchor(v, wrapped);
        }
        dfd.anchor_buffers_dirty = true;
    }

    fn removeAnchor(dfd: *DirectionFieldData, v: SurfaceMesh.Vertex) bool {
        if (!dfd.anchors.swapRemove(v)) return false;
        if (dfd.sdf_ctx) |*sdf_ctx| {
            sdf_ctx.removeAnchor(v);
        }
        dfd.anchor_buffers_dirty = true;
        return true;
    }

    fn clearAnchors(dfd: *DirectionFieldData) void {
        dfd.anchors.clearRetainingCapacity();
        if (dfd.sdf_ctx) |*sdf_ctx| {
            sdf_ctx.clearAnchors();
        }
        dfd.anchor_buffers_dirty = true;
    }

    fn syncAnchorGPUBuffers(
        dfd: *DirectionFieldData,
        vertex_position: SurfaceMesh.VertexData(Vec3f),
        vertex_tangent_basis: ?SurfaceMesh.VertexData([2]Vec3f),
    ) void {
        if (!dfd.anchor_buffers_dirty) return;
        dfd.anchor_buffers_dirty = false;

        const k = dfd.anchors.count();
        if (k == 0) {
            dfd.anchor_ibo.primitive = .points;
            dfd.anchor_ibo.fillFromIndexSlice(&.{}, &.{});
            return;
        }

        const allocator = dfd.app_ctx.allocator;
        const positions = allocator.alloc(Vec3f, k) catch |err| {
            zgp_log.err("Failed to allocate anchor positions buffer: {}", .{err});
            return;
        };
        defer allocator.free(positions);

        const vectors = allocator.alloc(Vec3f, k) catch |err| {
            zgp_log.err("Failed to allocate anchor vectors buffer: {}", .{err});
            return;
        };
        defer allocator.free(vectors);

        const indices = allocator.alloc(u32, k) catch |err| {
            zgp_log.err("Failed to allocate anchor indices buffer: {}", .{err});
            return;
        };
        defer allocator.free(indices);

        for (dfd.anchors.keys(), dfd.anchors.values(), 0..) |v, angle, i| {
            positions[i] = vertex_position.value(v);
            if (vertex_tangent_basis) |basis_data| {
                const basis = basis_data.value(v);
                const a: f32 = @floatCast(angle);
                vectors[i] = vec.add(
                    vec.mulScalar(basis[0], @cos(a)),
                    vec.mulScalar(basis[1], @sin(a)),
                );
            } else {
                vectors[i] = vec.zero(Vec3f);
            }
            indices[i] = @intCast(i);
        }

        dfd.anchor_positions_vbo.fillFrom(Vec3f, positions);
        dfd.anchor_vectors_vbo.fillFrom(Vec3f, vectors);
        dfd.anchor_ibo.primitive = .points;
        dfd.anchor_ibo.fillFromIndexSlice(indices, &.{});
    }

    fn deinitSolver(dfd: *DirectionFieldData) void {
        if (dfd.sdf_ctx) |*sdf_ctx| {
            sdf_ctx.deinit();
            dfd.sdf_ctx = null;
        }
        if (dfd.it_ctx) |*it_ctx| {
            it_ctx.deinit();
            dfd.it_ctx = null;
        }
    }

    fn deinit(dfd: *DirectionFieldData) void {
        dfd.deinitSolver();
        dfd.anchors.deinit(dfd.app_ctx.allocator);
        dfd.anchor_sphere_params.deinit();
        dfd.anchor_vector_params.deinit();
        dfd.hover_sphere_params.deinit();
        dfd.anchor_positions_vbo.deinit();
        dfd.anchor_vectors_vbo.deinit();
        dfd.anchor_ibo.deinit();
    }

    fn solveAndOptionalConvert(
        dfd: *DirectionFieldData,
        sm_store: *SurfaceMeshStore,
        vertex_tangent_basis: ?SurfaceMesh.VertexData([2]Vec3f),
        convert_if_ready: bool,
    ) void {
        const sdf_ctx = &(dfd.sdf_ctx orelse return);
        const angle_field = &(dfd.vertex_angle_field orelse return);

        sdf_ctx.solve(angle_field) catch |err| {
            zgp_log.err("Failed to solve smooth direction field: {}", .{err});
            return;
        };
        sm_store.surfaceMeshDataUpdated(dfd.surface_mesh, .vertex, f32, angle_field.*);

        if (convert_if_ready) {
            if (dfd.vertex_direction_field) |*vec_field| {
                if (vertex_tangent_basis) |basis| {
                    sdf_ctx.convertToVectorField(basis, angle_field.*, vec_field);
                    sm_store.surfaceMeshDataUpdated(dfd.surface_mesh, .vertex, Vec3f, vec_field.*);
                }
            }
        }

        dfd.app_ctx.view.requestRedraw();
    }
};

fn raySphereHitT(ray: bvh.Ray, center: Vec3f, radius: f32) ?f32 {
    const oc = vec.sub(ray.origin, center);
    const b = vec.dot(oc, ray.direction);
    const c_val = vec.dot(oc, oc) - radius * radius;
    const disc = b * b - c_val;
    if (disc < 0.0) return null;
    const sqrt_disc = @sqrt(disc);
    const t0 = -b - sqrt_disc;
    if (t0 >= 0.0) return t0;
    const t1 = -b + sqrt_disc;
    if (t1 >= 0.0) return t1;
    return null;
}

fn detectAndUpdateSingularFaces(
    sm_store: *SurfaceMeshStore,
    sm: *SurfaceMesh,
    face_normal: SurfaceMesh.FaceData(Vec3f),
    vector_field: SurfaceMesh.VertexData(Vec3f),
) void {
    const singular_faces = sm.getOrAddCellSet(.face, "singular_faces") catch |err| {
        zgp_log.err("Failed to get or add singular_faces FaceSet: {}", .{err});
        return;
    };
    direction_field.detectVectorFieldSingularFaces(sm, face_normal, vector_field, singular_faces) catch |err| {
        zgp_log.err("Failed to detect singular faces: {}", .{err});
        return;
    };
    sm_store.surfaceMeshCellSetUpdated(sm, .face, singular_faces);
    zgp_log.info("Detected {d} singular faces", .{singular_faces.cells.items.len});
}

app_ctx: *AppContext = undefined,
module: Module = .{
    .name = "Surface Mesh Direction Field",
    .supported_models = .{ .surface_mesh = true },
    .vtable = &.{
        .surfaceMeshCreated = surfaceMeshCreated,
        .surfaceMeshDestroyed = surfaceMeshDestroyed,
        .surfaceMeshConnectivityUpdated = surfaceMeshConnectivityUpdated,
        .surfaceMeshStdDataChanged = surfaceMeshStdDataChanged,
        .surfaceMeshDataUpdated = surfaceMeshDataUpdated,
        .selectedModelChanged = selectedModelChanged,
        .draw = draw,
        .sdlEvent = sdlEvent,
        .rightPanel = rightPanel,
    },
},
surface_meshes_data: std.AutoHashMapUnmanaged(*SurfaceMesh, *DirectionFieldData) = .empty,

editing: bool = false,
dragging_anchor: ?SurfaceMesh.Vertex = null,
hovered_anchor: ?SurfaceMesh.Vertex = null,
hovered_vertex: ?SurfaceMesh.Vertex = null,
hovered_vertex_ibo: IBO = undefined,
hovered_anchor_ibo: IBO = undefined,

/// Modules are default-constructed in AppContext init function, and then initialized in AppContext wireUp function.
pub fn init(smdf: *SurfaceMeshDirectionField, app_ctx: *AppContext) !void {
    smdf.app_ctx = app_ctx;
    try app_ctx.surface_mesh_store.addListener(&smdf.module);
    smdf.hovered_vertex_ibo = .init();
    smdf.hovered_vertex_ibo.primitive = .points;
    smdf.hovered_anchor_ibo = .init();
    smdf.hovered_anchor_ibo.primitive = .points;
}

pub fn deinit(smdf: *SurfaceMeshDirectionField) void {
    var it = smdf.surface_meshes_data.valueIterator();
    while (it.next()) |dfd_ptr| {
        const dfd = dfd_ptr.*;
        dfd.deinit();
        smdf.app_ctx.allocator.destroy(dfd);
    }
    smdf.surface_meshes_data.deinit(smdf.app_ctx.allocator);
    smdf.hovered_vertex_ibo.deinit();
    smdf.hovered_anchor_ibo.deinit();
    smdf.app_ctx.surface_mesh_store.removeListener(&smdf.module);
}

fn resetInteractionState(smdf: *SurfaceMeshDirectionField) void {
    smdf.editing = false;
    smdf.dragging_anchor = null;
    smdf.hovered_anchor = null;
    smdf.hovered_vertex = null;
    smdf.hovered_vertex_ibo.fillFromIndexSlice(&.{}, &.{});
    smdf.hovered_anchor_ibo.fillFromIndexSlice(&.{}, &.{});
}

fn updateHover(
    smdf: *SurfaceMeshDirectionField,
    sm: *SurfaceMesh,
    dfd: *const DirectionFieldData,
    mouse_x: f32,
    mouse_y: f32,
) void {
    const info = smdf.app_ctx.surface_mesh_store.surfaceMeshInfo(sm);
    if (!info.bvh.initialized) {
        smdf.hovered_anchor = null;
        smdf.hovered_vertex = null;
        smdf.hovered_vertex_ibo.fillFromIndexSlice(&.{}, &.{});
        return;
    }
    const vertex_position = info.std_datas.vertex_position orelse {
        smdf.hovered_anchor = null;
        smdf.hovered_vertex = null;
        smdf.hovered_vertex_ibo.fillFromIndexSlice(&.{}, &.{});
        return;
    };

    const ray = smdf.app_ctx.view.viewToWorldRay(mouse_x, mouse_y);
    const bvh_hit = info.bvh.intersect(ray);
    const max_t = if (bvh_hit) |h| h.t else std.math.inf(f32);

    var best_anchor: ?SurfaceMesh.Vertex = null;
    var best_t = std.math.inf(f32);
    if (dfd.show_anchors and dfd.anchors.count() > 0) {
        const pick_radius = dfd.anchor_sphere_params.sphere_radius * 1.25;
        for (dfd.anchors.keys()) |v| {
            if (raySphereHitT(ray, vertex_position.value(v), pick_radius)) |hit_t| {
                if (hit_t <= max_t + pick_radius and hit_t < best_t) {
                    best_t = hit_t;
                    best_anchor = v;
                }
            }
        }
    }

    if (best_anchor) |anchor_v| {
        smdf.hovered_anchor = anchor_v;
        smdf.hovered_vertex = null;
        smdf.hovered_vertex_ibo.fillFromIndexSlice(&.{}, &.{});
        return;
    }

    smdf.hovered_anchor = null;
    smdf.hovered_vertex = info.bvh.intersectedVertex(ray);
    if (smdf.hovered_vertex) |v| {
        smdf.hovered_vertex_ibo.fillFromSurfaceMeshCellSlice(sm, &[_]SurfaceMesh.Vertex{v}, smdf.app_ctx.allocator) catch |err| {
            zgp_log.err("Failed to fill direction field hover vertex IBO: {}", .{err});
            smdf.hovered_vertex = null;
            smdf.hovered_vertex_ibo.fillFromIndexSlice(&.{}, &.{});
        };
    } else {
        smdf.hovered_vertex_ibo.fillFromIndexSlice(&.{}, &.{});
    }
}

fn aimAnchorTowardMouse(
    smdf: *SurfaceMeshDirectionField,
    sm: *SurfaceMesh,
    dfd: *DirectionFieldData,
    anchor_v: SurfaceMesh.Vertex,
    mouse_x: f32,
    mouse_y: f32,
) void {
    const sm_store = &smdf.app_ctx.surface_mesh_store;
    const info = sm_store.surfaceMeshInfo(sm);
    const vertex_position = info.std_datas.vertex_position orelse return;
    const vertex_tangent_basis = info.std_datas.vertex_tangent_basis orelse return;

    const p = vertex_position.value(anchor_v);
    const basis = vertex_tangent_basis.value(anchor_v);
    const n_raw = vec.cross(basis[0], basis[1]);
    if (vec.norm(n_raw) <= 1e-6) return;
    const n = vec.normalized(n_raw);

    const view = &smdf.app_ctx.view;
    const ray = view.viewToWorldRay(mouse_x, mouse_y);
    const denom = vec.dot(ray.direction, n);

    var dir: Vec3f = undefined;
    var have_dir = false;
    if (@abs(denom) > 1e-5) {
        const t = vec.dot(vec.sub(p, ray.origin), n) / denom;
        if (t > 0.0) {
            const hit_pos = vec.add(ray.origin, vec.mulScalar(ray.direction, t));
            dir = vec.sub(hit_pos, p);
            have_dir = true;
        }
    }
    if (!have_dir) {
        const p_view = view.worldToView(p) orelse return;
        const world_cursor = view.viewToWorldZ(mouse_x, mouse_y, p_view[2]) orelse return;
        dir = vec.sub(world_cursor, p);
    }

    const px = vec.dot(dir, basis[0]);
    const py = vec.dot(dir, basis[1]);
    const min_r = dfd.anchor_sphere_params.sphere_radius * 0.25;
    if (px * px + py * py < min_r * min_r) return;

    const angle = direction_field.wrapAngleRad(std.math.atan2(@as(f64, @floatCast(py)), @as(f64, @floatCast(px))));
    dfd.setAnchor(anchor_v, angle) catch |err| {
        zgp_log.err("Failed to set anchor angle on vertex {d}: {}", .{ anchor_v.index, err });
        return;
    };
    if (dfd.auto_update) {
        dfd.solveAndOptionalConvert(sm_store, info.std_datas.vertex_tangent_basis, true);
    }
}

/// Part of the Module interface.
/// Create and store a DirectionFieldData for the created SurfaceMesh.
pub fn surfaceMeshCreated(m: *Module, surface_mesh: *SurfaceMesh) void {
    const smdf: *SurfaceMeshDirectionField = @alignCast(@fieldParentPtr("module", m));
    const dfd = smdf.app_ctx.allocator.create(DirectionFieldData) catch |err| {
        zgp_log.err("Failed to allocate DirectionFieldData for new SurfaceMesh: {}", .{err});
        return;
    };
    dfd.* = DirectionFieldData.init(smdf.app_ctx, surface_mesh);
    smdf.surface_meshes_data.put(smdf.app_ctx.allocator, surface_mesh, dfd) catch |err| {
        dfd.deinit();
        smdf.app_ctx.allocator.destroy(dfd);
        zgp_log.err("Failed to store DirectionFieldData for new SurfaceMesh: {}", .{err});
        return;
    };
}

/// Part of the Module interface.
/// Remove the DirectionFieldData associated to the destroyed SurfaceMesh.
pub fn surfaceMeshDestroyed(m: *Module, surface_mesh: *SurfaceMesh) void {
    const smdf: *SurfaceMeshDirectionField = @alignCast(@fieldParentPtr("module", m));
    if (smdf.app_ctx.selected_model.modelType() != .surface_mesh or
        smdf.app_ctx.selected_model.surface_mesh == surface_mesh)
    {
        smdf.resetInteractionState();
    }
    if (smdf.surface_meshes_data.fetchRemove(surface_mesh)) |kv| {
        kv.value.deinit();
        smdf.app_ctx.allocator.destroy(kv.value);
    }
}

/// Part of the Module interface.
/// Deinitialize cached solver state and clear anchors when SurfaceMesh topology changes.
pub fn surfaceMeshConnectivityUpdated(m: *Module, surface_mesh: *SurfaceMesh) void {
    const smdf: *SurfaceMeshDirectionField = @alignCast(@fieldParentPtr("module", m));
    if (smdf.surface_meshes_data.get(surface_mesh)) |dfd| {
        dfd.deinitSolver();
        dfd.clearAnchors();
    }
    if (smdf.app_ctx.selected_model.modelType() == .surface_mesh and
        smdf.app_ctx.selected_model.surface_mesh == surface_mesh)
    {
        smdf.resetInteractionState();
    }
}

/// Part of the Module interface.
/// Update cached GPU bindings/dirty state when standard mesh attributes change.
pub fn surfaceMeshStdDataChanged(
    m: *Module,
    surface_mesh: *SurfaceMesh,
    std_data: SurfaceMeshStdData,
) void {
    const smdf: *SurfaceMeshDirectionField = @alignCast(@fieldParentPtr("module", m));
    const dfd = smdf.surface_meshes_data.get(surface_mesh) orelse return;
    switch (std_data) {
        .vertex_position => |maybe_vertex_position| {
            if (maybe_vertex_position) |vertex_position| {
                const position_vbo = smdf.app_ctx.surface_mesh_store.dataVBO(vertex_position.gen());
                dfd.hover_sphere_params.setVertexAttribArray(.position, position_vbo, 0, 0);
            } else {
                dfd.hover_sphere_params.unsetVertexAttribArray(.position);
            }
            dfd.anchor_buffers_dirty = true;
        },
        .vertex_tangent_basis => {
            dfd.anchor_buffers_dirty = true;
        },
        else => {},
    }
}

/// Part of the Module interface.
/// Mark anchor GPU buffers dirty when vertex positions or tangent bases are updated.
pub fn surfaceMeshDataUpdated(
    m: *Module,
    surface_mesh: *SurfaceMesh,
    cell_type: SurfaceMesh.CellType,
    data_gen: *const DataGen,
) void {
    if (cell_type != .vertex) return;
    const smdf: *SurfaceMeshDirectionField = @alignCast(@fieldParentPtr("module", m));
    const dfd = smdf.surface_meshes_data.get(surface_mesh) orelse return;
    const info = smdf.app_ctx.surface_mesh_store.surfaceMeshInfo(surface_mesh);
    if (info.std_datas.vertex_position) |vp| {
        if (vp.gen() == data_gen) {
            dfd.anchor_buffers_dirty = true;
            return;
        }
    }
    if (info.std_datas.vertex_tangent_basis) |basis| {
        if (basis.gen() == data_gen) {
            dfd.anchor_buffers_dirty = true;
            return;
        }
    }
}

/// Part of the Module interface.
pub fn selectedModelChanged(m: *Module) void {
    const smdf: *SurfaceMeshDirectionField = @alignCast(@fieldParentPtr("module", m));
    smdf.resetInteractionState();
}

/// Part of the Module interface.
/// Render constrained anchor vertices, their target directions, and hover previews.
pub fn draw(m: *Module, view_matrix: Mat4f, projection_matrix: Mat4f) void {
    const smdf: *SurfaceMeshDirectionField = @alignCast(@fieldParentPtr("module", m));
    if (smdf.app_ctx.selected_model.modelType() != .surface_mesh) return;

    const sm = smdf.app_ctx.selected_model.surface_mesh;
    const dfd = smdf.surface_meshes_data.get(sm) orelse return;
    const sm_store = &smdf.app_ctx.surface_mesh_store;
    const info = sm_store.surfaceMeshInfo(sm);
    const vertex_position = info.std_datas.vertex_position orelse return;

    dfd.syncAnchorGPUBuffers(vertex_position, info.std_datas.vertex_tangent_basis);

    if (dfd.show_anchors and dfd.anchor_ibo.nb_indices > 0) {
        dfd.anchor_sphere_params.model_view_matrix = @bitCast(view_matrix);
        dfd.anchor_sphere_params.projection_matrix = @bitCast(projection_matrix);
        dfd.anchor_sphere_params.draw(dfd.anchor_ibo);

        if (info.std_datas.vertex_tangent_basis != null) {
            gl.Enable(gl.CULL_FACE);
            gl.CullFace(gl.BACK);
            dfd.anchor_vector_params.model_view_matrix = @bitCast(view_matrix);
            dfd.anchor_vector_params.projection_matrix = @bitCast(projection_matrix);
            dfd.anchor_vector_params.draw(dfd.anchor_ibo);
            gl.Disable(gl.CULL_FACE);
        }

        const active = smdf.dragging_anchor orelse smdf.hovered_anchor;
        if (active) |anchor_v| {
            if (dfd.anchors.getIndex(anchor_v)) |slot| {
                const slot_u32: u32 = @intCast(slot);
                smdf.hovered_anchor_ibo.primitive = .points;
                smdf.hovered_anchor_ibo.fillFromIndexSlice(&[_]u32{slot_u32}, &.{});

                const mod_state = c.SDL_GetModState();
                const preview_remove = smdf.editing and smdf.dragging_anchor == null and (mod_state & c.SDL_KMOD_SHIFT) != 0;
                const highlight_color: Vec4f = if (preview_remove) blk: {
                    const base = dfd.anchor_sphere_params.sphere_color;
                    const opp = color.perceptualOppositeRGB(.{ base[0], base[1], base[2] });
                    break :blk .{ opp[0], opp[1], opp[2], 1.0 };
                } else .{ 1.0, 0.95, 0.25, 1.0 };

                const radius_backup = dfd.anchor_sphere_params.sphere_radius;
                const sphere_color_backup = dfd.anchor_sphere_params.sphere_color;
                dfd.anchor_sphere_params.sphere_radius *= 1.35;
                dfd.anchor_sphere_params.sphere_color = highlight_color;
                dfd.anchor_sphere_params.draw(smdf.hovered_anchor_ibo);
                dfd.anchor_sphere_params.sphere_radius = radius_backup;
                dfd.anchor_sphere_params.sphere_color = sphere_color_backup;

                if (info.std_datas.vertex_tangent_basis != null) {
                    const cone_radius_backup = dfd.anchor_vector_params.cone_radius;
                    const vector_scale_backup = dfd.anchor_vector_params.vector_scale;
                    const vector_color_backup = dfd.anchor_vector_params.vector_color;
                    dfd.anchor_vector_params.cone_radius *= 1.25;
                    dfd.anchor_vector_params.vector_scale *= 1.25;
                    dfd.anchor_vector_params.vector_color = highlight_color;
                    gl.Enable(gl.CULL_FACE);
                    gl.CullFace(gl.BACK);
                    dfd.anchor_vector_params.draw(smdf.hovered_anchor_ibo);
                    gl.Disable(gl.CULL_FACE);
                    dfd.anchor_vector_params.cone_radius = cone_radius_backup;
                    dfd.anchor_vector_params.vector_scale = vector_scale_backup;
                    dfd.anchor_vector_params.vector_color = vector_color_backup;
                }
            }
        }
    }

    if (smdf.editing and smdf.dragging_anchor == null and smdf.hovered_vertex != null and smdf.hovered_vertex_ibo.nb_indices > 0) {
        sm_store.syncDataVBO(.vertex, Vec3f, vertex_position);
        const base = dfd.anchor_sphere_params.sphere_color;
        dfd.hover_sphere_params.sphere_radius = dfd.anchor_sphere_params.sphere_radius * 1.1;
        dfd.hover_sphere_params.sphere_color = .{ base[0], base[1], base[2], 0.5 };
        dfd.hover_sphere_params.model_view_matrix = @bitCast(view_matrix);
        dfd.hover_sphere_params.projection_matrix = @bitCast(projection_matrix);
        gl.Enable(gl.BLEND);
        gl.BlendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA);
        dfd.hover_sphere_params.draw(smdf.hovered_vertex_ibo);
        gl.Disable(gl.BLEND);
    }
}

/// Part of the Module interface.
/// Handle interactive anchor placement, removal, aiming, and wheel angle editing.
pub fn sdlEvent(m: *Module, event: *const c.SDL_Event) bool {
    const smdf: *SurfaceMeshDirectionField = @alignCast(@fieldParentPtr("module", m));
    const sm_store = &smdf.app_ctx.surface_mesh_store;
    const view = &smdf.app_ctx.view;

    assert(smdf.app_ctx.selected_model.modelType() == .surface_mesh);
    const sm = smdf.app_ctx.selected_model.surface_mesh;
    const dfd = smdf.surface_meshes_data.get(sm) orelse return false;
    const info = sm_store.surfaceMeshInfo(sm);

    return switch (event.type) {
        c.SDL_EVENT_KEY_DOWN => blk: {
            switch (event.key.key) {
                c.SDLK_A => {
                    if (!smdf.editing) {
                        smdf.editing = true;
                        var mx: f32 = 0.0;
                        var my: f32 = 0.0;
                        _ = c.SDL_GetMouseState(&mx, &my);
                        smdf.updateHover(sm, dfd, mx, my);
                        view.requestRedraw();
                    }
                    break :blk true;
                },
                c.SDLK_LSHIFT, c.SDLK_RSHIFT => {
                    if (smdf.editing) {
                        view.requestRedraw();
                    }
                },
                else => {},
            }
            break :blk false;
        },
        c.SDL_EVENT_KEY_UP => blk: {
            switch (event.key.key) {
                c.SDLK_A => {
                    if (smdf.editing) {
                        smdf.resetInteractionState();
                        view.requestRedraw();
                    }
                    break :blk true;
                },
                c.SDLK_LSHIFT, c.SDLK_RSHIFT => {
                    if (smdf.editing) {
                        view.requestRedraw();
                    }
                },
                else => {},
            }
            break :blk false;
        },
        c.SDL_EVENT_MOUSE_MOTION => blk: {
            if (!smdf.editing) break :blk false;
            if (smdf.dragging_anchor) |anchor_v| {
                if ((event.motion.state & c.SDL_BUTTON_LMASK) != 0) {
                    smdf.aimAnchorTowardMouse(sm, dfd, anchor_v, event.motion.x, event.motion.y);
                    view.requestRedraw();
                    break :blk true;
                }
                smdf.dragging_anchor = null;
            }
            smdf.updateHover(sm, dfd, event.motion.x, event.motion.y);
            view.requestRedraw();
            break :blk true;
        },
        c.SDL_EVENT_MOUSE_BUTTON_DOWN => blk: {
            if (!smdf.editing or event.button.button != c.SDL_BUTTON_LEFT) break :blk false;
            const removing = (c.SDL_GetModState() & c.SDL_KMOD_SHIFT) != 0;

            if (smdf.hovered_anchor) |anchor_v| {
                if (removing) {
                    const removed = dfd.removeAnchor(anchor_v);
                    smdf.hovered_anchor = null;
                    smdf.dragging_anchor = null;
                    smdf.updateHover(sm, dfd, event.button.x, event.button.y);
                    if (removed and dfd.auto_update) {
                        dfd.solveAndOptionalConvert(sm_store, info.std_datas.vertex_tangent_basis, true);
                    }
                    view.requestRedraw();
                } else {
                    smdf.dragging_anchor = anchor_v;
                    view.requestRedraw();
                }
            } else if (smdf.hovered_vertex) |v| {
                if (!removing) {
                    const init_angle: f64 = if (dfd.vertex_angle_field) |angle_field| blk_a: {
                        const a = angle_field.value(v);
                        break :blk_a if (std.math.isFinite(a)) @floatCast(a) else 0.0;
                    } else 0.0;
                    dfd.setAnchor(v, init_angle) catch |err| {
                        zgp_log.err("Failed to add anchor on vertex {d}: {}", .{ v.index, err });
                        break :blk true;
                    };
                    smdf.hovered_anchor = v;
                    smdf.hovered_vertex = null;
                    smdf.hovered_vertex_ibo.fillFromIndexSlice(&.{}, &.{});
                    smdf.dragging_anchor = v;
                    if (dfd.auto_update) {
                        dfd.solveAndOptionalConvert(sm_store, info.std_datas.vertex_tangent_basis, true);
                    }
                    view.requestRedraw();
                }
            }
            break :blk true;
        },
        c.SDL_EVENT_MOUSE_BUTTON_UP => blk: {
            if (event.button.button == c.SDL_BUTTON_LEFT and smdf.dragging_anchor != null) {
                smdf.dragging_anchor = null;
                if (smdf.editing) {
                    smdf.updateHover(sm, dfd, event.button.x, event.button.y);
                }
                view.requestRedraw();
                break :blk true;
            }
            break :blk false;
        },
        c.SDL_EVENT_MOUSE_WHEEL => blk: {
            if (!smdf.editing) break :blk false;
            const target = smdf.dragging_anchor orelse smdf.hovered_anchor orelse break :blk false;
            const cur_angle = dfd.anchors.get(target) orelse break :blk true;
            const step_rad = @as(f64, @floatCast(dfd.wheel_angle_step_deg)) * (std.math.pi / 180.0);
            const new_angle = direction_field.wrapAngleRad(cur_angle + @as(f64, @floatCast(event.wheel.y)) * step_rad);
            dfd.setAnchor(target, new_angle) catch |err| {
                zgp_log.err("Failed to update anchor angle on vertex {d}: {}", .{ target.index, err });
                break :blk true;
            };
            if (dfd.auto_update) {
                dfd.solveAndOptionalConvert(sm_store, info.std_datas.vertex_tangent_basis, true);
            }
            view.requestRedraw();
            break :blk true;
        },
        else => false,
    };
}

/// Part of the Module interface.
/// Show a UI panel to compute a vertex direction field on the selected SurfaceMesh.
pub fn rightPanel(m: *Module) void {
    const smdf: *SurfaceMeshDirectionField = @alignCast(@fieldParentPtr("module", m));
    const sm_store = &smdf.app_ctx.surface_mesh_store;

    assert(smdf.app_ctx.selected_model.modelType() == .surface_mesh);
    const sm = smdf.app_ctx.selected_model.surface_mesh;
    const dfd = smdf.surface_meshes_data.get(sm).?;
    const info = sm_store.surfaceMeshInfo(sm);

    const style = c.ImGui_GetStyle();

    c.ImGui_PushItemWidth(c.ImGui_GetWindowWidth() - style.*.ItemSpacing.x * 2);
    defer c.ImGui_PopItemWidth();

    c.ImGui_SeparatorText("As gradient of vertex scalar field");

    c.ImGui_Text("Scalar field");
    c.ImGui_PushID("ScalarFieldComboBox");
    switch (imgui_utils.surfaceMeshCellDataComboBox(sm, .vertex, f32, dfd.vertex_scalar_field)) {
        .unchanged => {},
        .cleared => dfd.vertex_scalar_field = null,
        .changed => |data| dfd.vertex_scalar_field = data,
    }
    c.ImGui_PopID();

    c.ImGui_Text("Direction field");
    c.ImGui_PushID("DirectionFieldComboBox");
    switch (imgui_utils.surfaceMeshCellDataComboBox(sm, .vertex, Vec3f, dfd.vertex_direction_field)) {
        .unchanged => {},
        .cleared => dfd.vertex_direction_field = null,
        .changed => |data| dfd.vertex_direction_field = data,
    }
    c.ImGui_PopID();

    if (c.ImGui_ButtonEx(c.ICON_FA_DATABASE ++ " Create direction field data", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
        if (dfd.vertex_direction_field == null) {
            const maybe_data = sm.addData(.vertex, Vec3f, "direction_field");
            if (maybe_data) |data| {
                dfd.vertex_direction_field = data;
            } else |err| {
                zgp_log.err("Error adding direction field data: {}", .{err});
            }
        }
    }

    const gradient_disabled =
        dfd.vertex_scalar_field == null or
        dfd.vertex_direction_field == null or
        info.std_datas.vertex_position == null or
        info.std_datas.face_area == null or
        info.std_datas.face_normal == null;
    if (gradient_disabled) {
        c.ImGui_BeginDisabled(true);
    }
    if (c.ImGui_ButtonEx("Compute vertex gradient", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) blk: {
        var face_gradient = sm.addData(.face, Vec3f, "face_gradient") catch |err| {
            zgp_log.err("Error adding face gradient data: {}", .{err});
            break :blk;
        };
        defer sm.removeData(face_gradient);
        gradient.computeVertexScalarFieldFaceGradients(
            sm,
            info.std_datas.vertex_position.?,
            info.std_datas.face_area.?,
            info.std_datas.face_normal.?,
            f32,
            dfd.vertex_scalar_field.?,
            &face_gradient,
        ) catch |err| {
            zgp_log.err("Error computing face gradient of vertex scalar field: {}", .{err});
            break :blk;
        };
        filtering.computeFaceDataVertexAverages(
            sm,
            Vec3f,
            face_gradient,
            &dfd.vertex_direction_field.?,
        ) catch |err| {
            zgp_log.err("Error computing vertex average of incident face gradients: {}", .{err});
            break :blk;
        };
        sm_store.surfaceMeshDataUpdated(sm, .vertex, Vec3f, dfd.vertex_direction_field.?);
        smdf.app_ctx.view.requestRedraw();
    }
    if (gradient_disabled) {
        imgui_utils.tooltip(
            \\ Following data should be available:
            \\ - selected vertex scalar field
            \\ - selected vertex direction field
            \\ - vertex position
            \\ - face area
            \\ - face normal
        );
        c.ImGui_EndDisabled();
    }

    c.ImGui_SeparatorText("Smooth direction field");

    // Interactive anchor instructions
    if (!info.bvh.initialized) {
        c.ImGui_TextWrapped("A BVH must exist on the SurfaceMesh to pick anchors with the mouse.");
    } else if (info.std_datas.vertex_position == null) {
        c.ImGui_TextWrapped("std vertex_position must be set to display and edit anchors.");
    } else {
        c.ImGui_TextWrapped(
            \\ Hold:
            \\ - 'A' + click free vertex to add anchor
            \\ - 'A' + drag anchor to aim direction
            \\ - 'A' + scroll over anchor to rotate angle
            \\ - 'Shift+A' + click anchor to remove
        );
        if (info.std_datas.vertex_tangent_basis == null) {
            c.ImGui_TextWrapped("Note: std vertex_tangent_basis is required to display and aim anchor arrows.");
        }
    }

    {
        var count_buf: [48]u8 = undefined;
        const count_str = std.fmt.bufPrintSentinel(&count_buf, "Active anchors: {d}", .{dfd.anchors.count()}, 0) catch "Active anchors";
        c.ImGui_TextUnformatted(count_str.ptr);

        const clear_disabled = dfd.anchors.count() == 0;
        if (clear_disabled) {
            c.ImGui_BeginDisabled(true);
        }
        if (c.ImGui_ButtonEx("Clear anchors", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            dfd.clearAnchors();
            if (dfd.auto_update) {
                dfd.solveAndOptionalConvert(sm_store, info.std_datas.vertex_tangent_basis, true);
            }
            smdf.app_ctx.view.requestRedraw();
        }
        if (clear_disabled) {
            c.ImGui_EndDisabled();
        }
    }

    if (c.ImGui_Checkbox("Show anchors", &dfd.show_anchors)) {
        smdf.app_ctx.view.requestRedraw();
    }

    c.ImGui_Text("Anchor size");
    c.ImGui_PushID("AnchorSize");
    if (c.ImGui_SliderFloatEx("", &dfd.anchor_size, 0.0002, 0.05, "%.4f", c.ImGuiSliderFlags_Logarithmic | c.ImGuiSliderFlags_AlwaysClamp)) {
        dfd.applyAnchorSize();
        smdf.app_ctx.view.requestRedraw();
    }
    c.ImGui_PopID();

    if (c.ImGui_ColorEdit3("Anchor color", &dfd.anchor_sphere_params.sphere_color, c.ImGuiColorEditFlags_NoInputs)) {
        dfd.anchor_vector_params.vector_color = .{
            dfd.anchor_sphere_params.sphere_color[0],
            dfd.anchor_sphere_params.sphere_color[1],
            dfd.anchor_sphere_params.sphere_color[2],
            1.0,
        };
        smdf.app_ctx.view.requestRedraw();
    }

    c.ImGui_Text("Wheel angle step");
    c.ImGui_PushID("AnchorWheelStep");
    _ = c.ImGui_SliderFloatEx("", &dfd.wheel_angle_step_deg, 1.0, 45.0, "%.1f deg", c.ImGuiSliderFlags_AlwaysClamp);
    c.ImGui_PopID();

    c.ImGui_Separator();

    {
        const op_disabled = dfd.sdf_ctx != null;
        if (op_disabled) {
            c.ImGui_BeginDisabled(true);
        }
        c.ImGui_Text("Operator:");
        if (c.ImGui_RadioButton("Laplacian", dfd.operator == .laplacian)) {
            dfd.operator = .laplacian;
        }
        c.ImGui_SameLine();
        if (c.ImGui_RadioButton("Bi-Laplacian", dfd.operator == .bilaplacian)) {
            dfd.operator = .bilaplacian;
        }
        if (op_disabled) {
            imgui_utils.tooltip("Deinitialize context to change operator.");
            c.ImGui_EndDisabled();
        }
    }

    {
        const init_disabled =
            dfd.sdf_ctx != null or
            info.std_datas.edge_length == null or
            info.std_datas.corner_angle == null;
        if (init_disabled) {
            c.ImGui_BeginDisabled(true);
        }
        if (c.ImGui_ButtonEx(
            if (dfd.sdf_ctx != null) "Context initialized" else "Initialize context",
            c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 },
        )) {
            const t = std.Io.Timestamp.now(smdf.app_ctx.io, .real);
            dfd.initSmoothDirectionFieldContext(
                info.std_datas.edge_length.?,
                info.std_datas.corner_angle.?,
            ) catch |err| {
                zgp_log.err("Failed to initialize SmoothDirectionFieldContext: {}", .{err});
            };
            if (dfd.sdf_ctx != null) {
                const elapsed: f64 = @floatFromInt(std.Io.Timestamp.untilNow(t, smdf.app_ctx.io, .real).nanoseconds);
                zgp_log.info("SmoothDirectionFieldContext ({s}) initialized in : {d:.3}ms", .{ @tagName(dfd.operator), elapsed / std.time.ns_per_ms });
            }
        }
        if (init_disabled) {
            if (dfd.sdf_ctx != null) {
                imgui_utils.tooltip("SmoothDirectionFieldContext is already initialized.");
            } else {
                imgui_utils.tooltip(
                    \\ Following data should be available:
                    \\ - std edge_length
                    \\ - std corner_angle
                );
            }
            c.ImGui_EndDisabled();
        }
    }

    {
        const deinit_disabled = dfd.sdf_ctx == null;
        if (deinit_disabled) {
            c.ImGui_BeginDisabled(true);
        }
        if (c.ImGui_ButtonEx("Deinitialize context", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            dfd.deinitSolver();
        }
        if (deinit_disabled) {
            c.ImGui_EndDisabled();
        }
    }

    if (dfd.sdf_ctx) |*sdf_ctx| {
        c.ImGui_Separator();
        _ = c.ImGui_Checkbox("Auto-update on anchor change", &dfd.auto_update);

        // Compute smooth direction field
        c.ImGui_Separator();
        c.ImGui_Text("Angle field");
        c.ImGui_PushID("AngleFieldComboBox");
        switch (imgui_utils.surfaceMeshCellDataComboBox(sm, .vertex, f32, dfd.vertex_angle_field)) {
            .unchanged => {},
            .cleared => dfd.vertex_angle_field = null,
            .changed => |data| dfd.vertex_angle_field = data,
        }
        c.ImGui_PopID();

        if (c.ImGui_ButtonEx(c.ICON_FA_DATABASE ++ " Create angle field data", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            if (dfd.vertex_angle_field == null) {
                const maybe_data = sm.addData(.vertex, f32, "direction_field_angle");
                if (maybe_data) |data| {
                    dfd.vertex_angle_field = data;
                } else |err| {
                    zgp_log.err("Error adding angle field data: {}", .{err});
                }
            }
        }

        {
            const solve_disabled =
                sdf_ctx.anchors.items.len == 0 or
                dfd.vertex_angle_field == null;
            if (solve_disabled) {
                c.ImGui_BeginDisabled(true);
            }
            if (c.ImGui_ButtonEx("Compute smooth direction field", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
                const t = std.Io.Timestamp.now(smdf.app_ctx.io, .real);
                dfd.solveAndOptionalConvert(sm_store, info.std_datas.vertex_tangent_basis, false);
                const elapsed: f64 = @floatFromInt(std.Io.Timestamp.untilNow(t, smdf.app_ctx.io, .real).nanoseconds);
                zgp_log.info("Smooth direction field computed in : {d:.3}ms", .{elapsed / std.time.ns_per_ms});
            }
            if (solve_disabled) {
                imgui_utils.tooltip(
                    \\ Requires:
                    \\ - at least 1 active anchor
                    \\ - selected vertex angle field
                );
                c.ImGui_EndDisabled();
            }
        }

        // Convert to 3D vector field
        c.ImGui_Separator();
        c.ImGui_Text("3D vector field");
        c.ImGui_PushID("SmoothVectorFieldComboBox");
        switch (imgui_utils.surfaceMeshCellDataComboBox(sm, .vertex, Vec3f, dfd.vertex_direction_field)) {
            .unchanged => {},
            .cleared => dfd.vertex_direction_field = null,
            .changed => |data| dfd.vertex_direction_field = data,
        }
        c.ImGui_PopID();

        if (c.ImGui_ButtonEx(c.ICON_FA_DATABASE ++ " Create 3D vector field data", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            if (dfd.vertex_direction_field == null) {
                const maybe_data = sm.addData(.vertex, Vec3f, "direction_field");
                if (maybe_data) |data| {
                    dfd.vertex_direction_field = data;
                } else |err| {
                    zgp_log.err("Error adding 3D vector field data: {}", .{err});
                }
            }
        }

        {
            const convert_disabled =
                dfd.vertex_angle_field == null or
                dfd.vertex_direction_field == null or
                info.std_datas.vertex_tangent_basis == null;
            if (convert_disabled) {
                c.ImGui_BeginDisabled(true);
            }
            if (c.ImGui_ButtonEx("Convert to 3D vector field", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
                sdf_ctx.convertToVectorField(
                    info.std_datas.vertex_tangent_basis.?,
                    dfd.vertex_angle_field.?,
                    &dfd.vertex_direction_field.?,
                );
                sm_store.surfaceMeshDataUpdated(sm, .vertex, Vec3f, dfd.vertex_direction_field.?);
                smdf.app_ctx.view.requestRedraw();
            }
            if (convert_disabled) {
                imgui_utils.tooltip(
                    \\ Following data should be available:
                    \\ - selected vertex angle field
                    \\ - selected 3D vector field
                    \\ - std vertex_tangent_basis
                );
                c.ImGui_EndDisabled();
            }
        }
    }

    c.ImGui_SeparatorText("Singularities");

    c.ImGui_Text("Direction field");
    c.ImGui_PushID("SingularitiesDirectionFieldComboBox");
    switch (imgui_utils.surfaceMeshCellDataComboBox(sm, .vertex, Vec3f, dfd.vertex_direction_field)) {
        .unchanged => {},
        .cleared => dfd.vertex_direction_field = null,
        .changed => |data| dfd.vertex_direction_field = data,
    }
    c.ImGui_PopID();

    {
        const detect_disabled =
            dfd.vertex_direction_field == null or
            info.std_datas.face_normal == null;
        if (detect_disabled) {
            c.ImGui_BeginDisabled(true);
        }
        if (c.ImGui_ButtonEx("Detect singular faces", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            detectAndUpdateSingularFaces(sm_store, sm, info.std_datas.face_normal.?, dfd.vertex_direction_field.?);
            smdf.app_ctx.view.requestRedraw();
        }
        if (detect_disabled) {
            imgui_utils.tooltip(
                \\ Following data should be available:
                \\ - selected vertex direction field
                \\ - face normal
            );
            c.ImGui_EndDisabled();
        }
    }
}
