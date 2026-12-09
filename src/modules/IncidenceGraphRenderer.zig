const IncidenceGraphRenderer = @This();

const std = @import("std");
const assert = std.debug.assert;
const gl = @import("gl");

const c = @import("c");

const imgui_utils = @import("../ui/imgui.zig");
const imgui_log = std.log.scoped(.imgui);

const AppContext = @import("../AppContext.zig");
const Module = @import("Module.zig");
const IncidenceGraph = @import("../models/incidenceGraph/IncidenceGraph.zig");
const IncidenceGraphStdData = @import("../models/IncidenceGraphStore.zig").IncidenceGraphStdData;
const DataGen = @import("../utils/data.zig").DataGen;

const PointSphere = @import("../rendering/shaders/point_sphere/PointSphere.zig");
const PointSphereScalarPerVertex = @import("../rendering/shaders/point_sphere_scalar_per_vertex/PointSphereScalarPerVertex.zig");
const PointSphereRGBPerVertex = @import("../rendering/shaders/point_sphere_rgb_per_vertex/PointSphereRGBPerVertex.zig");
const Line = @import("../rendering/shaders/line/Line.zig");
const LineCylinder = @import("../rendering/shaders/line_cylinder/LineCylinder.zig");
const TriFlat = @import("../rendering/shaders/tri_flat/TriFlat.zig");
const TriFlatScalarPerVertex = @import("../rendering/shaders/tri_flat_scalar_per_vertex/TriFlatScalarPerVertex.zig");
const TriFlatRGBPerVertex = @import("../rendering/shaders/tri_flat_rgb_per_vertex/TriFlatRGBPerVertex.zig");
const TriFlatScalarPerFace = @import("../rendering/shaders/tri_flat_scalar_per_face/TriFlatScalarPerFace.zig");
const TriFlatRGBPerFace = @import("../rendering/shaders/tri_flat_rgb_per_face/TriFlatRGBPerFace.zig");
const VBO = @import("../rendering/VBO.zig");

const eigen = @import("../geometry/eigen.zig");
const vec = @import("../geometry/vec.zig");
const Vec3f = vec.Vec3f;
const mat = @import("../geometry/mat.zig");
const Mat4f = mat.Mat4f;

const ColorDefinedOn = enum {
    global,
    vertex,
    face,
};
const ColorType = enum {
    scalar,
    rgb,
};
const ColorParameters = struct {
    defined_on: ColorDefinedOn,
    type: ColorType = .rgb,
    vertex_scalar_data: ?IncidenceGraph.VertexData(f32) = null, // data used if defined_on is vertex & type is scalar
    vertex_rgb_data: ?IncidenceGraph.VertexData(Vec3f) = null, // data used if defined_on is vertex & type is rgb
    face_scalar_data: ?IncidenceGraph.FaceData(f32) = null, // data used if defined_on is face & type is scalar
    face_rgb_data: ?IncidenceGraph.FaceData(Vec3f) = null, // data used if defined_on is face & type is rgb
};

const IncidenceGraphRendererParameters = struct {
    point_sphere_shader_parameters: PointSphere.Parameters,
    point_sphere_scalar_per_vertex_shader_parameters: PointSphereScalarPerVertex.Parameters,
    point_sphere_rgb_per_vertex_shader_parameters: PointSphereRGBPerVertex.Parameters,
    line_shader_parameters: Line.Parameters,
    line_cylinder_shader_parameters: LineCylinder.Parameters,
    tri_flat_shader_parameters: TriFlat.Parameters,
    tri_flat_scalar_per_vertex_shader_parameters: TriFlatScalarPerVertex.Parameters,
    tri_flat_rgb_per_vertex_shader_parameters: TriFlatRGBPerVertex.Parameters,
    tri_flat_scalar_per_face_shader_parameters: TriFlatScalarPerFace.Parameters,
    tri_flat_rgb_per_face_shader_parameters: TriFlatRGBPerFace.Parameters,

    draw_vertices: bool = true,
    draw_edges: bool = true,
    draw_edges_as_cylinders: bool = true,
    draw_faces: bool = true,

    draw_vertices_color: ColorParameters = .{
        .defined_on = .global, // authorized values: global, vertex
    },
    draw_faces_color: ColorParameters = .{
        .defined_on = .global, // authorized values: global, vertex, face
    },

    pub fn init() IncidenceGraphRendererParameters {
        var parameters: IncidenceGraphRendererParameters = .{
            .point_sphere_shader_parameters = PointSphere.Parameters.init(),
            .point_sphere_scalar_per_vertex_shader_parameters = PointSphereScalarPerVertex.Parameters.init(),
            .point_sphere_rgb_per_vertex_shader_parameters = PointSphereRGBPerVertex.Parameters.init(),
            .line_shader_parameters = Line.Parameters.init(),
            .line_cylinder_shader_parameters = LineCylinder.Parameters.init(),
            .tri_flat_shader_parameters = TriFlat.Parameters.init(),
            .tri_flat_scalar_per_vertex_shader_parameters = TriFlatScalarPerVertex.Parameters.init(),
            .tri_flat_rgb_per_vertex_shader_parameters = TriFlatRGBPerVertex.Parameters.init(),
            .tri_flat_scalar_per_face_shader_parameters = TriFlatScalarPerFace.Parameters.init(),
            .tri_flat_rgb_per_face_shader_parameters = TriFlatRGBPerFace.Parameters.init(),
        };
        parameters.tri_flat_shader_parameters.dim_backfaces = false;
        parameters.tri_flat_scalar_per_vertex_shader_parameters.dim_backfaces = false;
        parameters.tri_flat_rgb_per_vertex_shader_parameters.dim_backfaces = false;
        parameters.tri_flat_scalar_per_face_shader_parameters.dim_backfaces = false;
        parameters.tri_flat_rgb_per_face_shader_parameters.dim_backfaces = false;
        return parameters;
    }

    pub fn deinit(self: *IncidenceGraphRendererParameters) void {
        self.point_sphere_shader_parameters.deinit();
        self.point_sphere_scalar_per_vertex_shader_parameters.deinit();
        self.point_sphere_rgb_per_vertex_shader_parameters.deinit();
        self.line_shader_parameters.deinit();
        self.line_cylinder_shader_parameters.deinit();
        self.tri_flat_shader_parameters.deinit();
        self.tri_flat_scalar_per_vertex_shader_parameters.deinit();
        self.tri_flat_rgb_per_vertex_shader_parameters.deinit();
        self.tri_flat_scalar_per_face_shader_parameters.deinit();
        self.tri_flat_rgb_per_face_shader_parameters.deinit();
    }
};

