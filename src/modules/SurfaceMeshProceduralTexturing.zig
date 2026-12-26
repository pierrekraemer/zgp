const SurfaceMeshProceduralTexturing = @This();

const std = @import("std");
const gl = @import("gl");
const assert = std.debug.assert;

const imgui_utils = @import("../ui/imgui.zig");
const zgp_log = std.log.scoped(.zgp);

const c = @import("c");

const AppContext = @import("../AppContext.zig");
const Module = @import("Module.zig");
const SurfaceMesh = @import("../models/surface/SurfaceMesh.zig");
const PointCloud = @import("../models/point/PointCloud.zig");
const SurfaceMeshStdData = @import("../models/SurfaceMeshStore.zig").SurfaceMeshStdData;
const DataGen = @import("../utils/data.zig").DataGen;

const ProceduralTexturing = @import("../rendering/shaders/procedural_texturing/ProceduralTexturing.zig");
const TextureData = @import("../rendering/shaders/procedural_texturing/ProceduralTexturing.zig").TextureData;
const VBO = @import("../rendering/VBO.zig");
const Texture2D = @import("../rendering/Texture2D.zig");

const vec = @import("../geometry/vec.zig");
const Vec2f = vec.Vec2f;
const Vec3f = vec.Vec3f;
const Vec3d = vec.Vec3d;
const mat = @import("../geometry/mat.zig");
const Mat3f = mat.Mat3f;
const Mat4f = mat.Mat4f;

const SurfaceMeshParameterization = @import("SurfaceMeshParameterization.zig");
const ParameterizationData = @import("SurfaceMeshParameterization.zig").ParameterizationData;
const TriangleUVs = @import("../models/surface/parameterization.zig").TriangleUVs;
const texture_distortions = @import("../models/surface/texture_distortions.zig");

const VS_SIZE = 4096;
const FS_SIZE = 32768;
const EXEMPLAR_TEXTURE_PATH_SIZE = 128;

pub const BlendingMode = enum { LINEAR, MIXMAX };

const tnb_visu_option = enum {
    TnB,
    SamplesID,
    UVs,
    DistanceToBorders,
    ReferenceDirection,
    ScalingValue,
    RotationAngle,
    SampleNormal,
    FragmentScalingValue,
    FragmentRotationAngle,
};

const TnBData = struct {
    surface_mesh: *SurfaceMesh,
    parameterization_data: *ParameterizationData,
    samples: ?*PointCloud = null,
    procedural_texturing_parameters: ProceduralTexturing.Parameters = undefined,
    corrected_uvs: ?SurfaceMesh.FaceData([3][3]Vec2f) = null,
    scaling_fieldData: ?SurfaceMesh.VertexData(f32) = null,
    rotation_fieldData: ?SurfaceMesh.VertexData(Vec3f) = null,
    sample_scaling: ?PointCloud.PointData(f32) = null,
    sample_rotation: ?PointCloud.PointData(Vec3f) = null,
    sample_ref_direction: ?PointCloud.PointData(Vec3f) = null,
    texture_initialized: bool = false,
    draw_texture: bool = true,
    initialized: bool = false,
    exemplar_texture_path: [EXEMPLAR_TEXTURE_PATH_SIZE]u8 = @splat(0),
    current_visu_option: tnb_visu_option = .TnB,
    current_focus_sample: u32 = 1,
    imgui_texture_visible: bool = false,
    imgui_screenspace_texture_position_rect_min: Vec2f = .{ -1, -1 },
    imgui_texture_image_size: Vec2f = .{ 200, 200 },

    pub fn init(tbd: *TnBData) void {
        tbd.procedural_texturing_parameters = .init();

        const s = "squid";
        @memcpy(tbd.exemplar_texture_path[0..s.len], s);

        tbd.initialized = true;
    }

    pub fn deinit(tbd: *TnBData) void {
        if (tbd.initialized) {
            tbd.initialized = false;
            tbd.procedural_texturing_parameters.deinit();
        }
    }
};

fn patchUvAtSurfaceVertex(pd: *ParameterizationData, patch_sample: u32, vertex: SurfaceMesh.Vertex) ?Vec2f {
    var dart_it = pd.surface_mesh.vertexDartIterator(pd.surface_mesh.dart(vertex));
    while (dart_it.next()) |dart| {
        if (pd.surface_mesh.isBoundaryDart(dart)) continue;

        const face = pd.surface_mesh.face(dart);
        const face_dart = pd.surface_mesh.dart(face);
        const triangle_uvs = pd.triangle_uvs.value(face);
        const patch_slot = for (triangle_uvs.samples, 0..) |registered_sample, slot| {
            if (registered_sample == patch_sample) break slot;
        } else continue;

        const triangle_vertices = [3]SurfaceMesh.Vertex{
            pd.surface_mesh.vertex(face_dart),
            pd.surface_mesh.vertex(pd.surface_mesh.phi1(face_dart)),
            pd.surface_mesh.vertex(pd.surface_mesh.phi_1(face_dart)),
        };
        for (triangle_vertices, 0..) |triangle_vertex, corner| {
            if (triangle_vertex.index == vertex.index) {
                return triangle_uvs.uvs[patch_slot][corner];
            }
        }
    }
    return null;
}

fn texturePreviewPosition(
    pd: *ParameterizationData,
    patch_sample: u32,
    vertex: SurfaceMesh.Vertex,
    patch_origin_uv: Vec2f,
    texture_origin: Vec2f,
    scale: f32,
    image_origin: Vec2f,
    image_size: c.ImVec2,
) ?c.ImVec2 {
    const vertex_uv = patchUvAtSurfaceVertex(pd, patch_sample, vertex) orelse return null;
    const relative_uv = vec.sub(vertex_uv, patch_origin_uv);
    const texture_position: Vec2f = .{
        std.math.clamp(texture_origin[0] + relative_uv[0] * scale, 0.0, 1.0),
        std.math.clamp(texture_origin[1] + relative_uv[1] * scale, 0.0, 1.0),
    };
    return .{
        .x = image_origin[0] + texture_position[0] * image_size.x,
        .y = image_origin[1] + texture_position[1] * image_size.y,
    };
}

