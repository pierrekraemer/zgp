const SurfaceMeshScalarField = @This();

const std = @import("std");
const assert = std.debug.assert;
const gl = @import("gl");

const c = @import("c");
const imgui_utils = @import("../ui/imgui.zig");
const zgp_log = std.log.scoped(.zgp);

const AppContext = @import("../AppContext.zig");
const Module = @import("Module.zig");
const SurfaceMesh = @import("../models/surface/SurfaceMesh.zig");
const SurfaceMeshStdData = @import("../models/SurfaceMeshStore.zig").SurfaceMeshStdData;
const DataGen = @import("../utils/data.zig").DataGen;

const PointSphere = @import("../rendering/shaders/point_sphere/PointSphere.zig");
const VBO = @import("../rendering/VBO.zig");
const IBO = @import("../rendering/IBO.zig");

const vec = @import("../geometry/vec.zig");
const Vec3f = vec.Vec3f;
const Vec4f = vec.Vec4f;
const mat = @import("../geometry/mat.zig");
const Mat4f = mat.Mat4f;

const color = @import("../utils/color.zig");
const scalar_field = @import("../models/surface/scalar_field.zig");
const selection = @import("../models/surface/selection.zig");

const min_brush_radius: f32 = 0.0005;
const max_brush_radius: f32 = 1.0;

const BrushAction = enum {
    increase,
    decrease,
};

const CompareScalarContext = struct {};
fn compareScalar(_: CompareScalarContext, a: f32, b: f32) std.math.Order {
    return std.math.order(a, b);
}

const ScalarFieldData = struct {
    point_sphere_shader_parameters: PointSphere.Parameters,
    sel_ctx: selection.WithinSphereSelectionContext = .{},

    selected_scalar_field: ?SurfaceMesh.VertexData(f32) = null,
    selected_min: f32 = std.math.floatMax(f32),
    selected_max: f32 = -std.math.floatMax(f32),

    initial_value: f32 = 0.0,
    brush_radius: f32 = 0.05,
    brush_magnitude: f32 = 0.1,
    decay_profile: scalar_field.DecayProfile = .smooth,
    brush_decay: f32 = 1.0,

    pub fn init() ScalarFieldData {
        var p = PointSphere.Parameters.init();
        p.sphere_color = .{ 0.0, 1.0, 0.0, 0.45 };
        return .{
            .point_sphere_shader_parameters = p,
        };
    }

    pub fn deinit(sfd: *ScalarFieldData) void {
        sfd.sel_ctx.deinit();
        sfd.point_sphere_shader_parameters.deinit();
    }

    fn updateSelectedRange(sfd: *ScalarFieldData) void {
        const field = sfd.selected_scalar_field orelse {
            sfd.selected_min = std.math.floatMax(f32);
            sfd.selected_max = -std.math.floatMax(f32);
            return;
        };
        const min_val, const max_val = field.data.finiteMinMaxValues(CompareScalarContext{}, compareScalar) orelse
            .{ std.math.floatMax(f32), -std.math.floatMax(f32) };
        sfd.selected_min = min_val;
        sfd.selected_max = max_val;
    }
};