app_ctx: *AppContext = undefined,
module: Module = .{
    .name = "Incidence Graph Renderer",
    .supported_models = .{ .incidence_graph = true },
    .vtable = &.{
        .incidenceGraphCreated = incidenceGraphCreated,
        .incidenceGraphDestroyed = incidenceGraphDestroyed,
        .incidenceGraphStdDataChanged = incidenceGraphStdDataChanged,
        .incidenceGraphDataUpdated = incidenceGraphDataUpdated,
        .draw = draw,
        .rightPanel = rightPanel,
    },
},
parameters: std.AutoHashMapUnmanaged(*IncidenceGraph, IncidenceGraphRendererParameters) = .empty,

/// Modules are default-constructed in AppContext init function, and then initialized in AppContext wireUp function.
pub fn init(igr: *IncidenceGraphRenderer, app_ctx: *AppContext) !void {
    igr.app_ctx = app_ctx;
    try app_ctx.incidence_graph_store.addListener(&igr.module);
}

pub fn deinit(igr: *IncidenceGraphRenderer) void {
    var p_it = igr.parameters.iterator();
    while (p_it.next()) |entry| {
        entry.value_ptr.deinit();
    }
    igr.parameters.deinit(igr.app_ctx.allocator);
    igr.app_ctx.incidence_graph_store.removeListener(&igr.module);
}

/// Part of the Module interface.
/// Create and store a IncidenceGraphRendererParameters for the new IncidenceGraph.
pub fn incidenceGraphCreated(m: *Module, incidence_graph: *IncidenceGraph) void {
    const igr: *IncidenceGraphRenderer = @alignCast(@fieldParentPtr("module", m));
    igr.parameters.put(igr.app_ctx.allocator, incidence_graph, IncidenceGraphRendererParameters.init()) catch |err| {
        std.debug.print("Failed to create IncidenceGraphRendererParameters for new IncidenceGraph: {}\n", .{err});
        return;
    };
}

/// Part of the Module interface.
/// Destroy the IncidenceGraphRendererParameters associated to the destroyed IncidenceGraph.
pub fn incidenceGraphDestroyed(m: *Module, incidence_graph: *IncidenceGraph) void {
    const igr: *IncidenceGraphRenderer = @alignCast(@fieldParentPtr("module", m));
    const p = igr.parameters.getPtr(incidence_graph) orelse return;
    p.deinit();
    _ = igr.parameters.remove(incidence_graph);
}