fn drawShortestSampleEdgePath(
    draw_list: [*c]c.ImDrawList,
    pd: *ParameterizationData,
    patch_sample: u32,
    samples_edge: SurfaceMesh.Edge,
    patch_origin_uv: Vec2f,
    texture_origin: Vec2f,
    scale: f32,
    image_origin: Vec2f,
    image_size: c.ImVec2,
) void {
    const edge_path = pd.ssm_edge_path.value(samples_edge);
    for (edge_path.items) |dart| {
        const start = texturePreviewPosition(
            pd,
            patch_sample,
            pd.surface_mesh.vertex(dart),
            patch_origin_uv,
            texture_origin,
            scale,
            image_origin,
            image_size,
        ) orelse continue;
        const end = texturePreviewPosition(
            pd,
            patch_sample,
            pd.surface_mesh.vertex(pd.surface_mesh.phi1(dart)),
            patch_origin_uv,
            texture_origin,
            scale,
            image_origin,
            image_size,
        ) orelse continue;
        c.ImDrawList_AddLineEx(draw_list, start, end, 0xFF00FF00, 2, 0);
    }
}

app_ctx: *AppContext = undefined,
module: Module = .{
    .name = "Surface Mesh Procedural Texturing",
    .supported_models = .{ .surface_mesh = true },
    .receiveSdlEventsWhenImGuiCapturesMouse = true,
    .vtable = &.{
        .surfaceMeshCreated = surfaceMeshCreated,
        .surfaceMeshDestroyed = surfaceMeshDestroyed,
        .surfaceMeshStdDataChanged = surfaceMeshStdDataChanged,
        .surfaceMeshDataUpdated = surfaceMeshDataUpdated,
        .pointCloudDestroyed = pointCloudDestroyed,
        .rightPanel = rightPanel,
        .sdlEvent = sdlEvent,
        .draw = draw,
    },
},
surface_meshes_data: std.AutoHashMapUnmanaged(*SurfaceMesh, *TnBData) = .empty,

/// Modules are default-constructed in AppContext init function, and then initialized in AppContext wireUp function.
pub fn init(smpt: *SurfaceMeshProceduralTexturing, app_ctx: *AppContext) !void {
    smpt.app_ctx = app_ctx;
    try app_ctx.surface_mesh_store.addListener(&smpt.module);
    try app_ctx.point_cloud_store.addListener(&smpt.module);
}

pub fn deinit(smpt: *SurfaceMeshProceduralTexturing) void {
    var data_it = smpt.surface_meshes_data.valueIterator();
    while (data_it.next()) |d_ptr| {
        const d = d_ptr.*;
        d.deinit();
        smpt.app_ctx.allocator.destroy(d);
    }
    smpt.surface_meshes_data.deinit(smpt.app_ctx.allocator);
    smpt.app_ctx.point_cloud_store.removeListener(&smpt.module);
    smpt.app_ctx.surface_mesh_store.removeListener(&smpt.module);
}

/// Part of the Module interface.
/// Clear sample PointData handles if a mesh's samples PointCloud is destroyed.
pub fn pointCloudDestroyed(m: *Module, point_cloud: *PointCloud) void {
    const smpt: *SurfaceMeshProceduralTexturing = @alignCast(@fieldParentPtr("module", m));
    var data_it = smpt.surface_meshes_data.valueIterator();
    while (data_it.next()) |tnb_data_ptr| {
        const tnb_data = tnb_data_ptr.*;
        if (tnb_data.samples == point_cloud) {
            tnb_data.samples = null;
            tnb_data.sample_scaling = null;
            tnb_data.sample_rotation = null;
            tnb_data.sample_ref_direction = null;
            if (tnb_data.initialized) {
                tnb_data.procedural_texturing_parameters.scaling_tile_vbo = null;
                tnb_data.procedural_texturing_parameters.rotation_tile_vbo = null;
                tnb_data.procedural_texturing_parameters.dir_ref_tile_vbo = null;
                tnb_data.procedural_texturing_parameters.normal_samples_vbo = null;
                tnb_data.procedural_texturing_parameters.samples_texture_position_vbo = null;
            }
        }
    }
}

/// Part of the Module interface.
/// Update the SurfaceMeshRendererParameters when a standard data of the SurfaceMesh changes.
pub fn surfaceMeshStdDataChanged(
    m: *Module,
    surface_mesh: *SurfaceMesh,
    std_data: SurfaceMeshStdData,
) void {
    const smpt: *SurfaceMeshProceduralTexturing = @alignCast(@fieldParentPtr("module", m));
    const p = smpt.surface_meshes_data.get(surface_mesh) orelse return;
    if (!p.initialized) return;
    switch (std_data) {
        .vertex_position => |maybe_vertex_position| {
            if (maybe_vertex_position) |vertex_position| {
                const position_vbo: VBO = smpt.app_ctx.surface_mesh_store.dataVBO(vertex_position.gen());
                p.procedural_texturing_parameters.vertices_position_vbo = position_vbo;
                p.procedural_texturing_parameters.setVertexAttribArray(.position, position_vbo, 0, 0);
                if (p.parameterization_data.uv_computed and p.procedural_texturing_parameters.compensate_distorsions) {
                    smpt.updateCorrectedUVs(surface_mesh, p) catch |err| {
                        zgp_log.err("Failed to recompute corrected texture UVs: {}", .{err});
                    };
                }
            } else {
                p.procedural_texturing_parameters.vertices_position_vbo = null;
                p.procedural_texturing_parameters.unsetVertexAttribArray(.position);
            }
        },
        .vertex_normal => |maybe_vertex_normal| {
            p.procedural_texturing_parameters.vertices_normal_vbo = if (maybe_vertex_normal) |vn|
                smpt.app_ctx.surface_mesh_store.dataVBO(vn.gen())
            else
                null;
        },
        .vertex_tangent_basis => |maybe_tangent_basis| {
            if (maybe_tangent_basis) |tb| {
                const tb_vbo: VBO = smpt.app_ctx.surface_mesh_store.dataVBO(tb.gen());
                p.procedural_texturing_parameters.setVertexAttribArray(.edge_ref, tb_vbo, @sizeOf([2]Vec3f), 0);
            } else {
                p.procedural_texturing_parameters.unsetVertexAttribArray(.edge_ref);
            }
            smpt.syncSampleRefDirections(surface_mesh, p);
        },
        else => return, // Ignore other standard data changes
    }
}