app_ctx: *AppContext = undefined,
module: Module = .{
    .name = "Surface Mesh Scalar Field",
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
surface_meshes_data: std.AutoHashMapUnmanaged(*SurfaceMesh, *ScalarFieldData) = .empty,

editing: bool = false,
hovered_vertex: ?SurfaceMesh.Vertex = null,
hovered_vertex_ibo: IBO = undefined,

/// Modules are default-constructed in AppContext init function, and then initialized in AppContext wireUp function.
pub fn init(smsf: *SurfaceMeshScalarField, app_ctx: *AppContext) !void {
    smsf.app_ctx = app_ctx;
    try app_ctx.surface_mesh_store.addListener(&smsf.module);
    smsf.hovered_vertex_ibo = .init();
}

pub fn deinit(smsf: *SurfaceMeshScalarField) void {
    var it = smsf.surface_meshes_data.valueIterator();
    while (it.next()) |sfd_ptr| {
        const sfd = sfd_ptr.*;
        sfd.deinit();
        smsf.app_ctx.allocator.destroy(sfd);
    }
    smsf.surface_meshes_data.deinit(smsf.app_ctx.allocator);
    smsf.hovered_vertex_ibo.deinit();
    smsf.app_ctx.surface_mesh_store.removeListener(&smsf.module);
}

fn resetHoverState(smsf: *SurfaceMeshScalarField) void {
    smsf.editing = false;
    smsf.hovered_vertex = null;
    smsf.hovered_vertex_ibo.fillFromIndexSlice(&.{}, &.{});
}

fn updateHoveredVertex(smsf: *SurfaceMeshScalarField, sm: *SurfaceMesh, mouse_x: f32, mouse_y: f32) void {
    const info = smsf.app_ctx.surface_mesh_store.surfaceMeshInfo(sm);
    if (!info.bvh.initialized) {
        smsf.hovered_vertex = null;
        smsf.hovered_vertex_ibo.fillFromIndexSlice(&.{}, &.{});
        return;
    }

    const ray = smsf.app_ctx.view.viewToWorldRay(mouse_x, mouse_y);
    smsf.hovered_vertex = info.bvh.intersectedVertex(ray);
    if (smsf.hovered_vertex) |v| {
        smsf.hovered_vertex_ibo.fillFromSurfaceMeshCellSlice(sm, &[_]SurfaceMesh.Vertex{v}, smsf.app_ctx.allocator) catch |err| {
            zgp_log.err("Failed to fill scalar field hover vertex IBO: {}", .{err});
            smsf.hovered_vertex = null;
            smsf.hovered_vertex_ibo.fillFromIndexSlice(&.{}, &.{});
        };
    } else {
        smsf.hovered_vertex_ibo.fillFromIndexSlice(&.{}, &.{});
    }
}

fn applyBrushAtHoveredVertex(smsf: *SurfaceMeshScalarField, sm: *SurfaceMesh, sfd: *ScalarFieldData) void {
    const v = smsf.hovered_vertex orelse return;
    const sm_store = &smsf.app_ctx.surface_mesh_store;
    const info = sm_store.surfaceMeshInfo(sm);
    const vertex_position = info.std_datas.vertex_position orelse return;
    var selected_field = sfd.selected_scalar_field orelse return;

    const mod_state = c.SDL_GetModState();
    const action: BrushAction = if (mod_state & c.SDL_KMOD_SHIFT != 0) .decrease else .increase;
    const sign: f32 = switch (action) {
        .increase => 1.0,
        .decrease => -1.0,
    };
    const delta = sign * sfd.brush_magnitude;

    if (!sfd.sel_ctx.initialized) {
        sfd.sel_ctx.init(sm, vertex_position) catch |err| {
            zgp_log.err("Failed to initialize selection context: {}", .{err});
            return;
        };
    } else {
        sfd.sel_ctx.vertex_position = vertex_position;
    }

    scalar_field.addWithinSphereAroundVertex(
        &sfd.sel_ctx,
        v,
        sfd.brush_radius,
        delta,
        sfd.decay_profile,
        sfd.brush_decay,
        &selected_field,
    ) catch |err| {
        zgp_log.err("Failed to apply scalar field brush: {}", .{err});
        return;
    };

    sm_store.surfaceMeshDataUpdated(sm, .vertex, f32, selected_field);
    smsf.app_ctx.view.requestRedraw();
}

/// Part of the Module interface.
/// Create and store a ScalarFieldData for the created SurfaceMesh.
pub fn surfaceMeshCreated(m: *Module, surface_mesh: *SurfaceMesh) void {
    const smsf: *SurfaceMeshScalarField = @alignCast(@fieldParentPtr("module", m));
    const sfd = smsf.app_ctx.allocator.create(ScalarFieldData) catch |err| {
        zgp_log.err("Failed to allocate ScalarFieldData for new SurfaceMesh: {}", .{err});
        return;
    };
    sfd.* = ScalarFieldData.init();
    smsf.surface_meshes_data.put(smsf.app_ctx.allocator, surface_mesh, sfd) catch |err| {
        sfd.deinit();
        smsf.app_ctx.allocator.destroy(sfd);
        zgp_log.err("Failed to store ScalarFieldData for new SurfaceMesh: {}", .{err});
        return;
    };
}

/// Part of the Module interface.
/// Remove the ScalarFieldData associated to the destroyed SurfaceMesh.
pub fn surfaceMeshDestroyed(m: *Module, surface_mesh: *SurfaceMesh) void {
    const smsf: *SurfaceMeshScalarField = @alignCast(@fieldParentPtr("module", m));
    if (smsf.app_ctx.selected_model.modelType() != .surface_mesh or
        smsf.app_ctx.selected_model.surface_mesh == surface_mesh)
    {
        smsf.resetHoverState();
    }
    if (smsf.surface_meshes_data.fetchRemove(surface_mesh)) |kv| {
        kv.value.deinit();
        smsf.app_ctx.allocator.destroy(kv.value);
    }
}

/// Part of the Module interface.
/// Clear hover state and reset cached selection context when topology changes.
pub fn surfaceMeshConnectivityUpdated(m: *Module, surface_mesh: *SurfaceMesh) void {
    const smsf: *SurfaceMeshScalarField = @alignCast(@fieldParentPtr("module", m));
    if (smsf.surface_meshes_data.get(surface_mesh)) |sfd| {
        sfd.sel_ctx.deinit();
    }
    if (smsf.app_ctx.selected_model.modelType() == .surface_mesh and
        smsf.app_ctx.selected_model.surface_mesh == surface_mesh)
    {
        smsf.resetHoverState();
    }
}

/// Part of the Module interface.
/// Update the brush preview shader's position VBO and selection context when vertex_position changes.
pub fn surfaceMeshStdDataChanged(
    m: *Module,
    surface_mesh: *SurfaceMesh,
    std_data: SurfaceMeshStdData,
) void {
    const smsf: *SurfaceMeshScalarField = @alignCast(@fieldParentPtr("module", m));
    const sfd = smsf.surface_meshes_data.get(surface_mesh) orelse return;
    switch (std_data) {
        .vertex_position => |maybe_vertex_position| {
            if (maybe_vertex_position) |vertex_position| {
                const position_vbo: VBO = smsf.app_ctx.surface_mesh_store.dataVBO(vertex_position.gen());
                sfd.point_sphere_shader_parameters.setVertexAttribArray(.position, position_vbo, 0, 0);
                if (sfd.sel_ctx.initialized) {
                    sfd.sel_ctx.vertex_position = vertex_position;
                }
            } else {
                sfd.point_sphere_shader_parameters.unsetVertexAttribArray(.position);
                sfd.sel_ctx.deinit();
            }
        },
        else => {},
    }
}

/// Part of the Module interface.
/// Keep cached min/max range in sync when the selected scalar field is updated.
pub fn surfaceMeshDataUpdated(
    m: *Module,
    surface_mesh: *SurfaceMesh,
    cell_type: SurfaceMesh.CellType,
    data_gen: *const DataGen,
) void {
    if (cell_type != .vertex) return;
    const smsf: *SurfaceMeshScalarField = @alignCast(@fieldParentPtr("module", m));
    const sfd = smsf.surface_meshes_data.get(surface_mesh) orelse return;
    if (sfd.selected_scalar_field) |field| {
        if (field.gen() == data_gen) {
            sfd.updateSelectedRange();
        }
    }
}

/// Part of the Module interface.
pub fn selectedModelChanged(m: *Module) void {
    const smsf: *SurfaceMeshScalarField = @alignCast(@fieldParentPtr("module", m));
    smsf.resetHoverState();
}

/// Part of the Module interface.
/// Draw only the translucent brush sphere preview while editing.
pub fn draw(m: *Module, view_matrix: Mat4f, projection_matrix: Mat4f) void {
    const smsf: *SurfaceMeshScalarField = @alignCast(@fieldParentPtr("module", m));
    if (!smsf.editing or smsf.hovered_vertex == null or smsf.hovered_vertex_ibo.nb_indices == 0) return;
    if (smsf.app_ctx.selected_model.modelType() != .surface_mesh) return;

    const sm = smsf.app_ctx.selected_model.surface_mesh;
    const sfd = smsf.surface_meshes_data.get(sm) orelse return;
    if (sfd.selected_scalar_field == null) return;

    const sm_store = &smsf.app_ctx.surface_mesh_store;
    const vertex_position = sm_store.surfaceMeshInfo(sm).std_datas.vertex_position orelse return;
    sm_store.syncDataVBO(.vertex, Vec3f, vertex_position);

    const mod_state = c.SDL_GetModState();
    const action: BrushAction = if (mod_state & c.SDL_KMOD_SHIFT != 0) .decrease else .increase;
    const sphere_color: Vec4f = switch (action) {
        .increase => .{ 0.0, 1.0, 0.0, 0.45 },
        .decrease => blk: {
            const opposite = color.perceptualOppositeRGB(.{ 0.0, 1.0, 0.0 });
            break :blk .{ opposite[0], opposite[1], opposite[2], 0.55 };
        },
    };

    sfd.point_sphere_shader_parameters.sphere_radius = sfd.brush_radius;
    sfd.point_sphere_shader_parameters.sphere_color = sphere_color;
    sfd.point_sphere_shader_parameters.model_view_matrix = @bitCast(view_matrix);
    sfd.point_sphere_shader_parameters.projection_matrix = @bitCast(projection_matrix);

    gl.Enable(gl.BLEND);
    gl.BlendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA);
    sfd.point_sphere_shader_parameters.draw(smsf.hovered_vertex_ibo);
    gl.Disable(gl.BLEND);
}