/// Part of the Module interface.
/// Update the IncidenceGraphRendererParameters when a standard data of the IncidenceGraph changes.
pub fn incidenceGraphStdDataChanged(
    m: *Module,
    incidence_graph: *IncidenceGraph,
    std_data: IncidenceGraphStdData,
) void {
    const igr: *IncidenceGraphRenderer = @alignCast(@fieldParentPtr("module", m));
    const p = igr.parameters.getPtr(incidence_graph) orelse return;
    switch (std_data) {
        .vertex_position => |maybe_vertex_position| {
            if (maybe_vertex_position) |vertex_position| {
                const position_vbo: VBO = igr.app_ctx.incidence_graph_store.dataVBO(vertex_position.gen());
                p.point_sphere_shader_parameters.setVertexAttribArray(.position, position_vbo, 0, 0);
                p.point_sphere_scalar_per_vertex_shader_parameters.setVertexAttribArray(.position, position_vbo, 0, 0);
                p.point_sphere_rgb_per_vertex_shader_parameters.setVertexAttribArray(.position, position_vbo, 0, 0);
                p.line_shader_parameters.setVertexAttribArray(.position, position_vbo, 0, 0);
                p.line_cylinder_shader_parameters.setVertexAttribArray(.position, position_vbo, 0, 0);
                p.tri_flat_shader_parameters.setVertexAttribArray(.position, position_vbo, 0, 0);
                p.tri_flat_scalar_per_vertex_shader_parameters.setVertexAttribArray(.position, position_vbo, 0, 0);
                p.tri_flat_rgb_per_vertex_shader_parameters.setVertexAttribArray(.position, position_vbo, 0, 0);
                p.tri_flat_scalar_per_face_shader_parameters.setVertexAttribArray(.position, position_vbo, 0, 0);
                p.tri_flat_rgb_per_face_shader_parameters.setVertexAttribArray(.position, position_vbo, 0, 0);
            } else {
                p.point_sphere_shader_parameters.unsetVertexAttribArray(.position);
                p.point_sphere_scalar_per_vertex_shader_parameters.unsetVertexAttribArray(.position);
                p.point_sphere_rgb_per_vertex_shader_parameters.unsetVertexAttribArray(.position);
                p.line_shader_parameters.unsetVertexAttribArray(.position);
                p.line_cylinder_shader_parameters.unsetVertexAttribArray(.position);
                p.tri_flat_shader_parameters.unsetVertexAttribArray(.position);
                p.tri_flat_scalar_per_vertex_shader_parameters.unsetVertexAttribArray(.position);
                p.tri_flat_rgb_per_vertex_shader_parameters.unsetVertexAttribArray(.position);
                p.tri_flat_scalar_per_face_shader_parameters.unsetVertexAttribArray(.position);
                p.tri_flat_rgb_per_face_shader_parameters.unsetVertexAttribArray(.position);
            }
        },
    }
}

const CompareScalarContext = struct {};
fn compareScalar(_: CompareScalarContext, a: f32, b: f32) std.math.Order {
    return std.math.order(a, b);
}

/// Part of the Module interface.
/// Check if the updated data is used here for coloring and update the associated min/max values.
pub fn incidenceGraphDataUpdated(
    m: *Module,
    incidence_graph: *IncidenceGraph,
    cell_type: IncidenceGraph.CellType,
    data_gen: *const DataGen,
) void {
    const igr: *IncidenceGraphRenderer = @alignCast(@fieldParentPtr("module", m));
    const p = igr.parameters.getPtr(incidence_graph) orelse return;
    switch (cell_type) {
        .vertex => {
            if (p.draw_vertices_color.vertex_scalar_data != null and
                p.draw_vertices_color.vertex_scalar_data.?.gen() == data_gen)
            {
                const min, const max = p.draw_vertices_color.vertex_scalar_data.?.data.finiteMinMaxValues(CompareScalarContext{}, compareScalar) orelse .{ std.math.floatMax(f32), -std.math.floatMax(f32) };
                p.point_sphere_scalar_per_vertex_shader_parameters.min_value = min;
                p.point_sphere_scalar_per_vertex_shader_parameters.max_value = max;
            }
            if (p.draw_faces_color.vertex_scalar_data != null and
                p.draw_faces_color.vertex_scalar_data.?.gen() == data_gen)
            {
                const min, const max = p.draw_faces_color.vertex_scalar_data.?.data.finiteMinMaxValues(CompareScalarContext{}, compareScalar) orelse .{ std.math.floatMax(f32), -std.math.floatMax(f32) };
                p.tri_flat_scalar_per_vertex_shader_parameters.min_value = min;
                p.tri_flat_scalar_per_vertex_shader_parameters.max_value = max;
            }
        },
        .face => {
            if (p.draw_faces_color.face_scalar_data != null and
                p.draw_faces_color.face_scalar_data.?.gen() == data_gen)
            {
                const min, const max = p.draw_faces_color.face_scalar_data.?.data.finiteMinMaxValues(CompareScalarContext{}, compareScalar) orelse .{ std.math.floatMax(f32), -std.math.floatMax(f32) };
                p.tri_flat_scalar_per_face_shader_parameters.min_value = min;
                p.tri_flat_scalar_per_face_shader_parameters.max_value = max;
            }
        },
        else => return, // Ignore other cell types
    }
}