fn ensureSamplePointDatas(smpt: *SurfaceMeshProceduralTexturing, tnb_data: *TnBData) void {
    const pd = tnb_data.parameterization_data;
    const samples = pd.samples orelse return;
    tnb_data.samples = samples;
    const pc_store = &smpt.app_ctx.point_cloud_store;

    if (tnb_data.sample_scaling == null) {
        const data, const created = samples.getOrAddData(f32, "pt_scaling") catch |err| {
            zgp_log.err("Failed to get or add pt_scaling sample data: {}", .{err});
            return;
        };
        if (created) {
            data.data.fill(0.0);
            pc_store.pointCloudDataUpdated(samples, f32, data);
        }
        tnb_data.sample_scaling = data;
    }
    if (tnb_data.sample_rotation == null) {
        const data, const created = samples.getOrAddData(Vec3f, "pt_rotation") catch |err| {
            zgp_log.err("Failed to get or add pt_rotation sample data: {}", .{err});
            return;
        };
        if (created) {
            data.data.fill(vec.zero(Vec3f));
            pc_store.pointCloudDataUpdated(samples, Vec3f, data);
        }
        tnb_data.sample_rotation = data;
    }
    if (tnb_data.sample_ref_direction == null) {
        const data, const created = samples.getOrAddData(Vec3f, "pt_ref_direction") catch |err| {
            zgp_log.err("Failed to get or add pt_ref_direction sample data: {}", .{err});
            return;
        };
        if (created) {
            data.data.fill(vec.zero(Vec3f));
            pc_store.pointCloudDataUpdated(samples, Vec3f, data);
        }
        tnb_data.sample_ref_direction = data;
    }

    const pc_info = pc_store.pointCloudInfo(samples);
    tnb_data.procedural_texturing_parameters.scaling_tile_vbo = pc_store.dataVBO(tnb_data.sample_scaling.?.gen());
    tnb_data.procedural_texturing_parameters.rotation_tile_vbo = pc_store.dataVBO(tnb_data.sample_rotation.?.gen());
    tnb_data.procedural_texturing_parameters.dir_ref_tile_vbo = pc_store.dataVBO(tnb_data.sample_ref_direction.?.gen());
    tnb_data.procedural_texturing_parameters.normal_samples_vbo = pc_store.dataVBO(pc_info.std_datas.normal.?.gen());
    tnb_data.procedural_texturing_parameters.samples_texture_position_vbo = pc_store.dataVBO(pd.samples_texture_position.gen());
}

fn syncSampleFieldData(
    smpt: *SurfaceMeshProceduralTexturing,
    pd: *const ParameterizationData,
    comptime T: type,
    dst: ?PointCloud.PointData(T),
    src_field: ?SurfaceMesh.VertexData(T),
) void {
    const samples = pd.samples orelse return;
    const sample_data = dst orelse return;
    sample_data.data.fill(std.mem.zeroes(T));
    if (src_field) |field| {
        var point_it = samples.pointIterator();
        while (point_it.next()) |sample| {
            sample_data.valuePtr(sample).* = pd.sample_surface_point.value(sample).readData(T, .vertex, field);
        }
    }
    smpt.app_ctx.point_cloud_store.pointCloudDataUpdated(samples, T, sample_data);
}

fn syncSampleRefDirections(
    smpt: *SurfaceMeshProceduralTexturing,
    sm: *SurfaceMesh,
    tnb_data: *TnBData,
) void {
    const pd = tnb_data.parameterization_data;
    const samples = pd.samples orelse return;
    const sample_ref_direction = tnb_data.sample_ref_direction orelse return;
    const vertex_tangent_basis = smpt.app_ctx.surface_mesh_store.surfaceMeshInfo(sm).std_datas.vertex_tangent_basis;
    sample_ref_direction.data.fill(vec.zero(Vec3f));
    if (vertex_tangent_basis) |tb| {
        var point_it = samples.pointIterator();
        while (point_it.next()) |sample| {
            sample_ref_direction.valuePtr(sample).* = tb.value(pd.sampleVertex(sample))[0];
        }
    }
    smpt.app_ctx.point_cloud_store.pointCloudDataUpdated(samples, Vec3f, sample_ref_direction);
}

fn updateCorrectedUVs(smpt: *SurfaceMeshProceduralTexturing, sm: *SurfaceMesh, tnb_data: *TnBData) !void {
    const pd = tnb_data.parameterization_data;
    if (!pd.uv_computed) return;
    const vertex_position = smpt.app_ctx.surface_mesh_store.surfaceMeshInfo(sm).std_datas.vertex_position orelse return error.MissingVertexPosition;

    var corrected_uvs = tnb_data.corrected_uvs orelse blk: {
        const data, _ = try sm.getOrAddData(.face, [3][3]Vec2f, "corrected_texture_uvs");
        tnb_data.corrected_uvs = data;
        break :blk data;
    };

    const t = std.Io.Timestamp.now(smpt.app_ctx.io, .real);
    try texture_distortions.computeCorrectedTextureUVs(
        smpt.app_ctx.allocator,
        sm,
        vertex_position,
        pd.triangle_uvs,
        &corrected_uvs,
        null,
        null,
    );
    const elapsed: f64 = @floatFromInt(std.Io.Timestamp.untilNow(t, smpt.app_ctx.io, .real).nanoseconds);
    zgp_log.info("Continuous texture UVs computed in : {d:.3}ms", .{elapsed / std.time.ns_per_ms});

    smpt.app_ctx.surface_mesh_store.surfaceMeshDataUpdated(sm, .face, [3][3]Vec2f, corrected_uvs);
    tnb_data.procedural_texturing_parameters.corrected_uvs_vbo = smpt.app_ctx.surface_mesh_store.dataVBO(corrected_uvs.gen());
}