/// Part of the Module interface.
/// Handle interactive brush editing of the selected scalar field.
pub fn sdlEvent(m: *Module, event: *const c.SDL_Event) bool {
    const smsf: *SurfaceMeshScalarField = @alignCast(@fieldParentPtr("module", m));
    const view = &smsf.app_ctx.view;

    assert(smsf.app_ctx.selected_model.modelType() == .surface_mesh);
    const sm = smsf.app_ctx.selected_model.surface_mesh;
    const sfd = smsf.surface_meshes_data.get(sm) orelse return false;

    if (sfd.selected_scalar_field == null) {
        if (smsf.editing) {
            smsf.resetHoverState();
            view.requestRedraw();
        }
        return false;
    }

    return switch (event.type) {
        c.SDL_EVENT_KEY_DOWN => blk: {
            switch (event.key.key) {
                c.SDLK_F => {
                    if (!smsf.editing) {
                        smsf.editing = true;
                        var mx: f32 = 0.0;
                        var my: f32 = 0.0;
                        _ = c.SDL_GetMouseState(&mx, &my);
                        smsf.updateHoveredVertex(sm, mx, my);
                        view.requestRedraw();
                    }
                    break :blk true;
                },
                c.SDLK_LSHIFT, c.SDLK_RSHIFT => {
                    if (smsf.editing) {
                        view.requestRedraw();
                    }
                },
                else => {},
            }
            break :blk false;
        },
        c.SDL_EVENT_KEY_UP => blk: {
            switch (event.key.key) {
                c.SDLK_F => {
                    if (smsf.editing) {
                        smsf.resetHoverState();
                        view.requestRedraw();
                    }
                    break :blk true;
                },
                c.SDLK_LSHIFT, c.SDLK_RSHIFT => {
                    if (smsf.editing) {
                        view.requestRedraw();
                    }
                },
                else => {},
            }
            break :blk false;
        },
        c.SDL_EVENT_MOUSE_MOTION => blk: {
            if (!smsf.editing) break :blk false;
            const prev_hovered = smsf.hovered_vertex;
            smsf.updateHoveredVertex(sm, event.motion.x, event.motion.y);
            if ((event.motion.state & c.SDL_BUTTON_LMASK) != 0) {
                if (smsf.hovered_vertex) |curr| {
                    const changed = if (prev_hovered) |prev| prev.index != curr.index else true;
                    if (changed) {
                        smsf.applyBrushAtHoveredVertex(sm, sfd);
                    }
                }
            }
            view.requestRedraw();
            break :blk true;
        },
        c.SDL_EVENT_MOUSE_BUTTON_DOWN => blk: {
            if (!smsf.editing or event.button.button != c.SDL_BUTTON_LEFT) break :blk false;
            if (smsf.hovered_vertex != null) {
                smsf.applyBrushAtHoveredVertex(sm, sfd);
            }
            break :blk true;
        },
        c.SDL_EVENT_MOUSE_WHEEL => blk: {
            if (!smsf.editing) break :blk false;
            sfd.brush_radius = std.math.clamp(
                sfd.brush_radius * std.math.pow(f32, 1.1, event.wheel.y),
                min_brush_radius,
                max_brush_radius,
            );
            view.requestRedraw();
            break :blk true;
        },
        else => false,
    };
}