fn setIncidenceGraphDrawVerticesColorData(
    igr: *IncidenceGraphRenderer,
    incidence_graph: *IncidenceGraph,
    comptime cell_type: IncidenceGraph.CellType,
    T: type,
    data: ?IncidenceGraph.CellData(cell_type, T),
) void {
    const p = igr.parameters.getPtr(incidence_graph) orelse return;
    switch (@typeInfo(T)) {
        .float => {
            var min: f32 = std.math.floatMax(f32);
            var max: f32 = -std.math.floatMax(f32);
            if (data) |d| {
                min, max = d.data.finiteMinMaxValues(CompareScalarContext{}, compareScalar) orelse .{ min, max };
            }
            switch (cell_type) {
                .vertex => {
                    p.draw_vertices_color.vertex_scalar_data = data;
                    if (p.draw_vertices_color.vertex_scalar_data) |scalar| {
                        const scalar_vbo = igr.app_ctx.incidence_graph_store.dataVBO(scalar.gen());
                        p.point_sphere_scalar_per_vertex_shader_parameters.setVertexAttribArray(.scalar, scalar_vbo, 0, 0);
                    } else {
                        p.point_sphere_scalar_per_vertex_shader_parameters.unsetVertexAttribArray(.scalar);
                    }
                    p.point_sphere_scalar_per_vertex_shader_parameters.min_value = min;
                    p.point_sphere_scalar_per_vertex_shader_parameters.max_value = max;
                },
                else => unreachable,
            }
        },
        .array => {
            if (@typeInfo(@typeInfo(T).array.child) != .float) {
                @compileError("IncidenceGraphRenderer bad vertex color data type");
            }
            switch (cell_type) {
                .vertex => {
                    p.draw_vertices_color.vertex_rgb_data = data;
                    if (p.draw_vertices_color.vertex_rgb_data) |rgb| {
                        const rgb_vbo = igr.app_ctx.incidence_graph_store.dataVBO(rgb.gen());
                        p.point_sphere_rgb_per_vertex_shader_parameters.setVertexAttribArray(.rgb, rgb_vbo, 0, 0);
                    } else {
                        p.point_sphere_rgb_per_vertex_shader_parameters.unsetVertexAttribArray(.rgb);
                    }
                },
                else => unreachable,
            }
        },
        else => @compileError("IncidenceGraphRenderer bad vertex color data type"),
    }
    igr.app_ctx.view.requestRedraw();
}

fn setIncidenceGraphDrawFacesColorData(
    igr: *IncidenceGraphRenderer,
    incidence_graph: *IncidenceGraph,
    comptime cell_type: IncidenceGraph.CellType,
    T: type,
    data: ?IncidenceGraph.CellData(cell_type, T),
) void {
    const p = igr.parameters.getPtr(incidence_graph) orelse return;
    switch (@typeInfo(T)) {
        .float => {
            var min: f32 = std.math.floatMax(f32);
            var max: f32 = -std.math.floatMax(f32);
            if (data) |d| {
                min, max = d.data.finiteMinMaxValues(CompareScalarContext{}, compareScalar) orelse .{ min, max };
            }
            switch (cell_type) {
                .vertex => {
                    p.draw_faces_color.vertex_scalar_data = data;
                    if (p.draw_faces_color.vertex_scalar_data) |scalar| {
                        const scalar_vbo = igr.app_ctx.incidence_graph_store.dataVBO(scalar.gen());
                        p.tri_flat_scalar_per_vertex_shader_parameters.setVertexAttribArray(.scalar, scalar_vbo, 0, 0);
                    } else {
                        p.tri_flat_scalar_per_vertex_shader_parameters.unsetVertexAttribArray(.scalar);
                    }
                    p.tri_flat_scalar_per_vertex_shader_parameters.min_value = min;
                    p.tri_flat_scalar_per_vertex_shader_parameters.max_value = max;
                },
                .face => {
                    p.draw_faces_color.face_scalar_data = data;
                    if (p.draw_faces_color.face_scalar_data) |scalar| {
                        const scalar_vbo = igr.app_ctx.incidence_graph_store.dataVBO(scalar.gen());
                        p.tri_flat_scalar_per_face_shader_parameters.face_scalar_buffer = scalar_vbo;
                    } else {
                        p.tri_flat_scalar_per_face_shader_parameters.face_scalar_buffer = null;
                    }
                    p.tri_flat_scalar_per_face_shader_parameters.min_value = min;
                    p.tri_flat_scalar_per_face_shader_parameters.max_value = max;
                },
                else => unreachable,
            }
        },
        .array => {
            if (@typeInfo(@typeInfo(T).array.child) != .float) {
                @compileError("IncidenceGraphRenderer bad color data type");
            }
            switch (cell_type) {
                .vertex => {
                    p.draw_faces_color.vertex_rgb_data = data;
                    if (p.draw_faces_color.vertex_rgb_data) |rgb| {
                        const rgb_vbo = igr.app_ctx.incidence_graph_store.dataVBO(rgb.gen());
                        p.tri_flat_rgb_per_vertex_shader_parameters.setVertexAttribArray(.rgb, rgb_vbo, 0, 0);
                    } else {
                        p.tri_flat_rgb_per_vertex_shader_parameters.unsetVertexAttribArray(.rgb);
                    }
                },
                .face => {
                    p.draw_faces_color.face_rgb_data = data;
                    if (p.draw_faces_color.face_rgb_data) |rgb| {
                        const rgb_vbo = igr.app_ctx.incidence_graph_store.dataVBO(rgb.gen());
                        p.tri_flat_rgb_per_face_shader_parameters.face_rgb_buffer = rgb_vbo;
                    } else {
                        p.tri_flat_rgb_per_face_shader_parameters.face_rgb_buffer = null;
                    }
                },
                else => unreachable,
            }
        },
        else => @compileError("IncidenceGraphRenderer bad color data type"),
    }
    igr.app_ctx.view.requestRedraw();
}