/// Part of the Module interface.
/// Update the SurfaceMeshRendererParameters when the data of the SurfaceMesh is updated.
pub fn surfaceMeshDataUpdated(
    m: *Module,
    surface_mesh: *SurfaceMesh,
    cell_type: SurfaceMesh.CellType,
    data_gen: *const DataGen,
) void {
    const smpt: *SurfaceMeshProceduralTexturing = @alignCast(@fieldParentPtr("module", m));
    const tnb_data = smpt.surface_meshes_data.get(surface_mesh) orelse return;
    if (!tnb_data.initialized) return;
    const pd = tnb_data.parameterization_data;
    if (pd.uv_computed and pd.triangle_uvs.gen() == data_gen) {
        tnb_data.procedural_texturing_parameters.face_triangle_uvs = smpt.app_ctx.surface_mesh_store.dataVBO(pd.triangle_uvs.gen());
        smpt.ensureSamplePointDatas(tnb_data);
        smpt.syncSampleRefDirections(surface_mesh, tnb_data);
        smpt.syncSampleFieldData(pd, f32, tnb_data.sample_scaling, tnb_data.scaling_fieldData);
        smpt.syncSampleFieldData(pd, Vec3f, tnb_data.sample_rotation, tnb_data.rotation_fieldData);
        if (tnb_data.procedural_texturing_parameters.compensate_distorsions) {
            smpt.updateCorrectedUVs(surface_mesh, tnb_data) catch |err| {
                zgp_log.err("Failed to recompute corrected texture UVs: {}", .{err});
            };
        }
        return;
    }
    if (cell_type != .vertex) return;

    if (tnb_data.scaling_fieldData) |field| {
        if (field.gen() == data_gen) {
            smpt.syncSampleFieldData(pd, f32, tnb_data.sample_scaling, field);
        }
    }
    if (tnb_data.rotation_fieldData) |field| {
        if (field.gen() == data_gen) {
            smpt.syncSampleFieldData(pd, Vec3f, tnb_data.sample_rotation, field);
        }
    }
    const sm_info = smpt.app_ctx.surface_mesh_store.surfaceMeshInfo(surface_mesh);
    if (sm_info.std_datas.vertex_position) |vp| {
        if (vp.gen() == data_gen and pd.uv_computed and tnb_data.procedural_texturing_parameters.compensate_distorsions) {
            smpt.updateCorrectedUVs(surface_mesh, tnb_data) catch |err| {
                zgp_log.err("Failed to recompute corrected texture UVs: {}", .{err});
            };
        }
    }
    if (sm_info.std_datas.vertex_tangent_basis) |tb| {
        if (tb.gen() == data_gen) {
            smpt.syncSampleRefDirections(surface_mesh, tnb_data);
        }
    }
}

/// Part of the Module interface.
/// Create and store a TnBData for the created SurfaceMesh.
pub fn surfaceMeshCreated(m: *Module, surface_mesh: *SurfaceMesh) void {
    const smpt: *SurfaceMeshProceduralTexturing = @alignCast(@fieldParentPtr("module", m));
    const tnb_data = smpt.app_ctx.allocator.create(TnBData) catch |err| {
        zgp_log.err("Failed to allocate TnBData for new SurfaceMesh: {}", .{err});
        return;
    };
    tnb_data.* = .{
        .surface_mesh = surface_mesh,
        .parameterization_data = smpt.app_ctx.surface_mesh_parameterization.surfaceMeshParameterizationData(surface_mesh),
    };
    smpt.surface_meshes_data.put(smpt.app_ctx.allocator, surface_mesh, tnb_data) catch |err| {
        smpt.app_ctx.allocator.destroy(tnb_data);
        zgp_log.err("Failed to store TnBData for new SurfaceMesh: {}", .{err});
        return;
    };
}

/// Part of the Module interface.
/// Remove the TnBData associated to the destroyed SurfaceMesh.
pub fn surfaceMeshDestroyed(m: *Module, surface_mesh: *SurfaceMesh) void {
    const smpt: *SurfaceMeshProceduralTexturing = @alignCast(@fieldParentPtr("module", m));
    if (smpt.surface_meshes_data.fetchRemove(surface_mesh)) |kv| {
        kv.value.deinit();
        smpt.app_ctx.allocator.destroy(kv.value);
    }
}

fn loadShaderSource(io: std.Io, path: []const u8, buf: []u8) ![:0]u8 {
    const file = try std.Io.Dir.readFile(std.Io.Dir.cwd(), io, path, buf);

    buf[file.len] = 0;

    return buf[0..file.len :0];
}

pub fn initializeData(smpt: *SurfaceMeshProceduralTexturing, sm: *SurfaceMesh) !void {
    const info = smpt.app_ctx.surface_mesh_store.surfaceMeshInfo(sm);
    const tnb_data = smpt.surface_meshes_data.get(sm).?;
    tnb_data.init();

    const sm_store = &smpt.app_ctx.surface_mesh_store;
    const position_vbo = sm_store.dataVBO(info.std_datas.vertex_position.?.gen());
    tnb_data.procedural_texturing_parameters.vertices_position_vbo = position_vbo;
    tnb_data.procedural_texturing_parameters.setVertexAttribArray(.position, position_vbo, 0, 0);
    const tb_vbo = sm_store.dataVBO(info.std_datas.vertex_tangent_basis.?.gen());
    tnb_data.procedural_texturing_parameters.setVertexAttribArray(.edge_ref, tb_vbo, @sizeOf([2]Vec3f), 0);
    tnb_data.procedural_texturing_parameters.vertices_normal_vbo = sm_store.dataVBO(info.std_datas.vertex_normal.?.gen());

    const triangle_uvs_data = tnb_data.parameterization_data.triangle_uvs;
    tnb_data.procedural_texturing_parameters.face_triangle_uvs = smpt.app_ctx.surface_mesh_store.dataVBO(triangle_uvs_data.gen());
    smpt.ensureSamplePointDatas(tnb_data);
    smpt.syncSampleRefDirections(sm, tnb_data);
    smpt.syncSampleFieldData(tnb_data.parameterization_data, f32, tnb_data.sample_scaling, tnb_data.scaling_fieldData);
    smpt.syncSampleFieldData(tnb_data.parameterization_data, Vec3f, tnb_data.sample_rotation, tnb_data.rotation_fieldData);
}