/// Part of the Module interface.
/// Show a UI panel to create, select, and configure brush editing for vertex f32 scalar fields.
pub fn rightPanel(m: *Module) void {
    const smsf: *SurfaceMeshScalarField = @alignCast(@fieldParentPtr("module", m));
    const sm_store = &smsf.app_ctx.surface_mesh_store;

    assert(smsf.app_ctx.selected_model.modelType() == .surface_mesh);
    const sm = smsf.app_ctx.selected_model.surface_mesh;
    const info = sm_store.surfaceMeshInfo(sm);
    const sfd = smsf.surface_meshes_data.get(sm) orelse return;

    const UiData = struct {
        var data_name_buf: [64]u8 = @splat(0);
        var create_error_msg: ?[:0]const u8 = null;
        var last_mesh: ?*SurfaceMesh = null;
    };

    if (UiData.last_mesh != sm) {
        UiData.last_mesh = sm;
        UiData.create_error_msg = null;
    }

    const style = c.ImGui_GetStyle();
    c.ImGui_PushItemWidth(c.ImGui_GetWindowWidth() - style.*.ItemSpacing.x * 2);
    defer c.ImGui_PopItemWidth();

    if (!info.bvh.initialized) {
        c.ImGui_TextWrapped("A BVH must exist on the SurfaceMesh to edit scalar fields with the mouse.");
    } else if (info.std_datas.vertex_position == null) {
        c.ImGui_TextWrapped("std vertex_position must be set to edit scalar fields with the mouse.");
    } else {
        c.ImGui_TextWrapped(
            \\ Hold:
            \\ - 'F' + click/drag to increase values
            \\ - 'Shift+F' + click/drag to decrease values
            \\ - 'F' + scroll to adjust brush radius
        );
    }

    c.ImGui_SeparatorText("Scalar field");

    c.ImGui_Text("Name");
    if (c.ImGui_InputText("##ScalarFieldName", &UiData.data_name_buf, UiData.data_name_buf.len, c.ImGuiInputTextFlags_CharsNoBlank)) {
        UiData.create_error_msg = null;
    }

    c.ImGui_Text("Initial value");
    _ = c.ImGui_InputFloat("##InitialValue", @ptrCast(&sfd.initial_value));

    if (c.ImGui_ButtonEx(c.ICON_FA_DATABASE ++ " Create", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) blk: {
        const data_name = std.mem.sliceTo(&UiData.data_name_buf, 0);
        if (data_name.len == 0) {
            UiData.create_error_msg = "Scalar field name cannot be empty.";
            zgp_log.warn("Cannot create vertex scalar field: name is empty", .{});
            break :blk;
        }
        const data = sm.addData(.vertex, f32, data_name) catch |err| {
            switch (err) {
                error.DataNameAlreadyExists => {
                    UiData.create_error_msg = "A vertex data with this name already exists.";
                    zgp_log.warn("Cannot create vertex scalar field '{s}': name already exists", .{data_name});
                },
                else => {
                    UiData.create_error_msg = "Failed to create vertex scalar field.";
                    zgp_log.err("Failed to create vertex scalar field '{s}': {}", .{ data_name, err });
                },
            }
            break :blk;
        };
        UiData.create_error_msg = null;
        data.data.fill(sfd.initial_value);
        sfd.selected_scalar_field = data;
        sm_store.surfaceMeshDataUpdated(sm, .vertex, f32, data);
        UiData.data_name_buf = @splat(0);
        smsf.app_ctx.view.requestRedraw();
    }
    if (UiData.create_error_msg) |msg| {
        c.ImGui_PushStyleColor(c.ImGuiCol_Text, c.IM_COL32(255, 110, 110, 255));
        c.ImGui_TextWrapped(msg.ptr);
        c.ImGui_PopStyleColor();
    }

    c.ImGui_Separator();

    c.ImGui_Text("Selected scalar field");
    c.ImGui_PushID("SelectedScalarFieldComboBox");
    switch (imgui_utils.surfaceMeshCellDataComboBox(sm, .vertex, f32, sfd.selected_scalar_field)) {
        .unchanged => {},
        .cleared => {
            sfd.selected_scalar_field = null;
            sfd.updateSelectedRange();
            if (smsf.editing) {
                smsf.resetHoverState();
                smsf.app_ctx.view.requestRedraw();
            }
        },
        .changed => |data| {
            sfd.selected_scalar_field = data;
            sfd.updateSelectedRange();
        },
    }
    c.ImGui_PopID();

    if (sfd.selected_scalar_field) |selected_field| {
        imgui_utils.scalarRangeText(sfd.selected_min, sfd.selected_max);
        if (c.ImGui_ButtonEx("Fill with initial value", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            selected_field.data.fill(sfd.initial_value);
            sm_store.surfaceMeshDataUpdated(sm, .vertex, f32, selected_field);
            smsf.app_ctx.view.requestRedraw();
        }
    }

    c.ImGui_SeparatorText("Brush");

    c.ImGui_Text("Radius");
    c.ImGui_PushID("ScalarFieldBrushRadius");
    if (c.ImGui_SliderFloatEx("", &sfd.brush_radius, min_brush_radius, max_brush_radius, "%.4f", c.ImGuiSliderFlags_Logarithmic | c.ImGuiSliderFlags_AlwaysClamp)) {
        smsf.app_ctx.view.requestRedraw();
    }
    c.ImGui_PopID();

    c.ImGui_Text("Magnitude");
    c.ImGui_PushID("ScalarFieldBrushMagnitude");
    if (c.ImGui_SliderFloatEx("", &sfd.brush_magnitude, 0.0001, 10.0, "%.4f", c.ImGuiSliderFlags_Logarithmic)) {
        sfd.brush_magnitude = @max(sfd.brush_magnitude, 0.0);
    }
    c.ImGui_PopID();

    c.ImGui_Text("Decay profile");
    if (c.ImGui_RadioButton("Constant##DecayProfile", sfd.decay_profile == .constant)) {
        sfd.decay_profile = .constant;
    }
    c.ImGui_SameLine();
    if (c.ImGui_RadioButton("Power##DecayProfile", sfd.decay_profile == .power)) {
        sfd.decay_profile = .power;
    }
    if (c.ImGui_RadioButton("Smooth##DecayProfile", sfd.decay_profile == .smooth)) {
        sfd.decay_profile = .smooth;
    }
    c.ImGui_SameLine();
    if (c.ImGui_RadioButton("Gaussian##DecayProfile", sfd.decay_profile == .gaussian)) {
        sfd.decay_profile = .gaussian;
    }

    const decay_disabled = sfd.decay_profile == .constant;
    if (decay_disabled) {
        c.ImGui_BeginDisabled(true);
    }
    c.ImGui_Text("Decay");
    c.ImGui_PushID("ScalarFieldBrushDecay");
    if (c.ImGui_SliderFloatEx("", &sfd.brush_decay, 0.0, 10.0, "%.2f", c.ImGuiSliderFlags_None)) {
        sfd.brush_decay = @max(sfd.brush_decay, 0.0);
    }
    c.ImGui_PopID();
    if (decay_disabled) {
        imgui_utils.tooltip("Decay parameter is unused for the constant profile.");
        c.ImGui_EndDisabled();
    }
}