/// Part of the Module interface.
/// Render all IncidenceGraphs with their IncidenceGraphRendererParameters and the given view and projection matrices.
pub fn draw(m: *Module, view_matrix: Mat4f, projection_matrix: Mat4f) void {
    const igr: *IncidenceGraphRenderer = @alignCast(@fieldParentPtr("module", m));
    var ig_it = igr.app_ctx.incidence_graph_store.incidence_graphs.iterator();
    while (ig_it.next()) |entry| {
        const ig = entry.value_ptr.*;
        const info = igr.app_ctx.incidence_graph_store.incidenceGraphInfo(ig);
        const p = igr.parameters.getPtr(ig).?;
        if (!(p.draw_faces or p.draw_edges or p.draw_vertices)) continue;
        const vertex_position = info.std_datas.vertex_position orelse continue;
        igr.app_ctx.incidence_graph_store.syncDataVBO(.vertex, Vec3f, vertex_position);
        if (p.draw_faces) faces: {
            switch (p.draw_faces_color.defined_on) {
                .global => {},
                .vertex => switch (p.draw_faces_color.type) {
                    .scalar => {
                        const s = p.draw_faces_color.vertex_scalar_data orelse break :faces;
                        igr.app_ctx.incidence_graph_store.syncDataVBO(.vertex, f32, s);
                    },
                    .rgb => {
                        const rgb = p.draw_faces_color.vertex_rgb_data orelse break :faces;
                        igr.app_ctx.incidence_graph_store.syncDataVBO(.vertex, Vec3f, rgb);
                    },
                },
                .face => switch (p.draw_faces_color.type) {
                    .scalar => {
                        const s = p.draw_faces_color.face_scalar_data orelse break :faces;
                        igr.app_ctx.incidence_graph_store.syncDataVBO(.face, f32, s);
                    },
                    .rgb => {
                        const rgb = p.draw_faces_color.face_rgb_data orelse break :faces;
                        igr.app_ctx.incidence_graph_store.syncDataVBO(.face, Vec3f, rgb);
                    },
                },
            }
            const triangles_ibo = igr.app_ctx.incidence_graph_store.primitiveIBO(ig, .triangles);
            gl.Enable(gl.POLYGON_OFFSET_FILL);
            defer gl.Disable(gl.POLYGON_OFFSET_FILL);
            gl.PolygonOffset(1.0, 1.0);
            switch (p.draw_faces_color.defined_on) {
                .global => {
                    p.tri_flat_shader_parameters.model_view_matrix = @bitCast(view_matrix);
                    p.tri_flat_shader_parameters.projection_matrix = @bitCast(projection_matrix);
                    p.tri_flat_shader_parameters.draw(triangles_ibo);
                },
                .vertex => {
                    switch (p.draw_faces_color.type) {
                        .scalar => {
                            p.tri_flat_scalar_per_vertex_shader_parameters.model_view_matrix = @bitCast(view_matrix);
                            p.tri_flat_scalar_per_vertex_shader_parameters.projection_matrix = @bitCast(projection_matrix);
                            p.tri_flat_scalar_per_vertex_shader_parameters.draw(triangles_ibo);
                        },
                        .rgb => {
                            p.tri_flat_rgb_per_vertex_shader_parameters.model_view_matrix = @bitCast(view_matrix);
                            p.tri_flat_rgb_per_vertex_shader_parameters.projection_matrix = @bitCast(projection_matrix);
                            p.tri_flat_rgb_per_vertex_shader_parameters.draw(triangles_ibo);
                        },
                    }
                },
                .face => {
                    switch (p.draw_faces_color.type) {
                        .scalar => {
                            p.tri_flat_scalar_per_face_shader_parameters.model_view_matrix = @bitCast(view_matrix);
                            p.tri_flat_scalar_per_face_shader_parameters.projection_matrix = @bitCast(projection_matrix);
                            p.tri_flat_scalar_per_face_shader_parameters.draw(triangles_ibo);
                        },
                        .rgb => {
                            p.tri_flat_rgb_per_face_shader_parameters.model_view_matrix = @bitCast(view_matrix);
                            p.tri_flat_rgb_per_face_shader_parameters.projection_matrix = @bitCast(projection_matrix);
                            p.tri_flat_rgb_per_face_shader_parameters.draw(triangles_ibo);
                        },
                    }
                },
            }
        }
        if (p.draw_edges) {
            const lines_ibo = igr.app_ctx.incidence_graph_store.primitiveIBO(ig, .lines);
            if (p.draw_edges_as_cylinders) {
                gl.Enable(gl.CULL_FACE);
                gl.CullFace(gl.BACK);
                p.line_cylinder_shader_parameters.model_view_matrix = @bitCast(view_matrix);
                p.line_cylinder_shader_parameters.projection_matrix = @bitCast(projection_matrix);
                p.line_cylinder_shader_parameters.draw(lines_ibo);
                gl.Disable(gl.CULL_FACE);
            } else {
                p.line_shader_parameters.model_view_matrix = @bitCast(view_matrix);
                p.line_shader_parameters.projection_matrix = @bitCast(projection_matrix);
                p.line_shader_parameters.viewport_size = .{
                    @floatFromInt(igr.app_ctx.view.width),
                    @floatFromInt(igr.app_ctx.view.height),
                };
                p.line_shader_parameters.draw(lines_ibo);
            }
        }
        if (p.draw_vertices) vertices: {
            switch (p.draw_vertices_color.defined_on) {
                .global => {},
                .vertex => switch (p.draw_vertices_color.type) {
                    .scalar => {
                        const s = p.draw_vertices_color.vertex_scalar_data orelse break :vertices;
                        igr.app_ctx.incidence_graph_store.syncDataVBO(.vertex, f32, s);
                    },
                    .rgb => {
                        const rgb = p.draw_vertices_color.vertex_rgb_data orelse break :vertices;
                        igr.app_ctx.incidence_graph_store.syncDataVBO(.vertex, Vec3f, rgb);
                    },
                },
                else => unreachable,
            }
            const points_ibo = igr.app_ctx.incidence_graph_store.primitiveIBO(ig, .points);
            switch (p.draw_vertices_color.defined_on) {
                .global => {
                    p.point_sphere_shader_parameters.model_view_matrix = @bitCast(view_matrix);
                    p.point_sphere_shader_parameters.projection_matrix = @bitCast(projection_matrix);
                    p.point_sphere_shader_parameters.draw(points_ibo);
                },
                .vertex => {
                    switch (p.draw_vertices_color.type) {
                        .scalar => {
                            p.point_sphere_scalar_per_vertex_shader_parameters.model_view_matrix = @bitCast(view_matrix);
                            p.point_sphere_scalar_per_vertex_shader_parameters.projection_matrix = @bitCast(projection_matrix);
                            p.point_sphere_scalar_per_vertex_shader_parameters.draw(points_ibo);
                        },
                        .rgb => {
                            p.point_sphere_rgb_per_vertex_shader_parameters.model_view_matrix = @bitCast(view_matrix);
                            p.point_sphere_rgb_per_vertex_shader_parameters.projection_matrix = @bitCast(projection_matrix);
                            p.point_sphere_rgb_per_vertex_shader_parameters.draw(points_ibo);
                        },
                    }
                },
                else => unreachable,
            }
        }
    }
}