pub fn initializeTexture(smpt: *SurfaceMeshProceduralTexturing, sm: *SurfaceMesh) !void {
    const t = std.Io.Timestamp.now(smpt.app_ctx.io, .real);

    const tnb_data = smpt.surface_meshes_data.get(sm).?;
    tnb_data.procedural_texturing_parameters.blending_mode = BlendingMode.LINEAR;
    var path_buffer: [128]u8 = undefined;
    const path_str = std.mem.sliceTo(&tnb_data.exemplar_texture_path, 0);

    var texData: TextureData = undefined;
    const p = [_]Texture2D.Parameter{
        .{ .name = gl.TEXTURE_WRAP_S, .value = gl.REPEAT },
        .{ .name = gl.TEXTURE_WRAP_T, .value = gl.REPEAT },
        .{ .name = gl.TEXTURE_MIN_FILTER, .value = gl.NEAREST_MIPMAP_LINEAR },
        .{ .name = gl.TEXTURE_MAG_FILTER, .value = gl.NEAREST_MIPMAP_LINEAR },
    };

    var path = std.fmt.bufPrintSentinel(&path_buffer, "src/utils/textures/{s}.png", .{path_str}, 0) catch return error.TexturePathTooLong;

    var tex_exemplar = Texture2D.initFromFile(path, &p, smpt.app_ctx.allocator);
    if (tex_exemplar == null) {
        path = std.fmt.bufPrintSentinel(&path_buffer, "src/utils/textures/{s}.exr", .{path_str}, 0) catch return error.TexturePathTooLong;
        tex_exemplar = Texture2D.initFromFile(path, &p, smpt.app_ctx.allocator);
    }
    if (tex_exemplar) |exemplar| {
        tnb_data.texture_initialized = true;
        texData.exemplar_texture = exemplar;
        path = std.fmt.bufPrintSentinel(&path_buffer, "src/utils/textures/{s}_p.png", .{path_str}, 0) catch return error.TexturePathTooLong;
        texData.exemplar_texture_priority = Texture2D.initFromFile(path, &p, smpt.app_ctx.allocator);
        if (texData.exemplar_texture_priority == null) {
            path = std.fmt.bufPrintSentinel(&path_buffer, "src/utils/textures/{s}_p.exr", .{path_str}, 0) catch return error.TexturePathTooLong;
            texData.exemplar_texture_priority = Texture2D.initFromFile(path, &p, smpt.app_ctx.allocator);
        }
        path = std.fmt.bufPrintSentinel(&path_buffer, "src/utils/textures/{s}_n.png", .{path_str}, 0) catch return error.TexturePathTooLong;
        texData.exemplar_texture_normal = Texture2D.initFromFile(path, &p, smpt.app_ctx.allocator);
        if (texData.exemplar_texture_normal == null) {
            path = std.fmt.bufPrintSentinel(&path_buffer, "src/utils/textures/{s}_n.exr", .{path_str}, 0) catch return error.TexturePathTooLong;
            texData.exemplar_texture_normal = Texture2D.initFromFile(path, &p, smpt.app_ctx.allocator);
        }

        path = std.fmt.bufPrintSentinel(&path_buffer, "src/utils/textures/{s}_r.png", .{path_str}, 0) catch return error.TexturePathTooLong;
        texData.exemplar_texture_roughness = Texture2D.initFromFile(path, &p, smpt.app_ctx.allocator);
        if (texData.exemplar_texture_roughness == null) {
            path = std.fmt.bufPrintSentinel(&path_buffer, "src/utils/textures/{s}_r.exr", .{path_str}, 0) catch return error.TexturePathTooLong;
            std.log.debug("{s}\n", .{path});
            texData.exemplar_texture_roughness = Texture2D.initFromFile(path, &p, smpt.app_ctx.allocator);
        }
        tnb_data.procedural_texturing_parameters.textureData = texData;
        smpt.app_ctx.view.requestRedraw();
    } else {
        return error.ExemplarTextureMissing;
    }

    const elapsed: f64 = @floatFromInt(std.Io.Timestamp.untilNow(t, smpt.app_ctx.io, .real).nanoseconds);
    zgp_log.info("Texture initialized in {d:.3}ms", .{elapsed / std.time.ns_per_ms});
}

/// Describe the right-click menu interface.
pub fn rightPanel(m: *Module) void {
    const smpt: *SurfaceMeshProceduralTexturing = @alignCast(@fieldParentPtr("module", m));
    const sm_store = &smpt.app_ctx.surface_mesh_store;

    assert(smpt.app_ctx.selected_model.modelType() == .surface_mesh);
    const sm = smpt.app_ctx.selected_model.surface_mesh;

    const style = c.ImGui_GetStyle();

    c.ImGui_PushItemWidth(c.ImGui_GetWindowWidth() - style.*.ItemSpacing.x * 2);
    defer c.ImGui_PopItemWidth();

    const info = sm_store.surfaceMeshInfo(sm);
    const tnb_data = smpt.surface_meshes_data.get(sm).?;
    const disabled =
        info.std_datas.vertex_position == null or
        info.std_datas.vertex_normal == null or
        info.std_datas.vertex_tangent_basis == null or
        !tnb_data.parameterization_data.uv_computed;
    if (disabled) {
        c.ImGui_BeginDisabled(true);
    }
    if (c.ImGui_ButtonEx(if (tnb_data.initialized) "Reinitialize data" else "Initialize data", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
        smpt.initializeData(sm) catch |err| zgp_log.err("Failed to initialize procedural texture data: {}", .{err});
    }
    if (disabled) {
        imgui_utils.tooltip(
            \\ Following data should be available:
            \\ - std vertex_position
            \\ - std vertex_normal
            \\ - std vertex_tangent_basis
            \\ - triangle UVs from Surface Mesh Parametrization module
        );
        c.ImGui_EndDisabled();
    }
    if (tnb_data.initialized) {
        if (c.ImGui_Checkbox("Draw texture", &tnb_data.draw_texture))
            smpt.app_ctx.view.requestRedraw();

        if (c.ImGui_ButtonEx("Reload shader", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            var buf_vs_source: [VS_SIZE]u8 = undefined;
            var buf_fs_source: [FS_SIZE]u8 = undefined;
            const vs_source = loadShaderSource(smpt.app_ctx.io, "src/rendering/shaders/procedural_texturing/vs.glsl", &buf_vs_source) catch unreachable;
            const fs_source = loadShaderSource(smpt.app_ctx.io, "src/rendering/shaders/procedural_texturing/fs.glsl", &buf_fs_source) catch unreachable;

            tnb_data.procedural_texturing_parameters.shader.reload(vs_source, fs_source) catch unreachable;

            smpt.app_ctx.view.requestRedraw();
        }

        c.ImGui_SeparatorText("Texture options");

        c.ImGui_Text("Scale length texture coordinates");
        c.ImGui_PushID("Scale length texture coordinates");
        if (c.ImGui_SliderFloat("", &tnb_data.procedural_texturing_parameters.scale_tex_coords, 0, 50))
            smpt.app_ctx.view.requestRedraw();
        c.ImGui_PopID();

        c.ImGui_Text("Compensate texture distorsions");
        c.ImGui_PushID("Compensate texture distorsions");
        if (c.ImGui_Checkbox("", &tnb_data.procedural_texturing_parameters.compensate_distorsions)) {
            if (tnb_data.procedural_texturing_parameters.compensate_distorsions) {
                smpt.updateCorrectedUVs(sm, tnb_data) catch |err| {
                    zgp_log.err("Failed to compute corrected texture UVs: {}", .{err});
                    tnb_data.procedural_texturing_parameters.compensate_distorsions = false;
                };
            }
            smpt.app_ctx.view.requestRedraw();
        }
        c.ImGui_PopID();

        c.ImGui_Text("Exemplar texture path");
        c.ImGui_PushID("Exemplar texture path");
        _ = c.ImGui_InputText("", &tnb_data.exemplar_texture_path, @sizeOf([128]u8), 0);
        c.ImGui_PopID();
        if (c.ImGui_Button("Initialize texture")) {
            smpt.initializeTexture(sm) catch |err| zgp_log.err("Failed to initialize texture: {}", .{err});
        }

        if (tnb_data.texture_initialized) {
            c.ImGui_Text("Blending mode");
            c.ImGui_PushID("Blending mode");
            if (c.ImGui_BeginCombo("", @tagName(tnb_data.procedural_texturing_parameters.blending_mode), 0)) {
                const enum_info = @typeInfo(BlendingMode).@"enum";
                inline for (enum_info.field_values) |f| {
                    const is_selected = tnb_data.procedural_texturing_parameters.blending_mode == @as(BlendingMode, @fromBackingInt(@intCast(f)));

                    if (c.ImGui_SelectableEx(enum_info.field_names[f], is_selected, 0, c.ImVec2{ .x = 0, .y = 0 })) {
                        if (tnb_data.procedural_texturing_parameters.textureData.exemplar_texture_priority != null and tnb_data.procedural_texturing_parameters.textureData.exemplar_texture_normal != null and tnb_data.procedural_texturing_parameters.textureData.exemplar_texture_roughness != null) {
                            tnb_data.procedural_texturing_parameters.blending_mode = @as(BlendingMode, @fromBackingInt(@intCast(f)));
                            smpt.app_ctx.view.requestRedraw();
                        } else {
                            std.log.debug("Mixmax unavailable: Missing textures\n", .{});
                        }
                    }
                }
                c.ImGui_EndCombo();
            }
            c.ImGui_PopID();

            c.ImGui_Text("Exemplar texture: ");
            const ratio = @as(f32, @floatFromInt(tnb_data.procedural_texturing_parameters.textureData.exemplar_texture.width)) / @as(f32, @floatFromInt(tnb_data.procedural_texturing_parameters.textureData.exemplar_texture.height));
            c.ImGui_Image(.{ ._TexID = tnb_data.procedural_texturing_parameters.textureData.exemplar_texture.index, ._TexData = null }, c.ImVec2{ .x = tnb_data.imgui_texture_image_size[1] * ratio, .y = tnb_data.imgui_texture_image_size[1] * ratio });
            tnb_data.imgui_texture_visible = c.ImGui_IsItemVisible();
            tnb_data.imgui_screenspace_texture_position_rect_min = .{ c.ImGui_GetItemRectMin().x, c.ImGui_GetItemRectMin().y };
            const image_size = c.ImGui_GetItemRectSize();
            if (tnb_data.parameterization_data.selected_sample) |selected_sample| {
                const texture_position = tnb_data.parameterization_data.samples_texture_position.value(selected_sample);
                if (texture_position[0] >= 0 and texture_position[0] <= 1 and texture_position[1] >= 0 and texture_position[1] <= 1) {
                    const selected_position = c.ImVec2{
                        .x = tnb_data.imgui_screenspace_texture_position_rect_min[0] + texture_position[0] * image_size.x,
                        .y = tnb_data.imgui_screenspace_texture_position_rect_min[1] + texture_position[1] * image_size.y,
                    };
                    const draw_list = c.ImGui_GetWindowDrawList();
                    if (tnb_data.parameterization_data.samples_surface_mesh) |samples_surface_mesh| {
                        const pd = tnb_data.parameterization_data;
                        const selected_surface_vertex = pd.surface_mesh.vertex(pd.sample_surface_point.value(selected_sample).type.vertex);
                        if (patchUvAtSurfaceVertex(pd, selected_sample, selected_surface_vertex)) |selected_patch_uv| {
                            if (pd.sampleSsmVertex(selected_sample)) |vertex| {
                                var dart_it = samples_surface_mesh.vertexDartIterator(samples_surface_mesh.dart(vertex));
                                while (dart_it.next()) |dart| {
                                    if (samples_surface_mesh.isBoundaryDart(dart)) continue;
                                    drawShortestSampleEdgePath(
                                        draw_list,
                                        pd,
                                        selected_sample,
                                        samples_surface_mesh.edge(dart),
                                        selected_patch_uv,
                                        texture_position,
                                        tnb_data.procedural_texturing_parameters.scale_tex_coords,
                                        tnb_data.imgui_screenspace_texture_position_rect_min,
                                        image_size,
                                    );
                                    drawShortestSampleEdgePath(
                                        draw_list,
                                        pd,
                                        selected_sample,
                                        samples_surface_mesh.edge(samples_surface_mesh.phi1(dart)),
                                        selected_patch_uv,
                                        texture_position,
                                        tnb_data.procedural_texturing_parameters.scale_tex_coords,
                                        tnb_data.imgui_screenspace_texture_position_rect_min,
                                        image_size,
                                    );
                                }

                                dart_it.reset();
                                while (dart_it.next()) |dart| {
                                    if (samples_surface_mesh.isBoundaryDart(dart)) continue;
                                    const neighbor_vertex = samples_surface_mesh.vertex(samples_surface_mesh.phi1(dart));
                                    const neighbor_sample = pd.ssm_vertex_sample.value(neighbor_vertex);
                                    const surface_vertex = pd.surface_mesh.vertex(pd.sample_surface_point.value(neighbor_sample).type.vertex);
                                    const neighbor_position = texturePreviewPosition(
                                        pd,
                                        selected_sample,
                                        surface_vertex,
                                        selected_patch_uv,
                                        texture_position,
                                        tnb_data.procedural_texturing_parameters.scale_tex_coords,
                                        tnb_data.imgui_screenspace_texture_position_rect_min,
                                        image_size,
                                    ) orelse continue;
                                    c.ImDrawList_AddCircleFilled(draw_list, neighbor_position, 5, 0xFFFF0000, 0);
                                }
                            }
                        }
                    }
                    c.ImDrawList_AddCircleFilled(draw_list, selected_position, 5, 0xFF0000FF, 0);
                }
            }
            if (tnb_data.procedural_texturing_parameters.blending_mode == BlendingMode.MIXMAX) {
                c.ImGui_Text("Exemplar priority texture: ");
                c.ImGui_Image(.{ ._TexID = tnb_data.procedural_texturing_parameters.textureData.exemplar_texture_priority.?.index, ._TexData = null }, c.ImVec2{ .x = @as(f32, @floatFromInt(200)) * ratio, .y = @as(f32, @floatFromInt(200)) });
                c.ImGui_Text("Exemplar normal texture: ");
                c.ImGui_Image(.{ ._TexID = tnb_data.procedural_texturing_parameters.textureData.exemplar_texture_normal.?.index, ._TexData = null }, c.ImVec2{ .x = @as(f32, @floatFromInt(200)) * ratio, .y = @as(f32, @floatFromInt(200)) });
                c.ImGui_Text("Exemplar roughness texture: ");
                c.ImGui_Image(.{ ._TexID = tnb_data.procedural_texturing_parameters.textureData.exemplar_texture_roughness.?.index, ._TexData = null }, c.ImVec2{ .x = @as(f32, @floatFromInt(200)) * ratio, .y = @as(f32, @floatFromInt(200)) });

                c.ImGui_Text("Mixmax micro priority");
                if (c.ImGui_SliderFloat("Mixmax micro priority", &tnb_data.procedural_texturing_parameters.mixmax_micro_priority, 0, 0.5)) {
                    smpt.app_ctx.view.requestRedraw();
                }
            }

            c.ImGui_SeparatorText("Visualization options");
            c.ImGui_Text("Footprint scale");
            c.ImGui_PushID("footprint scale");
            if (c.ImGui_SliderFloat("", &tnb_data.procedural_texturing_parameters.footprint_scale, 1.0, 11.0)) {
                smpt.app_ctx.view.requestRedraw();
            }
            c.ImGui_PopID();
            c.ImGui_Text("Visualization object");
            c.ImGui_PushID("Visualization");
            if (c.ImGui_BeginCombo("", @tagName(tnb_data.current_visu_option), 0)) {
                inline for (0..@typeInfo(tnb_visu_option).@"enum".field_names.len) |i| {
                    const option: tnb_visu_option = @fromBackingInt(@intCast(@typeInfo(tnb_visu_option).@"enum".field_values[i]));
                    const selected = tnb_data.current_visu_option == option;

                    if (c.ImGui_SelectableEx(@typeInfo(tnb_visu_option).@"enum".field_names[i], selected, 0, .{ .x = 0, .y = 0 })) {
                        tnb_data.current_visu_option = option;
                        tnb_data.procedural_texturing_parameters.visu_option = @backingInt(option);
                        smpt.app_ctx.view.requestRedraw();
                    }

                    if (selected) c.ImGui_SetItemDefaultFocus();
                }
                c.ImGui_EndCombo();
            }
            c.ImGui_PopID();

            c.ImGui_Text("Interpolate normales");
            c.ImGui_PushID("normales interpolated");
            if (c.ImGui_Checkbox("", &tnb_data.procedural_texturing_parameters.normal_interpolated)) {
                smpt.app_ctx.view.requestRedraw();
            }
            c.ImGui_PopID();

            var current_label: [16]u8 = @splat(0);
            const current_label_slice = std.fmt.bufPrint(&current_label, "{}", .{tnb_data.current_focus_sample}) catch unreachable;

            c.ImGui_Text("Patch focused");
            c.ImGui_PushID("Patch focused");
            if (c.ImGui_BeginCombo(
                "",
                current_label_slice.ptr,
                0,
            )) {
                var label: [16]u8 = @splat(0);

                for (1..4) |i| {
                    const v: u32 = @intCast(i);
                    const selected = tnb_data.current_focus_sample == v;

                    const label_slice = std.fmt.bufPrint(&label, "{}", .{v}) catch unreachable;

                    if (c.ImGui_SelectableEx(
                        label_slice.ptr,
                        selected,
                        0,
                        .{ .x = 0, .y = 0 },
                    )) {
                        tnb_data.current_focus_sample = v;
                        tnb_data.procedural_texturing_parameters.visu_sample = v - 1;
                        smpt.app_ctx.view.requestRedraw();
                    }

                    if (selected) {
                        c.ImGui_SetItemDefaultFocus();
                    }
                }

                c.ImGui_EndCombo();
            }
            c.ImGui_PopID();

            c.ImGui_Text("Draw only albedo for focused sample");
            c.ImGui_PushID("Draw only albedo");
            if (c.ImGui_Checkbox("", &tnb_data.procedural_texturing_parameters.draw_albedo_for_focused_patch)) {
                smpt.app_ctx.view.requestRedraw();
            }
            c.ImGui_PopID();

            c.ImGui_SeparatorText("Fields");

            c.ImGui_Text("Scalar field:");
            c.ImGui_PushID("scaling field");
            switch (imgui_utils.surfaceMeshCellDataComboBox(sm, .vertex, f32, tnb_data.scaling_fieldData)) {
                .unchanged => {},
                .cleared => {
                    tnb_data.scaling_fieldData = null;
                    smpt.syncSampleFieldData(tnb_data.parameterization_data, f32, tnb_data.sample_scaling, null);
                    smpt.app_ctx.view.requestRedraw();
                },
                .changed => |field| {
                    tnb_data.scaling_fieldData = field;
                    smpt.syncSampleFieldData(tnb_data.parameterization_data, f32, tnb_data.sample_scaling, field);
                    smpt.app_ctx.view.requestRedraw();
                },
            }
            c.ImGui_PopID();

            c.ImGui_Text("Rotation field:");
            c.ImGui_PushID("rotation field");
            switch (imgui_utils.surfaceMeshCellDataComboBox(sm, .vertex, Vec3f, tnb_data.rotation_fieldData)) {
                .unchanged => {},
                .cleared => {
                    tnb_data.rotation_fieldData = null;
                    smpt.syncSampleFieldData(tnb_data.parameterization_data, Vec3f, tnb_data.sample_rotation, null);
                    smpt.app_ctx.view.requestRedraw();
                },
                .changed => |field| {
                    tnb_data.rotation_fieldData = field;
                    smpt.syncSampleFieldData(tnb_data.parameterization_data, Vec3f, tnb_data.sample_rotation, field);
                    smpt.app_ctx.view.requestRedraw();
                },
            }
            c.ImGui_PopID();
        }
    }
}

pub fn sdlEvent(m: *Module, event: *const c.SDL_Event) bool {
    const smpt: *SurfaceMeshProceduralTexturing = @alignCast(@fieldParentPtr("module", m));
    const sm = smpt.app_ctx.selected_model.surface_mesh;
    const view = &smpt.app_ctx.view;
    const tnb_data: *TnBData = smpt.surface_meshes_data.get(sm).?;

    return switch (event.type) {
        c.SDL_EVENT_MOUSE_BUTTON_DOWN => blk: {
            if (tnb_data.imgui_texture_visible) {
                if (tnb_data.parameterization_data.selected_sample) |selected_sample| {
                    const mouse_pos = c.ImGui_GetMousePos();
                    const position_mouse_texture_space: Vec2f = .{
                        mouse_pos.x - tnb_data.imgui_screenspace_texture_position_rect_min[0],
                        mouse_pos.y - tnb_data.imgui_screenspace_texture_position_rect_min[1],
                    };
                    const ratio = @as(f32, @floatFromInt(tnb_data.procedural_texturing_parameters.textureData.exemplar_texture.width)) / @as(f32, @floatFromInt(tnb_data.procedural_texturing_parameters.textureData.exemplar_texture.height));
                    const normalized_position_mouse_texture_space: Vec2f = .{
                        position_mouse_texture_space[0] / (tnb_data.imgui_texture_image_size[1] * ratio),
                        position_mouse_texture_space[1] / tnb_data.imgui_texture_image_size[1],
                    };
                    if (normalized_position_mouse_texture_space[0] < 0 or normalized_position_mouse_texture_space[0] > 1 or normalized_position_mouse_texture_space[1] < 0 or normalized_position_mouse_texture_space[1] > 1) {
                        break :blk false;
                    }
                    std.debug.print("Sample {d} associated with mouse position in texture space: ({d}, {d})\n", .{ selected_sample, normalized_position_mouse_texture_space[0], normalized_position_mouse_texture_space[1] });
                    tnb_data.parameterization_data.samples_texture_position.valuePtr(selected_sample).* = normalized_position_mouse_texture_space;
                    smpt.app_ctx.point_cloud_store.pointCloudDataUpdated(
                        tnb_data.parameterization_data.samples.?,
                        Vec2f,
                        tnb_data.parameterization_data.samples_texture_position,
                    );
                    view.requestRedraw();
                    break :blk true;
                }
            }

            break :blk false;
        },
        else => {
            return false;
        },
    };
}

pub fn draw(m: *Module, view_matrix: Mat4f, projection_matrix: Mat4f) void {
    const smpt: *SurfaceMeshProceduralTexturing = @alignCast(@fieldParentPtr("module", m));
    var sm_it = smpt.app_ctx.surface_mesh_store.surface_meshes.iterator();
    while (sm_it.next()) |entry| {
        const sm = entry.value_ptr.*;

        const p = smpt.surface_meshes_data.get(sm).?;
        const pd = p.parameterization_data;
        if (p.draw_texture and p.initialized and p.texture_initialized and pd.uv_computed) {
            const store = &smpt.app_ctx.surface_mesh_store;
            const attrs = &store.surfaceMeshInfo(sm).std_datas;
            store.syncDataVBO(.vertex, Vec3f, attrs.vertex_position orelse continue);
            store.syncDataVBO(.vertex, Vec3f, attrs.vertex_normal orelse continue);
            store.syncDataVBO(.vertex, [2]Vec3f, attrs.vertex_tangent_basis orelse continue);
            store.syncDataVBO(.face, TriangleUVs, pd.triangle_uvs);
            if (p.procedural_texturing_parameters.compensate_distorsions) {
                if (p.corrected_uvs) |corrected_uvs| {
                    store.syncDataVBO(.face, [3][3]Vec2f, corrected_uvs);
                }
            }
            const samples = pd.samples orelse continue;
            const pc_store = &smpt.app_ctx.point_cloud_store;
            const sample_scaling = p.sample_scaling orelse continue;
            const sample_rotation = p.sample_rotation orelse continue;
            const sample_ref_direction = p.sample_ref_direction orelse continue;
            pc_store.syncDataVBO(f32, sample_scaling);
            pc_store.syncDataVBO(Vec3f, sample_rotation);
            pc_store.syncDataVBO(Vec3f, sample_ref_direction);
            if (pc_store.pointCloudInfo(samples).std_datas.normal) |sample_normal| {
                pc_store.syncDataVBO(Vec3f, sample_normal);
            }
            pc_store.syncDataVBO(Vec2f, pd.samples_texture_position);
            p.procedural_texturing_parameters.view_matrix = @bitCast(view_matrix);
            p.procedural_texturing_parameters.projection_matrix = @bitCast(projection_matrix);
            p.procedural_texturing_parameters.draw(smpt.app_ctx.surface_mesh_store.primitiveIBO(sm, .triangles));
        }
    }
}