/// Part of the Module interface.
/// Show a UI panel to control the IncidenceGraphRendererParameters of the selected IncidenceGraph.
pub fn rightPanel(m: *Module) void {
    const igr: *IncidenceGraphRenderer = @alignCast(@fieldParentPtr("module", m));

    assert(igr.app_ctx.selected_model.modelType() == .incidence_graph);
    const ig = igr.app_ctx.selected_model.incidence_graph;

    const style = c.ImGui_GetStyle();

    c.ImGui_PushItemWidth(c.ImGui_GetWindowWidth() - style.*.ItemSpacing.x * 2);
    defer c.ImGui_PopItemWidth();

    const p = igr.parameters.getPtr(ig).?;

    c.ImGui_SeparatorText("Vertices");
    if (c.ImGui_Checkbox("draw vertices", &p.draw_vertices)) {
        igr.app_ctx.view.requestRedraw();
    }
    if (p.draw_vertices) {
        c.ImGui_Text("Size");
        c.ImGui_PushID("DrawVerticesSize");
        if (c.ImGui_SliderFloatEx("", &p.point_sphere_shader_parameters.sphere_radius, 0.0001, 0.1, "%.4f", c.ImGuiSliderFlags_Logarithmic)) {
            // sync value to other point sphere shaders
            p.point_sphere_scalar_per_vertex_shader_parameters.sphere_radius = p.point_sphere_shader_parameters.sphere_radius;
            p.point_sphere_rgb_per_vertex_shader_parameters.sphere_radius = p.point_sphere_shader_parameters.sphere_radius;
            igr.app_ctx.view.requestRedraw();
        }
        c.ImGui_PopID();
        c.ImGui_Text("Color");
        {
            c.ImGui_BeginGroup();
            defer c.ImGui_EndGroup();
            if (c.ImGui_RadioButton("Global##DrawVerticesColorGlobal", p.draw_vertices_color.defined_on == .global)) {
                p.draw_vertices_color.defined_on = .global;
                igr.app_ctx.view.requestRedraw();
            }
            c.ImGui_SameLine();
            if (c.ImGui_RadioButton("Per vertex##DrawVerticesColorPerVertex", p.draw_vertices_color.defined_on == .vertex)) {
                p.draw_vertices_color.defined_on = .vertex;
                igr.app_ctx.view.requestRedraw();
            }
        }
        switch (p.draw_vertices_color.defined_on) {
            .global => {
                if (c.ImGui_ColorEdit3("Global color##DrawVerticesColorGlobalEdit", &p.point_sphere_shader_parameters.sphere_color, c.ImGuiColorEditFlags_NoInputs)) {
                    igr.app_ctx.view.requestRedraw();
                }
            },
            .vertex => {
                {
                    c.ImGui_BeginGroup();
                    defer c.ImGui_EndGroup();
                    if (c.ImGui_RadioButton("Scalar##DrawVerticesColorVertexScalar", p.draw_vertices_color.type == .scalar)) {
                        p.draw_vertices_color.type = .scalar;
                        igr.app_ctx.view.requestRedraw();
                    }
                    c.ImGui_SameLine();
                    if (c.ImGui_RadioButton("RGB##DrawVerticesColorVertexRGB", p.draw_vertices_color.type == .rgb)) {
                        p.draw_vertices_color.type = .rgb;
                        igr.app_ctx.view.requestRedraw();
                    }
                }
                c.ImGui_PushID("DrawVerticesColorVertexData");
                switch (p.draw_vertices_color.type) {
                    .scalar => {
                        switch (imgui_utils.incidenceGraphCellDataComboBox(ig, .vertex, f32, p.draw_vertices_color.vertex_scalar_data)) {
                            .unchanged => {},
                            .cleared => igr.setIncidenceGraphDrawVerticesColorData(ig, .vertex, f32, null),
                            .changed => |data| igr.setIncidenceGraphDrawVerticesColorData(ig, .vertex, f32, data),
                        }
                        if (p.draw_vertices_color.vertex_scalar_data != null) {
                            imgui_utils.scalarRangeText(
                                p.point_sphere_scalar_per_vertex_shader_parameters.min_value,
                                p.point_sphere_scalar_per_vertex_shader_parameters.max_value,
                            );
                        }
                    },
                    .rgb => switch (imgui_utils.incidenceGraphCellDataComboBox(ig, .vertex, Vec3f, p.draw_vertices_color.vertex_rgb_data)) {
                        .unchanged => {},
                        .cleared => igr.setIncidenceGraphDrawVerticesColorData(ig, .vertex, Vec3f, null),
                        .changed => |data| igr.setIncidenceGraphDrawVerticesColorData(ig, .vertex, Vec3f, data),
                    },
                }
                c.ImGui_PopID();
            },
            else => unreachable,
        }
    }

    c.ImGui_SeparatorText("Edges");
    if (c.ImGui_Checkbox("draw edges", &p.draw_edges)) {
        igr.app_ctx.view.requestRedraw();
    }
    if (p.draw_edges) {
        if (c.ImGui_Checkbox("draw edges as cylinders", &p.draw_edges_as_cylinders)) {
            igr.app_ctx.view.requestRedraw();
        }
        if (p.draw_edges_as_cylinders) {
            c.ImGui_Text("Width (world)");
            c.ImGui_PushID("DrawEdgesWidth");
            if (c.ImGui_SliderFloatEx("", &p.line_cylinder_shader_parameters.cylinder_radius, 0.0001, 0.1, "%.4f", c.ImGuiSliderFlags_Logarithmic)) {
                igr.app_ctx.view.requestRedraw();
            }
            c.ImGui_PopID();
        } else {
            c.ImGui_Text("Width (screen)");
            c.ImGui_PushID("DrawEdgesWidth");
            if (c.ImGui_SliderFloatEx("", &p.line_shader_parameters.line_width, 0.1, 5.0, "%.1f", c.ImGuiSliderFlags_None)) {
                igr.app_ctx.view.requestRedraw();
            }
            c.ImGui_PopID();
        }
        if (c.ImGui_ColorEdit4("Global color##DrawEdgesColorGlobalEdit", &p.line_cylinder_shader_parameters.cylinder_color, c.ImGuiColorEditFlags_NoInputs)) {
            p.line_shader_parameters.line_color = p.line_cylinder_shader_parameters.cylinder_color;
            igr.app_ctx.view.requestRedraw();
        }
    }

    c.ImGui_SeparatorText("Faces");
    if (c.ImGui_Checkbox("draw faces", &p.draw_faces)) {
        igr.app_ctx.view.requestRedraw();
    }
    if (p.draw_faces) {
        c.ImGui_Text("Color");
        {
            c.ImGui_BeginGroup();
            defer c.ImGui_EndGroup();
            if (c.ImGui_RadioButton("Global##DrawFacesColorGlobal", p.draw_faces_color.defined_on == .global)) {
                p.draw_faces_color.defined_on = .global;
                igr.app_ctx.view.requestRedraw();
            }
            c.ImGui_SameLine();
            if (c.ImGui_RadioButton("Per vertex##DrawFacesColorPerVertex", p.draw_faces_color.defined_on == .vertex)) {
                p.draw_faces_color.defined_on = .vertex;
                igr.app_ctx.view.requestRedraw();
            }
            c.ImGui_SameLine();
            if (c.ImGui_RadioButton("Per face##DrawFacesColorPerFace", p.draw_faces_color.defined_on == .face)) {
                p.draw_faces_color.defined_on = .face;
                igr.app_ctx.view.requestRedraw();
            }
        }
        switch (p.draw_faces_color.defined_on) {
            .global => {
                if (c.ImGui_ColorEdit4("Global color##DrawFacesColorGlobalEdit", &p.tri_flat_shader_parameters.vertex_color, c.ImGuiColorEditFlags_NoInputs)) {
                    igr.app_ctx.view.requestRedraw();
                }
            },
            .vertex => {
                {
                    c.ImGui_BeginGroup();
                    defer c.ImGui_EndGroup();
                    if (c.ImGui_RadioButton("Scalar##DrawFacesColorVertexScalar", p.draw_faces_color.type == .scalar)) {
                        p.draw_faces_color.type = .scalar;
                        igr.app_ctx.view.requestRedraw();
                    }
                    c.ImGui_SameLine();
                    if (c.ImGui_RadioButton("RGB##DrawFacesColorVertexRGB", p.draw_faces_color.type == .rgb)) {
                        p.draw_faces_color.type = .rgb;
                        igr.app_ctx.view.requestRedraw();
                    }
                }
                c.ImGui_PushID("DrawFacesColorVertexData");
                switch (p.draw_faces_color.type) {
                    .scalar => {
                        switch (imgui_utils.incidenceGraphCellDataComboBox(ig, .vertex, f32, p.draw_faces_color.vertex_scalar_data)) {
                            .unchanged => {},
                            .cleared => igr.setIncidenceGraphDrawFacesColorData(ig, .vertex, f32, null),
                            .changed => |data| igr.setIncidenceGraphDrawFacesColorData(ig, .vertex, f32, data),
                        }
                        if (p.draw_faces_color.vertex_scalar_data != null) {
                            imgui_utils.scalarRangeText(
                                p.tri_flat_scalar_per_vertex_shader_parameters.min_value,
                                p.tri_flat_scalar_per_vertex_shader_parameters.max_value,
                            );
                        }
                        if (c.ImGui_Checkbox("Draw isolines", &p.tri_flat_scalar_per_vertex_shader_parameters.draw_isolines)) {
                            igr.app_ctx.view.requestRedraw();
                        }
                        c.ImGui_Text("Nb isolines");
                        c.ImGui_PushID("NbIsolines");
                        if (c.ImGui_SliderInt("", &p.tri_flat_scalar_per_vertex_shader_parameters.nb_isolines, 1, 100)) {
                            igr.app_ctx.view.requestRedraw();
                        }
                        c.ImGui_PopID();
                    },
                    .rgb => switch (imgui_utils.incidenceGraphCellDataComboBox(ig, .vertex, Vec3f, p.draw_faces_color.vertex_rgb_data)) {
                        .unchanged => {},
                        .cleared => igr.setIncidenceGraphDrawFacesColorData(ig, .vertex, Vec3f, null),
                        .changed => |data| igr.setIncidenceGraphDrawFacesColorData(ig, .vertex, Vec3f, data),
                    },
                }
                c.ImGui_PopID();
            },
            .face => {
                {
                    c.ImGui_BeginGroup();
                    defer c.ImGui_EndGroup();
                    if (c.ImGui_RadioButton("Scalar##DrawFacesColorFaceScalar", p.draw_faces_color.type == .scalar)) {
                        p.draw_faces_color.type = .scalar;
                        igr.app_ctx.view.requestRedraw();
                    }
                    c.ImGui_SameLine();
                    if (c.ImGui_RadioButton("RGB##DrawFacesColorFaceRGB", p.draw_faces_color.type == .rgb)) {
                        p.draw_faces_color.type = .rgb;
                        igr.app_ctx.view.requestRedraw();
                    }
                }
                c.ImGui_PushID("DrawFacesColorFaceData");
                switch (p.draw_faces_color.type) {
                    .scalar => {
                        switch (imgui_utils.incidenceGraphCellDataComboBox(ig, .face, f32, p.draw_faces_color.face_scalar_data)) {
                            .unchanged => {},
                            .cleared => igr.setIncidenceGraphDrawFacesColorData(ig, .face, f32, null),
                            .changed => |data| igr.setIncidenceGraphDrawFacesColorData(ig, .face, f32, data),
                        }
                        if (p.draw_faces_color.face_scalar_data != null) {
                            imgui_utils.scalarRangeText(
                                p.tri_flat_scalar_per_face_shader_parameters.min_value,
                                p.tri_flat_scalar_per_face_shader_parameters.max_value,
                            );
                        }
                    },
                    .rgb => switch (imgui_utils.incidenceGraphCellDataComboBox(ig, .face, Vec3f, p.draw_faces_color.face_rgb_data)) {
                        .unchanged => {},
                        .cleared => igr.setIncidenceGraphDrawFacesColorData(ig, .face, Vec3f, null),
                        .changed => |data| igr.setIncidenceGraphDrawFacesColorData(ig, .face, Vec3f, data),
                    },
                }
                c.ImGui_PopID();
            },
        }
    }
}
