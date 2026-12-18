const SurfaceMeshParameterization = @This();

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");

const imgui_utils = @import("../ui/imgui.zig");
const zgp_log = std.log.scoped(.zgp);

const c = @import("c");

const AppContext = @import("../AppContext.zig");
const Module = @import("Module.zig");
const SurfaceMesh = @import("../models/surface/SurfaceMesh.zig");
const SurfacePoint = @import("../models/surface/SurfacePoint.zig");
const PointCloud = @import("../models/point/PointCloud.zig");
const invalid_index = @import("../utils/data.zig").invalid_index;

const vec = @import("../geometry/vec.zig");
const Vec3f = vec.Vec3f;
const Vec2f = vec.Vec2f;
const mat = @import("../geometry/mat.zig");
const Mat3f = mat.Mat3f;
const Mat3d = mat.Mat3d;
const Mat4f = mat.Mat4f;

const bvh = @import("../geometry/bvh.zig");
const geometry_utils = @import("../geometry/utils.zig");
const SurfaceMeshStdData = @import("../models/SurfaceMeshStore.zig").SurfaceMeshStdData;

const sampling = @import("../models/surface/sampling.zig");
const distance = @import("../models/surface/distance.zig");
const intrinsic_triangulation = @import("../models/surface/intrinsic_triangulation.zig");
const selection = @import("../models/surface/selection.zig");
const IBO = @import("../rendering/IBO.zig");

const eigen = @import("../geometry/eigen.zig");
const PointSphere = @import("../rendering/shaders/point_sphere/PointSphere.zig");
const color = @import("../utils/color.zig");
const gl = @import("gl");
const parameterization = @import("../models/surface/parameterization.zig");

const SelectionAction = enum {
    add,
    remove,
};

pub const ParameterizationData = struct {
    app_ctx: *AppContext,

    // the underlying SurfaceMesh on which the parameterization is computed
    surface_mesh: *SurfaceMesh,

    // IT context of the underlying SurfaceMesh
    // The Delaunay intrinsic triangulation supplies tangent-space paths for patch UVs.
    it_ctx: ?intrinsic_triangulation.ITContext = null,

    // samples are SurfacePoints that lie on the underlying SurfaceMesh (snapped to vertices, for now)
    // each sample gives rise to a local parameterization patch, in the 1-ring of the triangulation of the samples
    samples: ?*PointCloud = null,
    sample_surface_point: PointCloud.PointData(SurfacePoint) = undefined, // for each sample, the corresponding SurfacePoint on the underlying SurfaceMesh
    sample_position: PointCloud.PointData(Vec3f) = undefined, // optional, only useful for inspection of the samples
    sample_color: PointCloud.PointData(Vec3f) = undefined, // optional, only useful for inspection of the samples
    samples_texture_position: PointCloud.PointData(Vec2f) = undefined, // for each sample, the corresponding texture position in the exemplar texture (used for procedural texturing)
    sample_ssm_vertex: PointCloud.PointData(SurfaceMesh.Vertex) = undefined, // for each sample, its vertex in samples_surface_mesh

    vertex_sample: std.AutoHashMapUnmanaged(u32, void) = .empty, // for each underlying SurfaceMesh vertex, whether it has a sample snapped to it
    // the samples SurfaceMesh is a triangulation of the samples
    // it is computed as the dual of the discrete geodesic Voronoi diagram of the samples, computed on the edge graph of the underlying SurfaceMesh
    // each vertex of the samples SurfaceMesh corresponds to a sample
    // each edge of the samples SurfaceMesh is associated with an edge path on the underlying SurfaceMesh
    samples_surface_mesh: ?*SurfaceMesh = null,
    ssm_vertex_sample: SurfaceMesh.VertexData(PointCloud.Point) = undefined, // for each vertex, the corresponding sample
    ssm_edge_path: SurfaceMesh.EdgeData(std.ArrayList(SurfaceMesh.Dart)) = undefined, // for each edge, the corresponding edge path on the underlying SurfaceMesh
    ssm_vertex_position: SurfaceMesh.VertexData(Vec3f) = undefined, // optional, only useful for inspection of the samples SurfaceMesh

    // a parameterization patch is computed for each sample within the region of the underlying SurfaceMesh that corresponds to the 1-ring of the sample in the samples SurfaceMesh
    // each triangle of the samples SurfaceMesh corresponds to a region of the underlying SurfaceMesh delimited by the edge paths between the 3 samples of the triangle
    // each triangle of the underlying SurfaceMesh is thus associated with 3 parameterization patches, one for each of the 3 samples of the triangle region of the samples SurfaceMesh that contains it
    // for each of these 3 patches, the TriangleUVs data stores the index of the sample along with the UV coordinates of the 3 vertices of the triangle in that patch
    triangle_uvs: SurfaceMesh.FaceData(TriangleUVs) = undefined,
    // for each face of the underlying SurfaceMesh, the canonical dart used to represent it, so that the vertices of the face can be accessed in a consistent order
    // no matter which dart of the face is used to reach it (initialized in parameterizeSamplePatches)
    triangle_dart: SurfaceMesh.FaceData(SurfaceMesh.Dart) = undefined,

    samples_connected: bool = false,
    uv_computed: bool = false,
    face_shearing: ?SurfaceMesh.FaceData(f32) = null,
    face_area_distortion: ?SurfaceMesh.FaceData(f32) = null,
    face_distortions: ?SurfaceMesh.FaceData(f32) = null,

    // we keep track of sampleID of samples for each underlying surfacemesh vertices to make easier later field computations
    // we store -1 for vertices which don't have sample on them
    samplesID_per_vertex: SurfaceMesh.VertexData(i32) = undefined,

    // for each sample, the reference direction in the tangent space of the underlying SurfaceMesh vertex to which it is snapped
    ref_direction_per_sample: PointCloud.PointData(Vec3f) = undefined,
    // for each sample, the normal of the underlying SurfaceMesh vertex to which it is snapped
    normal_per_sample: PointCloud.PointData(Vec3f) = undefined,

    hot_reload_parameterization: bool = true, // whether to recompute the parameterization patches and UV coordinates of the underlying SurfaceMesh triangles whenever a sample is added, removed or moved
    selected_sample: ?u32 = null, // the sample that is currently selected by the user, if any
    original_vertex_sample_selected: ?SurfaceMesh.Vertex = null, // the underlying SurfaceMesh vertex to which the selected sample was originally snapped, before it was moved by the user
    pub const TriangleUVs = struct {
        samples: [3]u32, // the index of the 3 samples (i.e. patches) that contain the triangle
        uvs: [3][3]Vec2f, // the UV coordinates of the 3 vertices of the triangle in each of the 3 patches
        distance_to_boundary: [3][3]f32, // the distance of the 3 vertices of the triangle to the boundary of the patch in which it is contained (in the UV space of that patch)

        // each sample s is snapped to a vertex v of the underlying SurfaceMesh sm
        // v has a representative Dart d (sm.dart(v))
        // the X axis of the UV frame of s (0 angle direction) is aligned with the edge d
        // there are 2 cases:
        // - v is an interior vertex: d is an arbitrary dart of v
        // - v is a boundary vertex: d is the CW-most interior dart of v

        // const t_uvs: TriangleUVs = ... // given a TriangleUVs
        // const s0 = t_uvs.samples[0]; // and one of its samples
        // const sm_v0 = pd.sample_surface_point.value(s0).type.vertex; // underlying SurfaceMesh vertex corresponding to the sample
        // const d0 = pd.surface_mesh.dart(sm_v0); // dart whose edge is aligned with the X axis of s0's UV frame and has 0 angle in a given direction field

        pub fn init() TriangleUVs {
            return .{
                .samples = .{ invalid_index, invalid_index, invalid_index },
                .uvs = .{
                    .{ vec.zero(Vec2f), vec.zero(Vec2f), vec.zero(Vec2f) },
                    .{ vec.zero(Vec2f), vec.zero(Vec2f), vec.zero(Vec2f) },
                    .{ vec.zero(Vec2f), vec.zero(Vec2f), vec.zero(Vec2f) },
                },
                .distance_to_boundary = .{
                    .{ 0.0, 0.0, 0.0 },
                    .{ 0.0, 0.0, 0.0 },
                    .{ 0.0, 0.0, 0.0 },
                },
            };
        }

        pub fn registerSample(tri_uvs: *TriangleUVs, sample: u32) !void {
            for (tri_uvs.samples, 0..) |s, i| {
                if (s == sample) {
                    return error.TriangleAlreadyInPatch;
                }
                if (s == invalid_index) {
                    tri_uvs.samples[i] = sample;
                    return;
                }
            }
            return error.TriangleBelongsToMoreThan3Patches;
        }
    };

    fn assignRandomColorsToSample(pd: *ParameterizationData, point: u32, random: std.Random) !void {
        pd.sample_color.valuePtr(point).* = .{ 0.5 + 0.5 * random.float(f32), 0.5 + 0.5 * random.float(f32), 0.5 + 0.5 * random.float(f32) };
    }

    fn getVertexFromSurfacePoint(pd: *ParameterizationData, sp: SurfacePoint) SurfaceMesh.Vertex {
        var snapped_to: SurfaceMesh.Vertex = undefined;
        switch (sp.type) {
            .vertex => |v| {
                snapped_to = pd.surface_mesh.vertex(v);
            },
            .edge => |e| {
                const d = e.dart;
                // if (e.t < 0.1) {
                //     snapped_to = v0;
                // } else if (e.t > 0.9) {
                //     snapped_to = v1;
                // } else {
                //     const pos = sp.readData(Vec3f, .vertex, vertex_position);
                //     snapped_to = try pd.surface_mesh.cutEdge(e.cell);
                //     vertex_position.valuePtr(snapped_to).* = pos;
                //     connectivity_updated = true;
                // }
                snapped_to = if (e.t < 0.5) pd.surface_mesh.vertex(d) else pd.surface_mesh.vertex(pd.surface_mesh.phi1(d));
            },
            .face => |f| {
                const d = f.dart;
                // if (f.bcoords[0] > 0.9) {
                //     snapped_to = v0;
                // } else if (f.bcoords[1] > 0.9) {
                //     snapped_to = v1;
                // } else if (f.bcoords[2] > 0.9) {
                //     snapped_to = v2;
                // } else {
                //     const pos = sp.readData(Vec3f, .vertex, vertex_position);
                //     const d2 = pd.surface_mesh.phi2(d);
                //     pd.surface_mesh.removeFace(f.cell);
                //     snapped_to = try pd.surface_mesh.closeHoleWithUmbrella(d2);
                //     vertex_position.valuePtr(snapped_to).* = pos;
                //     connectivity_updated = true;
                // }
                if (f.bcoords[0] >= f.bcoords[1] and f.bcoords[0] >= f.bcoords[2]) {
                    snapped_to = pd.surface_mesh.vertex(d);
                } else if (f.bcoords[1] >= f.bcoords[0] and f.bcoords[1] >= f.bcoords[2]) {
                    snapped_to = pd.surface_mesh.vertex(pd.surface_mesh.phi1(d));
                } else {
                    snapped_to = pd.surface_mesh.vertex(pd.surface_mesh.phi_1(d));
                }
            },
        }
        return snapped_to;
    }

    fn snapSampleToVertex(pd: *ParameterizationData, sample: u32, vertex_position: SurfaceMesh.VertexData(Vec3f)) !void {
        const sp = pd.sample_surface_point.valuePtr(sample);
        const snapped_to = getVertexFromSurfacePoint(pd, sp.*);
        const snapped_to_index = snapped_to.index;
        if (pd.vertex_sample.get(snapped_to_index)) |_| {
            pd.samples.?.removePoint(sample); // remove this sample as it is snapped to a vertex that already has a sample
        } else {
            try pd.vertex_sample.put(pd.app_ctx.allocator, snapped_to_index, {});
            sp.*.type = .{ .vertex = pd.surface_mesh.dart(snapped_to) };
            pd.sample_position.valuePtr(sample).* = vertex_position.value(snapped_to);
            pd.samplesID_per_vertex.valuePtr(.{ .index = snapped_to.index }).* = @intCast(sample);
        }
    }
    fn snapSampleToSurfacePoint(pd: *ParameterizationData, sample: u32, sp: SurfacePoint, vertex_position: SurfaceMesh.VertexData(Vec3f)) !?SurfaceMesh.Vertex {
        const snapped_to = getVertexFromSurfacePoint(pd, sp);
        const snapped_to_index = snapped_to.index;
        if (pd.vertex_sample.get(snapped_to_index)) |_| {
            return null;
        } else {
            try pd.vertex_sample.put(pd.app_ctx.allocator, snapped_to_index, {});
            pd.sample_surface_point.valuePtr(sample).* = .{ .surface_mesh = pd.surface_mesh, .type = .{ .vertex = pd.surface_mesh.dart(snapped_to) } };
            pd.sample_position.valuePtr(sample).* = vertex_position.value(snapped_to);
            pd.samplesID_per_vertex.valuePtr(.{ .index = snapped_to.index }).* = @intCast(sample);
        }
        return snapped_to;
    }

    fn removeSample(pd: *ParameterizationData, sample: u32) !void {
        const sp = pd.sample_surface_point.value(sample);
        const snapped_to = getVertexFromSurfacePoint(pd, sp);
        const snapped_to_index = snapped_to.index;
        if (pd.vertex_sample.get(snapped_to_index)) |_| {
            _ = pd.vertex_sample.remove(snapped_to_index);
            pd.samplesID_per_vertex.valuePtr(.{ .index = snapped_to.index }).* = -1;
        }
        pd.samples.?.removePoint(sample);
        pd.samples_connected = false;
        pd.uv_computed = false;
    }

    pub fn generateSamples(
        pd: *ParameterizationData,
        sm_bvh: *bvh.TrianglesBVH,
        vertex_position: SurfaceMesh.VertexData(Vec3f),
        face_normal: SurfaceMesh.FaceData(Vec3f),
        poisson_radius: f32,
        avoidance_bias: ?sampling.AvoidanceBiasConfig,
    ) !void {
        pd.samples_connected = false;
        pd.uv_computed = false;
        if (pd.samples) |samples| {
            samples.clearRetainingCapacity();
        } else {
            var buf: [64]u8 = undefined;
            const pc_name = std.fmt.bufPrint(&buf, "{s}_param_samples", .{pd.app_ctx.surface_mesh_store.surfaceMeshName(pd.surface_mesh).?}) catch "__param_samples";
            pd.samples = try pd.app_ctx.point_cloud_store.createPointCloud(pc_name);
            const info = pd.app_ctx.point_cloud_store.pointCloudInfo(pd.samples.?);
            pd.sample_position = info.std_datas.position.?; // the PointCloud has just been created, its std datas are available
            pd.sample_surface_point, _ = try pd.samples.?.getOrAddData(SurfacePoint, "surface_point");
            pd.sample_color, _ = try pd.samples.?.getOrAddData(Vec3f, "color");
            pd.app_ctx.point_cloud_store.setPointCloudStdData(pd.samples.?, .{ .position = pd.sample_position });
            pd.samplesID_per_vertex, _ = try pd.surface_mesh.getOrAddData(.vertex, i32, "samplesID");
            pd.samples_texture_position, _ = try pd.samples.?.getOrAddData(Vec2f, "sample_texture_position");
        }

        const t = std.Io.Timestamp.now(pd.app_ctx.io, .real);

        // Sample open boundary loops first so boundary samples lie directly on ∂M
        // and the dual samples_surface_mesh boundary coincides with ∂M.
        if (pd.surface_mesh.nb_boundary_darts > 0) {
            try sampling.sampleBoundaryLoops(
                pd.app_ctx.allocator,
                pd.surface_mesh,
                vertex_position,
                pd.samples.?,
                &pd.sample_position,
                &pd.sample_surface_point,
                poisson_radius,
            );
        }

        if (avoidance_bias) |bias_config| {
            try sampling.biasedPoissonDiskSamplePointsOnSurface(
                pd.app_ctx.allocator,
                pd.app_ctx.rng.random(),
                pd.surface_mesh,
                sm_bvh,
                vertex_position,
                face_normal,
                pd.samples.?,
                &pd.sample_position,
                &pd.sample_surface_point,
                poisson_radius,
                bias_config,
            );
        } else {
            try sampling.poissonDiskSamplePointsOnSurface(
                pd.app_ctx.allocator,
                pd.app_ctx.rng.random(),
                pd.surface_mesh,
                sm_bvh,
                vertex_position,
                face_normal,
                pd.samples.?,
                &pd.sample_position,
                &pd.sample_surface_point,
                poisson_radius,
            );
        }

        // init samplesID_per_vertex to -1 for each underlying surfacemesh vertices
        var underlying_sm_v_it = pd.surface_mesh.vertexIterator();
        while (underlying_sm_v_it.next()) |cell| {
            pd.samplesID_per_vertex.valuePtr(cell).* = -1;
        }

        // snap samples to vertices
        // set of vertices that already have a sample snapped to them, to avoid snapping multiple samples to the same vertex
        pd.vertex_sample.clearRetainingCapacity();
        pd.selected_sample = null;
        pd.original_vertex_sample_selected = null;
        var point_it = pd.samples.?.pointIterator();
        while (point_it.next()) |sample| {
            var snapped_to: SurfaceMesh.Vertex = undefined;
            const sp = pd.sample_surface_point.valuePtr(sample);
            switch (sp.type) {
                .vertex => |v| {
                    snapped_to = pd.surface_mesh.vertex(v);
                },
                .edge => |e| {
                    const d = e.dart;
                    snapped_to = if (e.t < 0.5) pd.surface_mesh.vertex(d) else pd.surface_mesh.vertex(pd.surface_mesh.phi1(d));
                },
                .face => |f| {
                    const d = f.dart;
                    if (f.bcoords[0] >= f.bcoords[1] and f.bcoords[0] >= f.bcoords[2]) {
                        snapped_to = pd.surface_mesh.vertex(d);
                    } else if (f.bcoords[1] >= f.bcoords[0] and f.bcoords[1] >= f.bcoords[2]) {
                        snapped_to = pd.surface_mesh.vertex(pd.surface_mesh.phi1(d));
                    } else {
                        snapped_to = pd.surface_mesh.vertex(pd.surface_mesh.phi_1(d));
                    }
                },
            }
            const snapped_to_index = snapped_to.index;
            if (pd.vertex_sample.get(snapped_to_index)) |_| {
                pd.samples.?.removePoint(sample); // remove this sample as it is snapped to a vertex that already has a sample
            } else {
                try pd.vertex_sample.put(pd.app_ctx.allocator, snapped_to_index, {});
                pd.samplesID_per_vertex.valuePtr(snapped_to).* = @intCast(sample);
                sp.*.type = .{ .vertex = pd.surface_mesh.dart(snapped_to) };
                pd.sample_position.valuePtr(sample).* = vertex_position.value(snapped_to);
            }
        }

        const r = pd.app_ctx.rng.random();
        point_it.reset();
        while (point_it.next()) |point| {
            pd.samples_texture_position.valuePtr(point).* = .{ -1.0, -1.0 };
            pd.sample_color.valuePtr(point).* = .{ 0.3 + 0.7 * r.float(f32), 0.3 + 0.7 * r.float(f32), 0.3 + 0.7 * r.float(f32) };
        }

        const elapsed: f64 = @floatFromInt(std.Io.Timestamp.untilNow(t, pd.app_ctx.io, .real).nanoseconds);
        zgp_log.info("Samples computed in : {d:.3}ms", .{elapsed / std.time.ns_per_ms});

        pd.app_ctx.point_cloud_store.pointCloudConnectivityUpdated(pd.samples.?);
        pd.app_ctx.point_cloud_store.pointCloudDataUpdated(pd.samples.?, Vec3f, pd.sample_position);
        pd.app_ctx.point_cloud_store.pointCloudDataUpdated(pd.samples.?, Vec3f, pd.sample_color);
        pd.app_ctx.point_cloud_store.pointCloudDataUpdated(pd.samples.?, Vec2f, pd.samples_texture_position);
        pd.app_ctx.view.requestRedraw();
    }

    pub fn connectSamples(
        pd: *ParameterizationData,
        vertex_position: SurfaceMesh.VertexData(Vec3f),
        edge_length: SurfaceMesh.EdgeData(f32),
        corner_angle: SurfaceMesh.CornerData(f32),
    ) !void {
        if (pd.samples == null) {
            return error.SamplesNotGenerated;
        }

        pd.samples_connected = false;
        pd.uv_computed = false;
        if (pd.samples.?.nbPoints() < 4) return error.TooFewSamples;
        var input_faces = pd.surface_mesh.faceIterator();
        while (input_faces.next()) |face| {
            if (pd.surface_mesh.codegree(face) != 3) return error.ExpectedTriangleMesh;
        }
        var metric_edges = pd.surface_mesh.edgeIterator();
        while (metric_edges.next()) |e| {
            const length = edge_length.value(e);
            if (!(length > 0) or !std.math.isFinite(length)) return error.InvalidEdgeLengths;
        }

        if (pd.it_ctx == null) {
            var ctx = try intrinsic_triangulation.ITContext.init(pd.app_ctx.allocator, pd.app_ctx.rng.random(), pd.surface_mesh, edge_length, corner_angle);
            errdefer ctx.deinit();
            try ctx.flipToDelaunay();
            pd.it_ctx = ctx;
        }

        // create or clear the samples SurfaceMesh and its associated data
        if (pd.samples_surface_mesh) |ssm| {
            var edge_path_it = pd.ssm_edge_path.data.iterator();
            while (edge_path_it.next()) |elem| {
                elem.value_ptr.deinit(pd.app_ctx.allocator);
            }
            ssm.clearRetainingCapacity();
        } else {
            var buf: [64]u8 = undefined;
            const ssm_name = std.fmt.bufPrint(&buf, "{s}_param_ssm", .{pd.app_ctx.surface_mesh_store.surfaceMeshName(pd.surface_mesh).?}) catch "__param_ssm";
            pd.samples_surface_mesh = try pd.app_ctx.surface_mesh_store.createSurfaceMesh(ssm_name);
            const info = pd.app_ctx.surface_mesh_store.surfaceMeshInfo(pd.samples_surface_mesh.?);
            pd.ssm_vertex_position = info.std_datas.vertex_position.?; // the SurfaceMesh has just been created, its std datas are available
            pd.ssm_vertex_sample, _ = try pd.samples_surface_mesh.?.getOrAddData(.vertex, PointCloud.Point, "sample");
            pd.ssm_edge_path, _ = try pd.samples_surface_mesh.?.getOrAddData(.edge, std.ArrayList(SurfaceMesh.Dart), "edge_path");

            pd.app_ctx.surface_mesh_store.setSurfaceMeshStdData(pd.samples_surface_mesh.?, .{ .vertex_position = pd.ssm_vertex_position });
        }

        const t = std.Io.Timestamp.now(pd.app_ctx.io, .real);

        // each sample corresponds to a vertex in the underlying SurfaceMesh (samples have been snapped to vertices)
        // these vertices are used as the source vertices of a multi-source Dijkstra algorithm
        // that is performed on the intrinsic triangulation
        var sample_vertices: std.ArrayList(SurfaceMesh.Vertex) = try .initCapacity(pd.app_ctx.allocator, pd.samples.?.nbPoints());
        defer sample_vertices.deinit(pd.app_ctx.allocator);
        // maps each source vertex of the underlying SurfaceMesh back to its corresponding sample
        var vertex_sample: std.AutoArrayHashMapUnmanaged(SurfaceMesh.Vertex, PointCloud.Point) = .empty;
        defer vertex_sample.deinit(pd.app_ctx.allocator);
        var point_it = pd.samples.?.pointIterator();
        while (point_it.next()) |sample| {
            const sp = pd.sample_surface_point.value(sample);
            if (sp.type == .vertex) { // all samples are snapped to vertices, so this is always true
                const it_v = pd.surface_mesh.vertex(sp.type.vertex);
                sample_vertices.appendAssumeCapacity(it_v);
                try vertex_sample.put(pd.app_ctx.allocator, it_v, sample);
            } else unreachable; // all samples are snapped to vertices, so this should never happen
        }

        // compute the closest source vertex and distance to it for each vertex
        var vertex_closest_source_distance, _ = try pd.surface_mesh.getOrAddData(.vertex, f32, "closest_source_distance");
        var vertex_closest_source_vertex, _ = try pd.surface_mesh.getOrAddData(.vertex, ?SurfaceMesh.Vertex, "closest_source_vertex");
        try distance.multiSourceDijkstraDistancesAndSources(
            pd.app_ctx.allocator,
            pd.it_ctx.?.intrinsic_surface_mesh,
            sample_vertices.items,
            pd.it_ctx.?.intrinsic_edge_length,
            &vertex_closest_source_distance,
            &vertex_closest_source_vertex,
        );
        // optional and for inspection only: copy the color of its closest sample to each vertex
        var vertex_closest_source_color, _ = try pd.surface_mesh.getOrAddData(.vertex, Vec3f, "closest_source_color");

        // build the samples SurfaceMesh as the dual of the partition of the underlying SurfaceMesh
        // induced by the computed closest source vertices (i.e. discrete Voronoi diagram)

        const allocator = pd.app_ctx.allocator;
        const it_sm = pd.it_ctx.?.intrinsic_surface_mesh;
        const it_edge_length = pd.it_ctx.?.intrinsic_edge_length;

        // Visualization VertexSets on the underlying SurfaceMesh.
        const voronoi_vertices_set = try pd.surface_mesh.getOrAddCellSet(.vertex, "voronoi_vertices");
        voronoi_vertices_set.clear();
        const voronoi_boundaries_set = try pd.surface_mesh.getOrAddCellSet(.vertex, "voronoi_boundaries");
        voronoi_boundaries_set.clear();
        const voronoi_invalid_regions_set = try pd.surface_mesh.getOrAddCellSet(.vertex, "voronoi_invalid_regions");
        voronoi_invalid_regions_set.clear();
        const voronoi_added_samples_set = try pd.surface_mesh.getOrAddCellSet(.vertex, "voronoi_added_samples");
        voronoi_added_samples_set.clear();

        var total_added_samples: u32 = 0;
        var repair_iterations: u32 = 0;

        // Register store notifications in LIFO order:
        // 1) this `defer` runs last (after Step D's `errdefer` clears `ssm` on failure), keeping store state consistent;
        // 2) the visualization/data-flush `defer` below runs first so distances, colors, added samples, and Voronoi
        //    VertexSets are always flushed even if repair fails or hits the sample limit.
        defer {
            pd.app_ctx.surface_mesh_store.surfaceMeshConnectivityUpdated(pd.samples_surface_mesh.?);
            pd.app_ctx.surface_mesh_store.surfaceMeshDataUpdated(pd.samples_surface_mesh.?, .vertex, Vec3f, pd.ssm_vertex_position);
            pd.app_ctx.view.requestRedraw();
        }
        defer {
            var v_it = pd.surface_mesh.vertexIterator();
            while (v_it.next()) |v| {
                if (vertex_closest_source_vertex.value(v)) |sv| {
                    const s = vertex_sample.get(sv).?;
                    vertex_closest_source_color.valuePtr(v).* = pd.sample_color.value(s);
                } else {
                    vertex_closest_source_color.valuePtr(v).* = .{ 0, 0, 0 };
                }
            }
            pd.app_ctx.surface_mesh_store.surfaceMeshDataUpdated(pd.surface_mesh, .vertex, f32, vertex_closest_source_distance);
            pd.app_ctx.surface_mesh_store.surfaceMeshDataUpdated(pd.surface_mesh, .vertex, Vec3f, vertex_closest_source_color);
            if (total_added_samples > 0) {
                pd.app_ctx.point_cloud_store.pointCloudConnectivityUpdated(pd.samples.?);
                pd.app_ctx.point_cloud_store.pointCloudDataUpdated(pd.samples.?, Vec3f, pd.sample_position);
                pd.app_ctx.point_cloud_store.pointCloudDataUpdated(pd.samples.?, Vec3f, pd.sample_color);
            }
            pd.app_ctx.surface_mesh_store.surfaceMeshCellSetUpdated(pd.surface_mesh, .vertex, voronoi_vertices_set);
            pd.app_ctx.surface_mesh_store.surfaceMeshCellSetUpdated(pd.surface_mesh, .vertex, voronoi_boundaries_set);
            pd.app_ctx.surface_mesh_store.surfaceMeshCellSetUpdated(pd.surface_mesh, .vertex, voronoi_invalid_regions_set);
            pd.app_ctx.surface_mesh_store.surfaceMeshCellSetUpdated(pd.surface_mesh, .vertex, voronoi_added_samples_set);
            pd.app_ctx.view.requestRedraw();
        }

        if (sample_vertices.items.len == 0) {
            return error.InvalidSamplesSurfaceMesh;
        }

        const max_added_samples: u32 = @max(@as(u32, 256), @as(u32, @intCast(sample_vertices.items.len)));

        // Per-region topological statistics collected on the primal subcomplex K_r = (V_r, E_{rr}, F_{rrr})
        // and the dual Voronoi diagram, used in Step C to verify disk homeomorphism, valid dual degree, and repair sites.
        const RegionStats = struct {
            nb_vertices: i64 = 0, // |V_r|
            nb_edges: i64 = 0, // |E_{rr}|: monochromatic (r, r) edges in it_sm
            nb_faces: i64 = 0, // |F_{rrr}|: 1-label (r, r, r) faces in it_sm
            nb_voronoi_vertices: u32 = 0, // incident 3-label faces (dual triangles)
            nb_voronoi_edges: u32 = 0, // incident Voronoi boundary strips (dual edges)
            nb_boundary_arcs: u32 = 0, // connected arcs of R_r ∩ ∂M (0 for closed meshes)
            farthest_vertex: ?SurfaceMesh.Vertex = null, // farthest non-sample vertex in R_r
            farthest_dist: f32 = -1.0,
            farthest_boundary_vertex: ?SurfaceMesh.Vertex = null, // farthest non-sample vertex in R_r ∩ ∂M
            farthest_boundary_dist: f32 = -1.0,
        };

        // Represents one dual Voronoi edge traced from a 3-label face dart across a strip of 2-label faces.
        const VoronoiEdge = struct {
            r0: u32, // region of vertex(start_dart)
            r1: u32, // region of vertex(phi1(start_dart))
            start_dart: SurfaceMesh.Dart, // bichromatic dart in starting 3-label face of it_sm (oriented r0 -> r1)
            end_dart: ?SurfaceMesh.Dart, // bichromatic dart in ending 3-label face (oriented r1 -> r0), or null if hitting ∂M
            middle_vertex: SurfaceMesh.Vertex, // chosen midpoint vertex on the strip (shared index between it_sm and surface_mesh)
            repair_vertex: ?SurfaceMesh.Vertex, // non-sample vertex on the strip (prefers middle_vertex) for duplicate-strip repair
        };

        const RepairCandidate = struct {
            vertex: SurfaceMesh.Vertex,
            priority: u8, // 1 = non-disk / closed loop / disconnected / multi-boundary, 2 = duplicate adjacency, 3 = low-degree
            distance: f32,
            r0: u32,
            r1: u32, // invalid_index for single-region defects

            fn lessThan(_: void, a: @This(), b: @This()) bool {
                if (a.priority != b.priority) return a.priority < b.priority;
                if (a.distance != b.distance) return a.distance > b.distance;
                return a.vertex.index < b.vertex.index;
            }
        };

        const BestPairVertex = struct {
            vertex: SurfaceMesh.Vertex,
            dist: f32,
        };

        const addRepairSample = struct {
            fn add(
                p: *ParameterizationData,
                alloc: std.mem.Allocator,
                v_pos: SurfaceMesh.VertexData(Vec3f),
                s_verts: *std.ArrayList(SurfaceMesh.Vertex),
                v_sample: *std.AutoArrayHashMapUnmanaged(SurfaceMesh.Vertex, PointCloud.Point),
                added_set: *SurfaceMesh.VertexSet,
                v: SurfaceMesh.Vertex,
                r_rng: std.Random,
            ) !void {
                const sample = try p.samples.?.addPoint();
                p.sample_surface_point.valuePtr(sample).* = .{
                    .surface_mesh = p.surface_mesh,
                    .type = .{ .vertex = p.surface_mesh.dart(v) },
                };
                p.samples_texture_position.valuePtr(sample).* = .{ -1.0, -1.0 };
                try p.vertex_sample.put(alloc, v.index, {});
                p.samplesID_per_vertex.valuePtr(v).* = @intCast(sample);
                p.sample_position.valuePtr(sample).* = v_pos.value(v);
                p.sample_color.valuePtr(sample).* = .{
                    0.3 + 0.7 * r_rng.float(f32),
                    0.3 + 0.7 * r_rng.float(f32),
                    0.3 + 0.7 * r_rng.float(f32),
                };
                try s_verts.append(alloc, v);
                try v_sample.put(alloc, v, sample);
                try added_set.add(v);
            }
        }.add;

        // Reusable per-iteration storage allocated once outside the repair loop.
        var it_vertex_region = try it_sm.addData(.vertex, u32, "__voronoi_region");
        defer it_sm.removeData(it_vertex_region);

        var regions: std.ArrayList(RegionStats) = .empty;
        defer regions.deinit(allocator);
        var invalid_regions: std.ArrayList(bool) = .empty;
        defer invalid_regions.deinit(allocator);
        var region_disconnected: std.ArrayList(bool) = .empty;
        defer region_disconnected.deinit(allocator);
        var region_touched: std.ArrayList(bool) = .empty;
        defer region_touched.deinit(allocator);

        var voronoi_vertices: std.ArrayList(SurfaceMesh.Face) = .empty;
        defer voronoi_vertices.deinit(allocator);
        var voronoi_edges: std.ArrayList(VoronoiEdge) = .empty;
        defer voronoi_edges.deinit(allocator);
        var adjacent_pairs: std.AutoHashMapUnmanaged([2]u32, u32) = .empty;
        defer adjacent_pairs.deinit(allocator);

        var visited_3label_dart: SurfaceMesh.DartMarker = try .init(it_sm);
        defer visited_3label_dart.deinit();
        var visited_2label_face: SurfaceMesh.FaceMarker = try .init(it_sm);
        defer visited_2label_face.deinit();
        var bfs_visited: SurfaceMesh.VertexMarker = try .init(it_sm);
        defer bfs_visited.deinit();
        var bfs_queue: std.ArrayList(SurfaceMesh.Vertex) = .empty;
        defer bfs_queue.deinit(allocator);

        var strip_edges: std.ArrayList([2]SurfaceMesh.Vertex) = .empty;
        defer strip_edges.deinit(allocator);
        var strip_cumulative_len: std.ArrayList(f32) = .empty;
        defer strip_cumulative_len.deinit(allocator);

        var candidates: std.ArrayList(RepairCandidate) = .empty;
        defer candidates.deinit(allocator);
        var selected_new_vertices: std.ArrayList(SurfaceMesh.Vertex) = .empty;
        defer selected_new_vertices.deinit(allocator);

        var closed_loop_best: std.AutoHashMapUnmanaged([2]u32, BestPairVertex) = .empty;
        defer closed_loop_best.deinit(allocator);
        var boundary_dup_best: std.AutoHashMapUnmanaged([2]u32, BestPairVertex) = .empty;
        defer boundary_dup_best.deinit(allocator);
        var disconnected_best_v: std.ArrayList(?SurfaceMesh.Vertex) = .empty;
        defer disconnected_best_v.deinit(allocator);
        var disconnected_best_d: std.ArrayList(f32) = .empty;
        defer disconnected_best_d.deinit(allocator);

        // CSR adjacency list over Voronoi regions so a repair batch never touches neighboring regions.
        var region_adj_offsets: std.ArrayList(u32) = .empty;
        defer region_adj_offsets.deinit(allocator);
        var region_adj_cursor: std.ArrayList(u32) = .empty;
        defer region_adj_cursor.deinit(allocator);
        var region_adj_neighbors: std.ArrayList(u32) = .empty;
        defer region_adj_neighbors.deinit(allocator);

        const r_rng = pd.app_ctx.rng.random();

        // Incremental repair loop: evaluate Steps A-C on the current Voronoi partition and, if invalid,
        // insert a region-disjoint batch of targeted samples and update distances locally via incremental Dijkstra.
        while (true) {
            const nb_regions = sample_vertices.items.len;

            voronoi_vertices_set.clear();
            voronoi_boundaries_set.clear();
            voronoi_invalid_regions_set.clear();

            it_vertex_region.data.fill(invalid_index);
            try regions.resize(allocator, nb_regions);
            @memset(regions.items, .{});
            try invalid_regions.resize(allocator, nb_regions);
            @memset(invalid_regions.items, false);
            try region_disconnected.resize(allocator, nb_regions);
            @memset(region_disconnected.items, false);
            try region_touched.resize(allocator, nb_regions);
            @memset(region_touched.items, false);

            voronoi_vertices.clearRetainingCapacity();
            voronoi_edges.clearRetainingCapacity();
            adjacent_pairs.clearRetainingCapacity();
            visited_3label_dart.reset();
            visited_2label_face.reset();
            bfs_visited.reset();
            candidates.clearRetainingCapacity();
            selected_new_vertices.clearRetainingCapacity();
            closed_loop_best.clearRetainingCapacity();
            boundary_dup_best.clearRetainingCapacity();

            var nb_total_2label_faces: u32 = 0;
            var nb_visited_2label_faces: u32 = 0;

            // ------------------------------------------------------------- //
            // Step A: Dense region mapping, Voronoi vertex/boundary         //
            //         detection, and per-region Euler counts on it_sm       //
            // ------------------------------------------------------------- //
            // 1. Vertex pass: assign dense region IDs, track each region's farthest non-sample vertex,
            //    and detect any unreached mesh components.
            {
                var has_unreached = false;
                var it_v_it = it_sm.vertexIterator();
                while (it_v_it.next()) |v| {
                    if (vertex_closest_source_vertex.value(v)) |sv| {
                        const r: u32 = @intCast(vertex_sample.getIndex(sv).?);
                        it_vertex_region.valuePtr(v).* = r;
                        regions.items[r].nb_vertices += 1;
                        if (!vertex_sample.contains(v)) {
                            const dist = vertex_closest_source_distance.value(v);
                            if (dist > regions.items[r].farthest_dist) {
                                regions.items[r].farthest_dist = dist;
                                regions.items[r].farthest_vertex = v;
                            }
                        }
                    } else {
                        has_unreached = true;
                    }
                }
                if (has_unreached) {
                    // Seed one sample per connected component of unreached vertices (within cap), then update locally.
                    it_v_it.reset();
                    while (it_v_it.next()) |v| {
                        if (vertex_closest_source_vertex.value(v) != null or bfs_visited.isMarked(v)) continue;
                        bfs_queue.clearRetainingCapacity();
                        bfs_visited.mark(v);
                        try bfs_queue.append(allocator, v);
                        var q_idx: usize = 0;
                        while (q_idx < bfs_queue.items.len) : (q_idx += 1) {
                            const u = bfs_queue.items[q_idx];
                            var dart_it = it_sm.vertexDartIterator(it_sm.dart(u));
                            while (dart_it.next()) |d| {
                                const nv = it_sm.vertex(it_sm.phi1(d));
                                if (vertex_closest_source_vertex.value(nv) == null and !bfs_visited.isMarked(nv)) {
                                    bfs_visited.mark(nv);
                                    try bfs_queue.append(allocator, nv);
                                }
                            }
                        }
                        if (total_added_samples + selected_new_vertices.items.len < max_added_samples) {
                            try selected_new_vertices.append(allocator, v);
                        }
                    }
                    if (selected_new_vertices.items.len > 0) {
                        for (selected_new_vertices.items) |new_v| {
                            try addRepairSample(pd, allocator, vertex_position, &sample_vertices, &vertex_sample, voronoi_added_samples_set, new_v, r_rng);
                            total_added_samples += 1;
                        }
                        repair_iterations += 1;
                        try distance.updateMultiSourceDijkstraDistancesAndSources(
                            allocator,
                            it_sm,
                            selected_new_vertices.items,
                            it_edge_length,
                            &vertex_closest_source_distance,
                            &vertex_closest_source_vertex,
                        );
                        continue;
                    }
                    it_v_it.reset();
                    while (it_v_it.next()) |v| {
                        if (vertex_closest_source_vertex.value(v) == null) {
                            try voronoi_invalid_regions_set.add(v);
                        }
                    }
                    zgp_log.err("Voronoi partition failed: some vertices were not reached by multi-source Dijkstra", .{});
                    return error.UnreachedVertices;
                }
            }

            // 2. Edge pass: count monochromatic edges |E_{rr}| inside each region's primal subcomplex.
            {
                var it_e_it = it_sm.edgeIterator();
                while (it_e_it.next()) |e| {
                    const d = it_sm.dart(e);
                    const r0 = it_vertex_region.value(it_sm.vertex(d));
                    const r1 = it_vertex_region.value(it_sm.vertex(it_sm.phi1(d)));
                    if (r0 == r1) {
                        regions.items[r0].nb_edges += 1;
                    }
                }
            }

            // 3. Face pass: classify each interior triangle of it_sm by its number of distinct vertex labels:
            //    - 1 label  (r, r, r): primal interior face -> increment |F_{rrr}|
            //    - 3 labels (r0, r1, r2): Voronoi vertex    -> record dual triangle & add vertices to voronoi_vertices_set
            //    - 2 labels (2 + 1): Voronoi boundary strip -> count total 2-label faces & add vertices to voronoi_boundaries_set
            {
                var it_f_it = it_sm.faceIterator();
                while (it_f_it.next()) |f| {
                    const d0 = it_sm.dart(f);
                    const d1 = it_sm.phi1(d0);
                    const d2 = it_sm.phi1(d1);
                    const v0 = it_sm.vertex(d0);
                    const v1 = it_sm.vertex(d1);
                    const v2 = it_sm.vertex(d2);
                    const r0 = it_vertex_region.value(v0);
                    const r1 = it_vertex_region.value(v1);
                    const r2 = it_vertex_region.value(v2);

                    if (r0 == r1 and r1 == r2) {
                        regions.items[r0].nb_faces += 1;
                    } else if (r0 != r1 and r1 != r2 and r2 != r0) {
                        try voronoi_vertices.append(allocator, f);
                        regions.items[r0].nb_voronoi_vertices += 1;
                        regions.items[r1].nb_voronoi_vertices += 1;
                        regions.items[r2].nb_voronoi_vertices += 1;
                        try voronoi_vertices_set.add(v0);
                        try voronoi_vertices_set.add(v1);
                        try voronoi_vertices_set.add(v2);
                    } else {
                        nb_total_2label_faces += 1;
                        try voronoi_boundaries_set.add(v0);
                        try voronoi_boundaries_set.add(v1);
                        try voronoi_boundaries_set.add(v2);
                    }
                }
            }

            // ------------------------------------------------------------- //
            // Step B: Trace Voronoi edge strips, detect duplicate           //
            //         adjacency, and pick the middle vertex along each      //
            // ------------------------------------------------------------- //
            var has_duplicate_adjacency = false;

            // Walk every Voronoi edge starting from each of the 3 bichromatic darts of every 3-label face.
            //
            // Orientation & arc-length invariant:
            // - `start_d` points r0 -> r1; `cur_enter = phi2(start_d)` always enters the next face pointing r1 -> r0.
            // - Inside a 2-label face (r1, r0, r_opp), `r_opp` is either r0 or r1, leaving exactly one monochromatic
            //   edge (length l_mono) and one opposite bichromatic exit dart `exit_d` oriented r0 -> r1.
            // - The dual Voronoi segment across that triangle joins the two bichromatic midpoints, so its intrinsic
            //   midsegment length is 0.5 * l_mono.
            // - When `cur_enter` lands immediately on another 3-label face (k = 0 intermediate triangles), the `else`
            //   branch handles it uniformly on the first iteration.
            for (voronoi_vertices.items) |f| {
                const fd = it_sm.dart(f);
                const face_darts: [3]SurfaceMesh.Dart = .{ fd, it_sm.phi1(fd), it_sm.phi_1(fd) };
                for (face_darts) |start_d| {
                    if (visited_3label_dart.isMarked(start_d)) continue; // already traced from the opposite 3-label endpoint
                    visited_3label_dart.mark(start_d);

                    const v_start0 = it_sm.vertex(start_d);
                    const v_start1 = it_sm.vertex(it_sm.phi1(start_d));
                    const r0 = it_vertex_region.value(v_start0);
                    const r1 = it_vertex_region.value(v_start1);

                    strip_edges.clearRetainingCapacity();
                    strip_cumulative_len.clearRetainingCapacity();
                    var cumulative_len: f32 = 0.0;
                    try strip_edges.append(allocator, .{ v_start0, v_start1 });
                    try strip_cumulative_len.append(allocator, cumulative_len);

                    var end_dart: ?SurfaceMesh.Dart = null;
                    var cur_enter = it_sm.phi2(start_d); // goes r1 -> r0
                    while (!it_sm.isBoundaryDart(cur_enter)) {
                        const v_opp = it_sm.vertex(it_sm.phi_1(cur_enter));
                        const r_opp = it_vertex_region.value(v_opp);
                        if (r_opp == r0) {
                            // Face vertices are (r1, r0, r0): monochromatic edge is phi1(cur_enter), bichromatic exit is phi_1(cur_enter).
                            const f_cur = it_sm.face(cur_enter);
                            if (!visited_2label_face.isMarked(f_cur)) {
                                visited_2label_face.mark(f_cur);
                                nb_visited_2label_faces += 1;
                            }
                            const l_mono = it_edge_length.value(it_sm.edge(it_sm.phi1(cur_enter)));
                            const exit_d = it_sm.phi_1(cur_enter); // goes r0 -> r1
                            cumulative_len += 0.5 * l_mono;
                            try strip_edges.append(allocator, .{ it_sm.vertex(exit_d), it_sm.vertex(it_sm.phi1(exit_d)) });
                            try strip_cumulative_len.append(allocator, cumulative_len);
                            cur_enter = it_sm.phi2(exit_d);
                        } else if (r_opp == r1) {
                            // Face vertices are (r1, r0, r1): monochromatic edge is phi_1(cur_enter), bichromatic exit is phi1(cur_enter).
                            const f_cur = it_sm.face(cur_enter);
                            if (!visited_2label_face.isMarked(f_cur)) {
                                visited_2label_face.mark(f_cur);
                                nb_visited_2label_faces += 1;
                            }
                            const l_mono = it_edge_length.value(it_sm.edge(it_sm.phi_1(cur_enter)));
                            const exit_d = it_sm.phi1(cur_enter); // goes r0 -> r1
                            cumulative_len += 0.5 * l_mono;
                            try strip_edges.append(allocator, .{ it_sm.vertex(exit_d), it_sm.vertex(it_sm.phi1(exit_d)) });
                            try strip_cumulative_len.append(allocator, cumulative_len);
                            cur_enter = it_sm.phi2(exit_d);
                        } else {
                            // Reached the opposite 3-label Voronoi vertex (`cur_enter` goes r1 -> r0); mark so it is not traced twice.
                            end_dart = cur_enter;
                            visited_3label_dart.mark(cur_enter);
                            break;
                        }
                    }

                    // Register the unordered region pair {r0, r1}; count > 1 means two regions meet along > 1 Voronoi edge.
                    const pair_key: [2]u32 = .{ @min(r0, r1), @max(r0, r1) };
                    const gop = try adjacent_pairs.getOrPut(allocator, pair_key);
                    if (gop.found_existing) {
                        gop.value_ptr.* += 1;
                        has_duplicate_adjacency = true;
                        invalid_regions.items[r0] = true;
                        invalid_regions.items[r1] = true;
                    } else {
                        gop.value_ptr.* = 1;
                    }
                    regions.items[r0].nb_voronoi_edges += 1;
                    regions.items[r1].nb_voronoi_edges += 1;

                    // Select the middle vertex using the intrinsic arc-length midpoint along the strip:
                    // 1) find the bichromatic edge whose cumulative midsegment position is closest to 0.5 * cumulative_len;
                    // 2) among its two endpoints (v_a in r0, v_b in r1), prefer a vertex strictly interior to the strip
                    //    (not part of any 3-label triangle and not a sample vertex), then non-sample, then closer to its sample.
                    var m_idx: usize = strip_edges.items.len / 2;
                    if (cumulative_len > 0.0) {
                        const target_len = 0.5 * cumulative_len;
                        var best_diff = std.math.inf(f32);
                        for (strip_cumulative_len.items, 0..) |cl, idx| {
                            const diff = @abs(cl - target_len);
                            if (diff < best_diff) {
                                best_diff = diff;
                                m_idx = idx;
                            }
                        }
                    }
                    const v_a = strip_edges.items[m_idx][0];
                    const v_b = strip_edges.items[m_idx][1];
                    const a_strict = !voronoi_vertices_set.contains(v_a) and v_a.index != sample_vertices.items[r0].index;
                    const b_strict = !voronoi_vertices_set.contains(v_b) and v_b.index != sample_vertices.items[r1].index;
                    const middle_vertex = if (a_strict != b_strict)
                        (if (a_strict) v_a else v_b)
                    else blk: {
                        const a_not_sample = v_a.index != sample_vertices.items[r0].index;
                        const b_not_sample = v_b.index != sample_vertices.items[r1].index;
                        if (a_not_sample != b_not_sample) {
                            break :blk if (a_not_sample) v_a else v_b;
                        }
                        break :blk if (vertex_closest_source_distance.value(v_a) <= vertex_closest_source_distance.value(v_b)) v_a else v_b;
                    };

                    // For duplicate-strip repair, prefer `middle_vertex` if it is not already a sample;
                    // otherwise pick the farthest non-sample vertex anywhere along the strip.
                    const repair_vertex: ?SurfaceMesh.Vertex = if (!vertex_sample.contains(middle_vertex))
                        middle_vertex
                    else blk: {
                        var best_rv: ?SurfaceMesh.Vertex = null;
                        var best_rd: f32 = -1.0;
                        for (strip_edges.items) |edge_pair| {
                            for (edge_pair) |sv| {
                                if (!vertex_sample.contains(sv)) {
                                    const d = vertex_closest_source_distance.value(sv);
                                    if (d > best_rd) {
                                        best_rd = d;
                                        best_rv = sv;
                                    }
                                }
                            }
                        }
                        break :blk best_rv;
                    };

                    try voronoi_edges.append(allocator, .{
                        .r0 = r0,
                        .r1 = r1,
                        .start_dart = start_d,
                        .end_dart = end_dart,
                        .middle_vertex = middle_vertex,
                        .repair_vertex = repair_vertex,
                    });
                }
            }

            // Open-mesh boundary pass: walk each virtual boundary loop to
            // 1) count connected arcs of R_r ∩ ∂M and track each region's farthest non-sample boundary vertex, and
            // 2) trace any boundary-to-boundary 2-label strips (those with 0 3-label endpoints) so their 2-label faces
            //    are marked visited and any duplicate {r0, r1} adjacency across them is still caught.
            if (it_sm.nb_boundary_darts > 0) {
                var visited_boundary_dart: SurfaceMesh.DartMarker = try .init(it_sm);
                defer visited_boundary_dart.deinit();

                var it_d_it = it_sm.dartIterator();
                while (it_d_it.next()) |bd| {
                    if (!it_sm.isBoundaryDart(bd) or visited_boundary_dart.isMarked(bd)) continue;

                    var has_transition = false;
                    const first_r = it_vertex_region.value(it_sm.vertex(bd));
                    var loop_it = it_sm.faceDartIterator(bd);
                    while (loop_it.next()) |cd| {
                        visited_boundary_dart.mark(cd);
                        const cur_v = it_sm.vertex(cd);
                        const cur_r = it_vertex_region.value(cur_v);
                        const prev_r = it_vertex_region.value(it_sm.vertex(it_sm.phi_1(cd)));
                        if (cur_r != prev_r) {
                            regions.items[cur_r].nb_boundary_arcs += 1;
                            has_transition = true;
                        }
                        if (!vertex_sample.contains(cur_v)) {
                            const dist = vertex_closest_source_distance.value(cur_v);
                            if (dist > regions.items[cur_r].farthest_boundary_dist) {
                                regions.items[cur_r].farthest_boundary_dist = dist;
                                regions.items[cur_r].farthest_boundary_vertex = cur_v;
                            }
                        }

                        const next_r = it_vertex_region.value(it_sm.vertex(it_sm.phi1(cd)));
                        if (cur_r != next_r) {
                            const enter_d = it_sm.phi2(cd); // interior dart going next_r -> cur_r
                            if (!it_sm.isBoundaryDart(enter_d)) {
                                const f_enter = it_sm.face(enter_d);
                                const r_opp_enter = it_vertex_region.value(it_sm.vertex(it_sm.phi_1(enter_d)));
                                if ((r_opp_enter == cur_r or r_opp_enter == next_r) and !visited_2label_face.isMarked(f_enter)) {
                                    const r0 = cur_r;
                                    const r1 = next_r;
                                    var strip_best_v: ?SurfaceMesh.Vertex = null;
                                    var strip_best_d: f32 = -1.0;
                                    const enter_verts: [2]SurfaceMesh.Vertex = .{ it_sm.vertex(enter_d), it_sm.vertex(it_sm.phi1(enter_d)) };
                                    for (enter_verts) |ev| {
                                        if (!vertex_sample.contains(ev)) {
                                            const ed = vertex_closest_source_distance.value(ev);
                                            if (ed > strip_best_d) {
                                                strip_best_d = ed;
                                                strip_best_v = ev;
                                            }
                                        }
                                    }

                                    var cur_enter = enter_d;
                                    while (!it_sm.isBoundaryDart(cur_enter)) {
                                        const f_cur = it_sm.face(cur_enter);
                                        const v_opp = it_sm.vertex(it_sm.phi_1(cur_enter));
                                        const r_opp = it_vertex_region.value(v_opp);
                                        if (r_opp == r0 or r_opp == r1) {
                                            if (!visited_2label_face.isMarked(f_cur)) {
                                                visited_2label_face.mark(f_cur);
                                                nb_visited_2label_faces += 1;
                                            }
                                            if (!vertex_sample.contains(v_opp)) {
                                                const vd = vertex_closest_source_distance.value(v_opp);
                                                if (vd > strip_best_d) {
                                                    strip_best_d = vd;
                                                    strip_best_v = v_opp;
                                                }
                                            }
                                            cur_enter = if (r_opp == r0)
                                                it_sm.phi2(it_sm.phi_1(cur_enter))
                                            else
                                                it_sm.phi2(it_sm.phi1(cur_enter));
                                        } else {
                                            break;
                                        }
                                    }
                                    const pair_key: [2]u32 = .{ @min(r0, r1), @max(r0, r1) };
                                    const gop = try adjacent_pairs.getOrPut(allocator, pair_key);
                                    if (gop.found_existing) {
                                        gop.value_ptr.* += 1;
                                        has_duplicate_adjacency = true;
                                        invalid_regions.items[r0] = true;
                                        invalid_regions.items[r1] = true;
                                    } else {
                                        gop.value_ptr.* = 1;
                                    }
                                    if (strip_best_v) |sbv| {
                                        const b_gop = try boundary_dup_best.getOrPut(allocator, pair_key);
                                        if (!b_gop.found_existing or strip_best_d > b_gop.value_ptr.dist) {
                                            b_gop.value_ptr.* = .{ .vertex = sbv, .dist = strip_best_d };
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if (!has_transition) {
                        regions.items[first_r].nb_boundary_arcs += 1;
                    }
                }
            }

            // ------------------------------------------------------------- //
            // Step C: Validate disk homeomorphism & single-adjacency, and   //
            //         collect targeted repair candidates if invalid         //
            // ------------------------------------------------------------- //
            var has_non_disk = (nb_visited_2label_faces != nb_total_2label_faces);

            // 1. Any unvisited 2-label face belongs to a closed ring of 2-label faces (e.g. a region wrapping
            //    around a handle or an isolated island with no 3-label Voronoi vertices); target the farthest
            //    non-sample vertex on each unvisited ring to break it in one insertion.
            if (nb_visited_2label_faces != nb_total_2label_faces) {
                var it_f_it = it_sm.faceIterator();
                while (it_f_it.next()) |f| {
                    if (visited_2label_face.isMarked(f)) continue;
                    const d0 = it_sm.dart(f);
                    const v0 = it_sm.vertex(d0);
                    const v1 = it_sm.vertex(it_sm.phi1(d0));
                    const v2 = it_sm.vertex(it_sm.phi_1(d0));
                    const r0 = it_vertex_region.value(v0);
                    const r1 = it_vertex_region.value(v1);
                    const r2 = it_vertex_region.value(v2);
                    if ((r0 != r1 or r1 != r2) and (r0 == r1 or r1 == r2 or r2 == r0)) {
                        const other_r = if (r1 != r0) r1 else r2;
                        invalid_regions.items[r0] = true;
                        invalid_regions.items[other_r] = true;
                        const pair_key: [2]u32 = .{ @min(r0, other_r), @max(r0, other_r) };
                        for ([_]SurfaceMesh.Vertex{ v0, v1, v2 }) |fv| {
                            if (!vertex_sample.contains(fv)) {
                                const fd_dist = vertex_closest_source_distance.value(fv);
                                const l_gop = try closed_loop_best.getOrPut(allocator, pair_key);
                                if (!l_gop.found_existing or fd_dist > l_gop.value_ptr.dist) {
                                    l_gop.value_ptr.* = .{ .vertex = fv, .dist = fd_dist };
                                }
                            }
                        }
                    }
                }
                var loop_it = closed_loop_best.iterator();
                while (loop_it.next()) |entry| {
                    try candidates.append(allocator, .{
                        .vertex = entry.value_ptr.vertex,
                        .priority = 1,
                        .distance = entry.value_ptr.dist,
                        .r0 = entry.key_ptr.*[0],
                        .r1 = entry.key_ptr.*[1],
                    });
                }
            }

            // 2. Monochromatic BFS from each sample vertex to verify c_r = 1 (all |V_r| vertices are reachable
            //    within region r). Run before Euler candidate emission so disconnected regions always target
            //    their detached component rather than a vertex in their main component.
            var has_any_disconnected = false;
            for (0..nb_regions) |r| {
                bfs_queue.clearRetainingCapacity();
                const root = sample_vertices.items[r];
                bfs_visited.mark(root);
                try bfs_queue.append(allocator, root);

                var q_idx: usize = 0;
                while (q_idx < bfs_queue.items.len) : (q_idx += 1) {
                    const u = bfs_queue.items[q_idx];
                    var dart_it = it_sm.vertexDartIterator(it_sm.dart(u));
                    while (dart_it.next()) |d| {
                        const nv = it_sm.vertex(it_sm.phi1(d));
                        if (it_vertex_region.value(nv) == r and !bfs_visited.isMarked(nv)) {
                            bfs_visited.mark(nv);
                            try bfs_queue.append(allocator, nv);
                        }
                    }
                }
                if (@as(i64, @intCast(bfs_queue.items.len)) != regions.items[r].nb_vertices) {
                    invalid_regions.items[r] = true;
                    region_disconnected.items[r] = true;
                    has_non_disk = true;
                    has_any_disconnected = true;
                }
            }

            if (has_any_disconnected) {
                try disconnected_best_v.resize(allocator, nb_regions);
                @memset(disconnected_best_v.items, null);
                try disconnected_best_d.resize(allocator, nb_regions);
                @memset(disconnected_best_d.items, -1.0);

                var it_v_it = it_sm.vertexIterator();
                while (it_v_it.next()) |v| {
                    const r = it_vertex_region.value(v);
                    if (region_disconnected.items[r] and !bfs_visited.isMarked(v) and !vertex_sample.contains(v)) {
                        const dist = vertex_closest_source_distance.value(v);
                        if (dist > disconnected_best_d.items[r]) {
                            disconnected_best_d.items[r] = dist;
                            disconnected_best_v.items[r] = v;
                        }
                    }
                }
                for (0..nb_regions) |r| {
                    if (disconnected_best_v.items[r]) |bv| {
                        try candidates.append(allocator, .{
                            .vertex = bv,
                            .priority = 1,
                            .distance = disconnected_best_d.items[r],
                            .r0 = @intCast(r),
                            .r1 = invalid_index,
                        });
                    }
                }
            }

            // 3. Per-region Euler characteristic & dual degree checks:
            //    Each dual region R_r is a compact orientable 2-manifold with boundary that deformation-retracts
            //    onto K_r = (V_r, E_{rr}, F_{rrr}). Once connected (c_r = 1), χ = V - E + F = 2 - 2g - b = 1
            //    uniquely forces genus g = 0 and b = 1 boundary loop (homeomorphic to a disk).
            //    We also reject nb_boundary_arcs > 1, nb_voronoi_vertices == 0, and interior nb_voronoi_edges < 3.
            for (regions.items, 0..) |reg, r| {
                const chi = reg.nb_vertices - reg.nb_edges + reg.nb_faces;
                if (reg.nb_boundary_arcs > 1) {
                    invalid_regions.items[r] = true;
                    has_non_disk = true;
                    if (!region_disconnected.items[r]) {
                        if (reg.farthest_boundary_vertex orelse reg.farthest_vertex) |bv| {
                            const d = if (reg.farthest_boundary_vertex != null) reg.farthest_boundary_dist else reg.farthest_dist;
                            try candidates.append(allocator, .{
                                .vertex = bv,
                                .priority = 1,
                                .distance = d,
                                .r0 = @intCast(r),
                                .r1 = invalid_index,
                            });
                        }
                    }
                } else if (reg.nb_boundary_arcs > 0 and !it_sm.isBoundaryVertex(sample_vertices.items[r])) {
                    // Enforce that every Voronoi region touching ∂M is centered on a boundary vertex.
                    invalid_regions.items[r] = true;
                    has_non_disk = true;
                    if (!region_disconnected.items[r]) {
                        if (reg.farthest_boundary_vertex orelse reg.farthest_vertex) |bv| {
                            const d = if (reg.farthest_boundary_vertex != null) reg.farthest_boundary_dist else reg.farthest_dist;
                            try candidates.append(allocator, .{
                                .vertex = bv,
                                .priority = 1,
                                .distance = d,
                                .r0 = @intCast(r),
                                .r1 = invalid_index,
                            });
                        }
                    }
                } else if (chi != 1) {
                    invalid_regions.items[r] = true;
                    has_non_disk = true;
                    if (!region_disconnected.items[r]) {
                        if (reg.farthest_vertex) |fv| {
                            try candidates.append(allocator, .{
                                .vertex = fv,
                                .priority = 1,
                                .distance = reg.farthest_dist,
                                .r0 = @intCast(r),
                                .r1 = invalid_index,
                            });
                        }
                    }
                } else if (reg.nb_voronoi_vertices == 0 or (reg.nb_boundary_arcs == 0 and reg.nb_voronoi_edges < 3)) {
                    invalid_regions.items[r] = true;
                    has_non_disk = true;
                    if (!region_disconnected.items[r]) {
                        if (reg.farthest_vertex) |fv| {
                            try candidates.append(allocator, .{
                                .vertex = fv,
                                .priority = 3,
                                .distance = reg.farthest_dist,
                                .r0 = @intCast(r),
                                .r1 = invalid_index,
                            });
                        }
                    }
                }
            }

            // 4. Duplicate adjacency candidates: among strips separating {r_a, r_b}, insert at the strip whose
            //    midpoint `repair_vertex` is farthest from existing samples.
            if (has_duplicate_adjacency) {
                var pair_it = adjacent_pairs.iterator();
                while (pair_it.next()) |entry| {
                    if (entry.value_ptr.* <= 1) continue;
                    const pair_key = entry.key_ptr.*;
                    var best_v: ?SurfaceMesh.Vertex = null;
                    var best_d: f32 = -1.0;
                    for (voronoi_edges.items) |ve| {
                        const ve_key: [2]u32 = .{ @min(ve.r0, ve.r1), @max(ve.r0, ve.r1) };
                        if (ve_key[0] == pair_key[0] and ve_key[1] == pair_key[1]) {
                            if (ve.repair_vertex) |rv| {
                                const d = vertex_closest_source_distance.value(rv);
                                if (d > best_d) {
                                    best_d = d;
                                    best_v = rv;
                                }
                            }
                        }
                    }
                    if (best_v == null) {
                        if (boundary_dup_best.get(pair_key)) |bdb| {
                            best_v = bdb.vertex;
                            best_d = bdb.dist;
                        }
                    }
                    if (best_v == null) {
                        const ra = regions.items[pair_key[0]];
                        const rb = regions.items[pair_key[1]];
                        if (ra.farthest_vertex) |va| {
                            best_v = va;
                            best_d = ra.farthest_dist;
                        }
                        if (rb.farthest_vertex) |vb| {
                            if (rb.farthest_dist > best_d) {
                                best_v = vb;
                                best_d = rb.farthest_dist;
                            }
                        }
                    }
                    if (best_v) |bv| {
                        try candidates.append(allocator, .{
                            .vertex = bv,
                            .priority = 2,
                            .distance = best_d,
                            .r0 = pair_key[0],
                            .r1 = pair_key[1],
                        });
                    }
                }
            }

            // 5. Exit loop if valid; otherwise apply a repair batch whose insertions exclude each candidate's
            //    own region(s), all Voronoi-neighboring regions, and any extrinsic 1-ring neighbor regions.
            if (!has_non_disk and !has_duplicate_adjacency and voronoi_vertices.items.len > 0) {
                if (total_added_samples > 0) {
                    zgp_log.info("Voronoi repair added {d} samples in {d} iterations", .{ total_added_samples, repair_iterations });
                }
                break;
            }

            // Build CSR adjacency over Voronoi regions from `adjacent_pairs` and `closed_loop_best`.
            try region_adj_offsets.resize(allocator, nb_regions + 1);
            @memset(region_adj_offsets.items, 0);
            {
                var pair_it = adjacent_pairs.keyIterator();
                while (pair_it.next()) |pair_key| {
                    region_adj_offsets.items[pair_key[0] + 1] += 1;
                    region_adj_offsets.items[pair_key[1] + 1] += 1;
                }
                var loop_it = closed_loop_best.keyIterator();
                while (loop_it.next()) |pair_key| {
                    region_adj_offsets.items[pair_key[0] + 1] += 1;
                    region_adj_offsets.items[pair_key[1] + 1] += 1;
                }
            }
            for (1..nb_regions + 1) |i| {
                region_adj_offsets.items[i] += region_adj_offsets.items[i - 1];
            }
            try region_adj_cursor.resize(allocator, nb_regions);
            @memcpy(region_adj_cursor.items, region_adj_offsets.items[0..nb_regions]);
            try region_adj_neighbors.resize(allocator, region_adj_offsets.items[nb_regions]);
            {
                var pair_it = adjacent_pairs.keyIterator();
                while (pair_it.next()) |pair_key| {
                    const a = pair_key[0];
                    const b = pair_key[1];
                    region_adj_neighbors.items[region_adj_cursor.items[a]] = b;
                    region_adj_cursor.items[a] += 1;
                    region_adj_neighbors.items[region_adj_cursor.items[b]] = a;
                    region_adj_cursor.items[b] += 1;
                }
                var loop_it = closed_loop_best.keyIterator();
                while (loop_it.next()) |pair_key| {
                    const a = pair_key[0];
                    const b = pair_key[1];
                    region_adj_neighbors.items[region_adj_cursor.items[a]] = b;
                    region_adj_cursor.items[a] += 1;
                    region_adj_neighbors.items[region_adj_cursor.items[b]] = a;
                    region_adj_cursor.items[b] += 1;
                }
            }

            const markRegionAndNeighbors = struct {
                fn mark(
                    r: u32,
                    touched: []bool,
                    offsets: []const u32,
                    neighbors: []const u32,
                ) void {
                    touched[r] = true;
                    for (neighbors[offsets[r]..offsets[r + 1]]) |nr| {
                        touched[nr] = true;
                    }
                }
            }.mark;

            std.mem.sort(RepairCandidate, candidates.items, {}, RepairCandidate.lessThan);
            for (candidates.items) |cand| {
                if (total_added_samples + selected_new_vertices.items.len >= max_added_samples) break;
                if (vertex_sample.contains(cand.vertex)) continue;
                if (region_touched.items[cand.r0]) continue;
                if (cand.r1 != invalid_index and region_touched.items[cand.r1]) continue;

                try selected_new_vertices.append(allocator, cand.vertex);
                markRegionAndNeighbors(cand.r0, region_touched.items, region_adj_offsets.items, region_adj_neighbors.items);
                if (cand.r1 != invalid_index) {
                    markRegionAndNeighbors(cand.r1, region_touched.items, region_adj_offsets.items, region_adj_neighbors.items);
                }
                var v_dart_it = pd.surface_mesh.vertexDartIterator(pd.surface_mesh.dart(cand.vertex));
                while (v_dart_it.next()) |d| {
                    const nv = pd.surface_mesh.vertex(pd.surface_mesh.phi1(d));
                    region_touched.items[it_vertex_region.value(nv)] = true;
                }
            }

            if (selected_new_vertices.items.len == 0) {
                var it_v_it = it_sm.vertexIterator();
                while (it_v_it.next()) |v| {
                    if (invalid_regions.items[it_vertex_region.value(v)]) {
                        try voronoi_invalid_regions_set.add(v);
                    }
                }
                var nb_invalid_regions: u32 = 0;
                for (invalid_regions.items) |is_inv| {
                    if (is_inv) nb_invalid_regions += 1;
                }
                zgp_log.err(
                    "Invalid Voronoi partition after {d} added samples in {d} iterations (limit={d}, non_disk={}, duplicate_adjacency={}, invalid_regions={d}, unvisited_2label_faces={d})",
                    .{ total_added_samples, repair_iterations, max_added_samples, has_non_disk, has_duplicate_adjacency, nb_invalid_regions, nb_total_2label_faces - nb_visited_2label_faces },
                );
                if (has_non_disk) return error.VoronoiRegionNotDisk;
                if (has_duplicate_adjacency) return error.VoronoiRegionMultipleAdjacency;
                return error.InvalidSamplesSurfaceMesh;
            }

            for (selected_new_vertices.items) |new_v| {
                try addRepairSample(pd, allocator, vertex_position, &sample_vertices, &vertex_sample, voronoi_added_samples_set, new_v, r_rng);
                total_added_samples += 1;
            }
            repair_iterations += 1;
            try distance.updateMultiSourceDijkstraDistancesAndSources(
                allocator,
                it_sm,
                selected_new_vertices.items,
                it_edge_length,
                &vertex_closest_source_distance,
                &vertex_closest_source_vertex,
            );
        }

        // ----------------------------------------------------------------- //
        // Step D: Build dual triangulation in samples_surface_mesh          //
        // ----------------------------------------------------------------- //
        const nb_regions = sample_vertices.items.len;
        const ssm = pd.samples_surface_mesh.?;
        // Guard against freeing uninitialized ArrayList slots if an error occurs before `ssm_edge_path.data.fill`.
        var ssm_edge_paths_initialized = false;
        errdefer {
            if (ssm_edge_paths_initialized) {
                var ep_it = pd.ssm_edge_path.data.iterator();
                while (ep_it.next()) |elem| {
                    elem.value_ptr.deinit(allocator);
                }
            }
            ssm.clearRetainingCapacity();
        }

        // Create one vertex per region/sample in `samples_surface_mesh`.
        // The shader indexes these attributes by point ID, including any gaps left by removed samples.
        pd.sample_ssm_vertex, _ = try pd.samples.?.getOrAddData(SurfaceMesh.Vertex, "ssm_vertex");
        pd.ref_direction_per_sample, _ = try pd.samples.?.getOrAddData(Vec3f, "dir_ref_tile");
        pd.normal_per_sample, _ = try pd.samples.?.getOrAddData(Vec3f, "sample_normal");
        const normals = pd.app_ctx.surface_mesh_store.surfaceMeshInfo(pd.surface_mesh).std_datas.vertex_normal;
        const region_ssm_vertex = try allocator.alloc(SurfaceMesh.Vertex, nb_regions);
        defer allocator.free(region_ssm_vertex);
        for (0..nb_regions) |r| {
            const sample = vertex_sample.values()[r];
            const vertex = try ssm.addCell(.vertex);
            pd.ssm_vertex_position.valuePtr(vertex).* = pd.sample_position.value(sample);
            pd.ssm_vertex_sample.valuePtr(vertex).* = sample;
            pd.sample_ssm_vertex.valuePtr(sample).* = vertex;
            const origin = pd.surface_mesh.vertex(pd.sample_surface_point.value(sample).type.vertex);
            const next = pd.surface_mesh.vertex(pd.surface_mesh.phi1(pd.surface_mesh.dart(origin)));
            pd.ref_direction_per_sample.valuePtr(sample).* = vec.normalized(vec.sub(vertex_position.value(next), vertex_position.value(origin)));
            pd.normal_per_sample.valuePtr(sample).* = if (normals) |n| n.value(origin) else @splat(0);
            region_ssm_vertex[r] = vertex;
        }

        // Create one triangular face per 3-label face of `it_sm`, keeping a 1-to-1 dart map from `it_sm` to `ssm`
        // so Voronoi edges can sew `phi2` directly without an endpoint-pair search.
        var it_dart_to_ssm_dart: std.AutoHashMapUnmanaged(SurfaceMesh.Dart, SurfaceMesh.Dart) = .empty;
        defer it_dart_to_ssm_dart.deinit(allocator);
        try it_dart_to_ssm_dart.ensureTotalCapacity(allocator, @intCast(3 * voronoi_vertices.items.len));

        for (voronoi_vertices.items) |f| {
            const d0 = it_sm.dart(f);
            const d1 = it_sm.phi1(d0);
            const d2 = it_sm.phi1(d1);
            const r0 = it_vertex_region.value(it_sm.vertex(d0));
            const r1 = it_vertex_region.value(it_sm.vertex(d1));
            const r2 = it_vertex_region.value(it_sm.vertex(d2));

            const ssm_d0 = try ssm.addUnboundedFace(3);
            const ssm_d1 = ssm.phi1(ssm_d0);
            const ssm_d2 = ssm.phi1(ssm_d1);
            ssm.setDartCell(ssm_d0, region_ssm_vertex[r0]);
            ssm.setDartCell(ssm_d1, region_ssm_vertex[r1]);
            ssm.setDartCell(ssm_d2, region_ssm_vertex[r2]);

            it_dart_to_ssm_dart.putAssumeCapacity(d0, ssm_d0);
            it_dart_to_ssm_dart.putAssumeCapacity(d1, ssm_d1);
            it_dart_to_ssm_dart.putAssumeCapacity(d2, ssm_d2);
        }

        // Sew adjacent dual triangles via `voronoi_edges` (Step B guarantees ssm_d0 is r0 -> r1 and ssm_d1 is r1 -> r0).
        var nb_boundary_edges: u32 = 0;
        for (voronoi_edges.items) |ve| {
            if (ve.end_dart) |end_d| {
                const ssm_d0 = it_dart_to_ssm_dart.get(ve.start_dart).?;
                const ssm_d1 = it_dart_to_ssm_dart.get(end_d).?;
                assert(ssm.vertex(ssm_d0).index == ssm.vertex(ssm.phi1(ssm_d1)).index);
                assert(ssm.vertex(ssm.phi1(ssm_d0)).index == ssm.vertex(ssm_d1).index);
                ssm.phi2Sew(ssm_d0, ssm_d1);
            } else {
                nb_boundary_edges += 1;
            }
        }
        if (nb_boundary_edges > 0) {
            const nb_boundary_faces = try ssm.close();
            zgp_log.info("closed {d} boundary faces in samples_surface_mesh ({d} boundary edges)", .{ nb_boundary_faces, nb_boundary_edges });
        }

        // Finalize cell orbits: `initCells(.vertex)` is needed to set each vertex's representative dart
        // (including the CW-most interior dart invariant on boundary vertices if `close()` added boundary faces).
        try ssm.initCells(.vertex);
        try ssm.initCells(.edge);
        try ssm.initCells(.face);
        pd.ssm_edge_path.data.fill(.empty);
        ssm_edge_paths_initialized = true;

        if (builtin.mode == .debug) {
            const ok = try ssm.checkIntegrity();
            if (!ok) {
                zgp_log.err("Samples SurfaceMesh integrity check failed", .{});
                return error.InvalidSamplesSurfaceMesh;
            }
        }

        // ----------------------------------------------------------------- //
        // Step E: Compute edge paths via middle vertex (soft region bias)   //
        // ----------------------------------------------------------------- //
        const shortest_paths_set = try pd.surface_mesh.getOrAddCellSet(.edge, "shortest_paths");
        shortest_paths_set.clear();

        var sep_ctx: distance.ShortestEdgePathContext = try .init(pd.surface_mesh, edge_length);
        defer sep_ctx.deinit(allocator);

        var path2_vertex_offset: std.AutoHashMapUnmanaged(u32, usize) = .empty;
        defer path2_vertex_offset.deinit(allocator);

        // 3-tier soft penalty keeping `start_v -> middle_vertex` inside `r_start` and `middle_vertex -> end_v`
        // inside `r_end` whenever extrinsically connected, while allowing fallback through `secondary_region` (10x)
        // or other regions (1000x) if intrinsic flips disconnected a region on `pd.surface_mesh`.
        const RegionBiasWeight = struct {
            vertex_region: SurfaceMesh.VertexData(u32),
            preferred_region: u32,
            secondary_region: u32,
            v_start: SurfaceMesh.Vertex,
            v_end: SurfaceMesh.Vertex,

            fn vertexPenalty(self: @This(), v: SurfaceMesh.Vertex) f32 {
                if (v.index == self.v_start.index or v.index == self.v_end.index) return 1.0;
                const r = self.vertex_region.value(v);
                if (r == self.preferred_region) return 1.0;
                if (r == self.secondary_region) return 10.0;
                return 1000.0;
            }

            pub fn edgeWeight(self: @This(), u: SurfaceMesh.Vertex, v: SurfaceMesh.Vertex, base_weight: f32) f32 {
                return base_weight * @max(self.vertexPenalty(u), self.vertexPenalty(v));
            }
        };

        for (voronoi_edges.items) |ve| {
            // Orient the stored edge path consistently with `ssm.dart(ssm_edge)` (required by parameterizeSamplePatches).
            const ssm_edge = ssm.edge(it_dart_to_ssm_dart.get(ve.start_dart).?);
            const e_dart = ssm.dart(ssm_edge);
            const s_start = pd.ssm_vertex_sample.value(ssm.vertex(e_dart));
            const s_end = pd.ssm_vertex_sample.value(ssm.vertex(ssm.phi1(e_dart)));
            const start_v = pd.surface_mesh.vertex(pd.sample_surface_point.value(s_start).type.vertex);
            const end_v = pd.surface_mesh.vertex(pd.sample_surface_point.value(s_end).type.vertex);
            const r_start = it_vertex_region.value(start_v);
            const r_end = it_vertex_region.value(end_v);

            var combined_path: std.ArrayList(SurfaceMesh.Dart) = .empty;
            errdefer combined_path.deinit(allocator);

            // For boundary edges of `ssm` connecting two boundary samples, trace directly along ∂M
            // (with interior on the left via SurfaceMesh's CW-most interior dart invariant) so `ssm` coincides with ∂M.
            if (ve.end_dart == null and pd.surface_mesh.isBoundaryVertex(start_v) and pd.surface_mesh.isBoundaryVertex(end_v)) {
                var cur_v = start_v;
                var steps: u32 = 0;
                while (cur_v.index != end_v.index and steps <= pd.surface_mesh.nb_boundary_darts) : (steps += 1) {
                    const bd_int = pd.surface_mesh.dart(cur_v);
                    assert(pd.surface_mesh.isBoundaryDart(pd.surface_mesh.phi2(bd_int)));
                    try combined_path.append(allocator, bd_int);
                    cur_v = pd.surface_mesh.vertex(pd.surface_mesh.phi1(bd_int));
                }
                if (cur_v.index != end_v.index) {
                    combined_path.clearRetainingCapacity();
                }
            }

            if (combined_path.items.len == 0) {
                var path1 = try sep_ctx.shortestEdgePathBetweenVerticesWeighted(
                    allocator,
                    start_v,
                    ve.middle_vertex,
                    RegionBiasWeight{
                        .vertex_region = it_vertex_region,
                        .preferred_region = r_start,
                        .secondary_region = r_end,
                        .v_start = start_v,
                        .v_end = ve.middle_vertex,
                    },
                );
                defer path1.deinit(allocator);

                var path2 = try sep_ctx.shortestEdgePathBetweenVerticesWeighted(
                    allocator,
                    ve.middle_vertex,
                    end_v,
                    RegionBiasWeight{
                        .vertex_region = it_vertex_region,
                        .preferred_region = r_end,
                        .secondary_region = r_start,
                        .v_start = ve.middle_vertex,
                        .v_end = end_v,
                    },
                );
                defer path2.deinit(allocator);

                // Concatenate `path1` (start_v -> middle_vertex) and `path2` (middle_vertex -> end_v) with loop erasure:
                // find the first vertex along `path1` that also appears in `path2` and splice there, eliminating any
                // backtracking hairpin around `middle_vertex` so the resulting edge path is strictly simple.
                if (path1.items.len == 0) {
                    combined_path = path2;
                    path2 = .empty; // transfer ownership so defer path2.deinit is a no-op
                } else if (path2.items.len == 0) {
                    combined_path = path1;
                    path1 = .empty;
                } else {
                    path2_vertex_offset.clearRetainingCapacity();
                    try path2_vertex_offset.put(allocator, ve.middle_vertex.index, 0);
                    for (path2.items, 0..) |d, j| {
                        try path2_vertex_offset.put(allocator, pd.surface_mesh.vertex(pd.surface_mesh.phi1(d)).index, j + 1);
                    }

                    var splice_i: usize = path1.items.len;
                    var splice_j: usize = 0;
                    if (path2_vertex_offset.get(start_v.index)) |j| {
                        splice_i = 0;
                        splice_j = j;
                    } else {
                        for (path1.items, 0..) |d, k| {
                            const v_idx = pd.surface_mesh.vertex(pd.surface_mesh.phi1(d)).index;
                            if (path2_vertex_offset.get(v_idx)) |j| {
                                splice_i = k + 1;
                                splice_j = j;
                                break;
                            }
                        }
                    }

                    try combined_path.ensureTotalCapacity(allocator, splice_i + (path2.items.len - splice_j));
                    combined_path.appendSliceAssumeCapacity(path1.items[0..splice_i]);
                    combined_path.appendSliceAssumeCapacity(path2.items[splice_j..]);
                }
            }

            for (combined_path.items) |pathd| {
                try shortest_paths_set.add(pd.surface_mesh.edge(pathd));
            }
            pd.ssm_edge_path.valuePtr(ssm_edge).* = combined_path;
        }
        pd.app_ctx.surface_mesh_store.surfaceMeshCellSetUpdated(pd.surface_mesh, .edge, shortest_paths_set);
        pd.app_ctx.surface_mesh_store.surfaceMeshDataUpdated(pd.surface_mesh, .vertex, i32, pd.samplesID_per_vertex);
        pd.app_ctx.point_cloud_store.pointCloudDataUpdated(pd.samples.?, SurfaceMesh.Vertex, pd.sample_ssm_vertex);
        pd.app_ctx.point_cloud_store.pointCloudDataUpdated(pd.samples.?, Vec3f, pd.ref_direction_per_sample);
        pd.app_ctx.point_cloud_store.pointCloudDataUpdated(pd.samples.?, Vec3f, pd.normal_per_sample);
        pd.app_ctx.point_cloud_store.pointCloudDataUpdated(pd.samples.?, Vec2f, pd.samples_texture_position);
        pd.samples_connected = true;
        pd.app_ctx.view.requestRedraw();

        const elapsed: f64 = @floatFromInt(std.Io.Timestamp.untilNow(t, pd.app_ctx.io, .real).nanoseconds);
        zgp_log.info("Samples SurfaceMesh computed in : {d:.3}ms", .{elapsed / std.time.ns_per_ms});
    }

    pub fn parameterizeSamplePatches(
        pd: *ParameterizationData,
        vertex_position: SurfaceMesh.VertexData(Vec3f),
        slim_config: parameterization.SlimConfig,
    ) !void {
        if (!pd.samples_connected) {
            return error.SamplesNotConnected;
        }
        if (pd.it_ctx == null) {
            return error.IntrinsicTriangulationNotInitialized;
        }

        const allocator = pd.app_ctx.allocator;
        const sm = pd.surface_mesh;
        const ssm = pd.samples_surface_mesh.?;
        const it_ctx = &pd.it_ctx.?;
        const it_sm = it_ctx.intrinsic_surface_mesh;

        if (!pd.uv_computed) {
            pd.triangle_dart, _ = try sm.getOrAddData(.face, SurfaceMesh.Dart, "triangle_dart");
            pd.triangle_uvs, _ = try sm.getOrAddData(.face, TriangleUVs, "triangle_uvs");
        }

        const t = std.Io.Timestamp.now(pd.app_ctx.io, .real);

        // init the triangle canonical Dart & UVs data
        var sm_f_it = sm.faceIterator();
        while (sm_f_it.next()) |f| {
            pd.triangle_dart.valuePtr(f).* = sm.dart(f);
            pd.triangle_uvs.valuePtr(f).* = .init();
        }

        const PatchJob = struct {
            ssm_v: SurfaceMesh.Vertex,
            sample: u32,
            origin_v: SurfaceMesh.Vertex,
            patch: parameterization.PatchMesh,
            faces: []SurfaceMesh.Face,
            local_to_global_v: []SurfaceMesh.Vertex,
            boundary_segments_local: [][2]u32,

            fn deinit(job: *@This(), alloc: std.mem.Allocator) void {
                job.patch.deinit(alloc);
                alloc.free(job.faces);
                alloc.free(job.local_to_global_v);
                alloc.free(job.boundary_segments_local);
            }
        };

        const PatchResult = struct {
            uvs: []Vec2f = &.{},
            boundary_dists: []f32 = &.{},
            status: parameterization.PatchStatus = .non_disk_fallback,
            slim_iterations: u32 = 0,
            err: ?anyerror = null,

            fn deinit(res: *@This(), alloc: std.mem.Allocator) void {
                if (res.uvs.len > 0) alloc.free(res.uvs);
                if (res.boundary_dists.len > 0) alloc.free(res.boundary_dists);
            }
        };

        var jobs: std.ArrayList(PatchJob) = .empty;
        defer {
            for (jobs.items) |*job| job.deinit(allocator);
            jobs.deinit(allocator);
        }

        var problematic_faces = try sm.getOrAddCellSet(.face, "problematic_faces");
        problematic_faces.clear();
        var problematic_vertices = try sm.getOrAddCellSet(.vertex, "problematic_vertices");
        problematic_vertices.clear();

        // ----------------------------------------------------------------- //
        // Stage 1: Sequential patch extraction & slot registration          //
        // ----------------------------------------------------------------- //
        var patch_boundary_edge_indices: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
        defer patch_boundary_edge_indices.deinit(allocator);
        var patch_boundary_segments_global: std.ArrayList([2]SurfaceMesh.Vertex) = .empty;
        defer patch_boundary_segments_global.deinit(allocator);
        var patch_faces: std.ArrayList(SurfaceMesh.Face) = .empty;
        defer patch_faces.deinit(allocator);
        var patch_faces_visited: SurfaceMesh.FaceMarker = try .init(sm);
        defer patch_faces_visited.deinit();

        var local_to_global_v: std.ArrayList(SurfaceMesh.Vertex) = .empty;
        defer local_to_global_v.deinit(allocator);
        var global_to_local: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        defer global_to_local.deinit(allocator);

        var ssm_v_it = ssm.vertexIterator();
        while (ssm_v_it.next()) |ssm_v| {
            const sample = pd.ssm_vertex_sample.value(ssm_v);
            const origin_v = sm.vertex(pd.sample_surface_point.value(sample).type.vertex);

            // Collect the extrinsic edges that delimit the 1-ring patch around origin_v.
            patch_boundary_edge_indices.clearRetainingCapacity();
            patch_boundary_segments_global.clearRetainingCapacity();
            {
                const appendPath = struct {
                    fn call(
                        alloc: std.mem.Allocator,
                        surf: *const SurfaceMesh,
                        edge_path: std.ArrayList(SurfaceMesh.Dart),
                        edge_set: *std.AutoArrayHashMapUnmanaged(u32, void),
                        segs: *std.ArrayList([2]SurfaceMesh.Vertex),
                    ) !void {
                        for (edge_path.items) |dart| {
                            try edge_set.put(alloc, surf.edge(dart).index, {});
                            try segs.append(alloc, .{
                                surf.vertex(dart),
                                surf.vertex(surf.phi1(dart)),
                            });
                        }
                    }
                }.call;

                var dart_it = ssm.vertexDartIterator(ssm.dart(ssm_v));
                while (dart_it.next()) |d| {
                    if (ssm.isBoundaryDart(d)) continue;
                    const d1 = ssm.phi1(d);
                    try appendPath(allocator, sm, pd.ssm_edge_path.value(ssm.edge(d1)), &patch_boundary_edge_indices, &patch_boundary_segments_global);
                }
            }

            // Flood-fill extrinsic faces from origin_v without crossing boundary edges.
            patch_faces.clearRetainingCapacity();
            {
                var problematic = false;
                var origin_dart_it = sm.vertexDartIterator(sm.dart(origin_v));
                while (origin_dart_it.next()) |d| {
                    if (sm.isBoundaryDart(d)) continue;
                    const f = sm.face(d);
                    if (!patch_faces_visited.isMarked(f)) {
                        patch_faces_visited.mark(f);
                        try patch_faces.append(allocator, f);
                        pd.triangle_uvs.valuePtr(f).registerSample(sample) catch {
                            try problematic_faces.add(f);
                            problematic = true;
                        };
                    }
                }
                var i: usize = 0;
                while (i < patch_faces.items.len) : (i += 1) {
                    const f = patch_faces.items[i];
                    var face_dart_it = sm.faceDartIterator(sm.dart(f));
                    while (face_dart_it.next()) |d| {
                        if (patch_boundary_edge_indices.contains(sm.edge(d).index)) {
                            continue;
                        }
                        const d2 = sm.phi2(d);
                        if (sm.isBoundaryDart(d2)) {
                            continue;
                        }
                        const nf = sm.face(d2);
                        if (!patch_faces_visited.isMarked(nf)) {
                            patch_faces_visited.mark(nf);
                            try patch_faces.append(allocator, nf);
                            pd.triangle_uvs.valuePtr(nf).registerSample(sample) catch {
                                try problematic_faces.add(nf);
                                problematic = true;
                            };
                        }
                    }
                }
                if (problematic and patch_faces.items.len > 1000) {
                    try problematic_vertices.add(origin_v);
                }
                for (patch_faces.items) |f| {
                    patch_faces_visited.unmark(f);
                }
            }

            if (patch_faces.items.len == 0) continue;

            var patch_mesh = try parameterization.PatchMesh.initFromExtrinsicFaces(
                allocator,
                sm,
                vertex_position,
                patch_faces.items,
                origin_v,
                &local_to_global_v,
                &global_to_local,
            );
            errdefer patch_mesh.deinit(allocator);

            const faces_owned = try allocator.dupe(SurfaceMesh.Face, patch_faces.items);
            errdefer allocator.free(faces_owned);

            const l2g_owned = try allocator.dupe(SurfaceMesh.Vertex, local_to_global_v.items);
            errdefer allocator.free(l2g_owned);

            var bdry_segs_local: std.ArrayList([2]u32) = try .initCapacity(allocator, patch_boundary_segments_global.items.len);
            errdefer bdry_segs_local.deinit(allocator);
            for (patch_boundary_segments_global.items) |seg| {
                const l0 = global_to_local.get(seg[0].index) orelse continue;
                const l1 = global_to_local.get(seg[1].index) orelse continue;
                bdry_segs_local.appendAssumeCapacity(.{ l0, l1 });
            }
            const bdry_segs_owned = try bdry_segs_local.toOwnedSlice(allocator);
            errdefer allocator.free(bdry_segs_owned);

            try jobs.append(allocator, .{
                .ssm_v = ssm_v,
                .sample = sample,
                .origin_v = origin_v,
                .patch = patch_mesh,
                .faces = faces_owned,
                .local_to_global_v = l2g_owned,
                .boundary_segments_local = bdry_segs_owned,
            });
        }

        // ----------------------------------------------------------------- //
        // Stage 2: Parallel log-map warm start + Tutte/SLIM + dist-to-bdry  //
        // ----------------------------------------------------------------- //
        const results = try allocator.alloc(PatchResult, jobs.items.len);
        @memset(results, .{});
        defer {
            for (results) |*res| res.deinit(allocator);
            allocator.free(results);
        }

        const DartInfo = struct {
            const DartInfo = @This();
            dart: SurfaceMesh.Dart,
            distance: f32,
            uv: [2]f64,
            global_angle: f64,
            pub fn cmp(_: void, a: DartInfo, b: DartInfo) std.math.Order {
                const distance_order = std.math.order(a.distance, b.distance);
                if (distance_order != .eq) return distance_order;
                return std.math.order(a.dart, b.dart);
            }
        };
        const DartQueue = std.PriorityQueue(DartInfo, void, DartInfo.cmp);

        const DistInfo = struct {
            const DistInfo = @This();
            v: SurfaceMesh.Vertex,
            distance: f32,
            pub fn cmp(_: void, a: DistInfo, b: DistInfo) std.math.Order {
                const distance_order = std.math.order(a.distance, b.distance);
                if (distance_order != .eq) return distance_order;
                return std.math.order(a.v.index, b.v.index);
            }
        };
        const DistQueue = std.PriorityQueue(DistInfo, void, DistInfo.cmp);

        const WorkerContext = struct {
            allocator: std.mem.Allocator,
            it_ctx: *const intrinsic_triangulation.ITContext,
            it_sm: *const SurfaceMesh,
            slim_config: parameterization.SlimConfig,
            jobs: []const PatchJob,
            results: []PatchResult,
            next_job: *std.atomic.Value(usize),

            fn run(ctx: *const @This()) void {
                var scratch_arena = std.heap.ArenaAllocator.init(ctx.allocator);
                defer scratch_arena.deinit();

                var dart_queue: DartQueue = .empty;
                defer dart_queue.deinit(ctx.allocator);
                var dist_queue: DistQueue = .empty;
                defer dist_queue.deinit(ctx.allocator);
                var visited_it: std.AutoHashMapUnmanaged(u32, void) = .empty;
                defer visited_it.deinit(ctx.allocator);
                var patch_g2l: std.AutoHashMapUnmanaged(u32, u32) = .empty;
                defer patch_g2l.deinit(ctx.allocator);
                var uv_f64: std.ArrayList([2]f64) = .empty;
                defer uv_f64.deinit(ctx.allocator);
                var d_center_f64: std.ArrayList(f64) = .empty;
                defer d_center_f64.deinit(ctx.allocator);
                var d_boundary_f64: std.ArrayList(f64) = .empty;
                defer d_boundary_f64.deinit(ctx.allocator);
                var rim_verts: std.ArrayList(u32) = .empty;
                defer rim_verts.deinit(ctx.allocator);

                while (true) {
                    const job_idx = ctx.next_job.fetchAdd(1, .monotonic);
                    if (job_idx >= ctx.jobs.len) break;

                    _ = scratch_arena.reset(.retain_capacity);
                    const job = &ctx.jobs[job_idx];
                    const res = &ctx.results[job_idx];

                    processJob(
                        ctx.allocator,
                        scratch_arena.allocator(),
                        ctx.it_ctx,
                        ctx.it_sm,
                        ctx.slim_config,
                        job,
                        res,
                        &dart_queue,
                        &dist_queue,
                        &visited_it,
                        &patch_g2l,
                        &uv_f64,
                        &d_center_f64,
                        &d_boundary_f64,
                        &rim_verts,
                    ) catch |err| {
                        res.err = err;
                    };
                }
            }

            fn processJob(
                alloc: std.mem.Allocator,
                scratch_alloc: std.mem.Allocator,
                it_c: *const intrinsic_triangulation.ITContext,
                it_surf: *const SurfaceMesh,
                config: parameterization.SlimConfig,
                job: *const PatchJob,
                res: *PatchResult,
                dart_queue: *DartQueue,
                dist_queue: *DistQueue,
                visited_it: *std.AutoHashMapUnmanaged(u32, void),
                patch_g2l: *std.AutoHashMapUnmanaged(u32, u32),
                uv_f64: *std.ArrayList([2]f64),
                d_center_f64: *std.ArrayList(f64),
                d_boundary_f64: *std.ArrayList(f64),
                rim_verts: *std.ArrayList(u32),
            ) !void {
                const nb_v = job.patch.nb_vertices;
                try uv_f64.resize(alloc, nb_v);
                @memset(uv_f64.items, .{ 0.0, 0.0 });
                try d_center_f64.resize(alloc, nb_v);
                @memset(d_center_f64.items, 0.0);

                patch_g2l.clearRetainingCapacity();
                try patch_g2l.ensureTotalCapacity(alloc, nb_v);
                for (job.local_to_global_v, 0..) |gv, li| {
                    patch_g2l.putAssumeCapacity(gv.index, @intCast(li));
                }

                // Compute intrinsic Delaunay Dijkstra log-map and center distances on local patch vertices.
                visited_it.clearRetainingCapacity();
                dart_queue.clearRetainingCapacity();

                try visited_it.put(alloc, job.origin_v.index, {});
                uv_f64.items[job.patch.origin_local] = .{ 0.0, 0.0 };
                d_center_f64.items[job.patch.origin_local] = 0.0;
                var remaining_patch_vertices: usize = nb_v - 1;

                if (remaining_patch_vertices > 0) {
                    var dart_it = it_surf.vertexDartIterator(it_surf.dart(job.origin_v));
                    while (dart_it.next()) |d| {
                        try dart_queue.push(alloc, .{
                            .dart = d,
                            .distance = it_c.intrinsic_edge_length.value(it_surf.edge(d)),
                            .uv = .{ 0.0, 0.0 },
                            .global_angle = it_c.normalizedHalfedgeAngle(d),
                        });
                    }

                    while (dart_queue.pop()) |d_info| {
                        const pointed_v = it_surf.vertex(it_surf.phi1(d_info.dart));
                        const gop = try visited_it.getOrPut(alloc, pointed_v.index);
                        if (gop.found_existing) continue;

                        const l: f64 = @floatCast(it_c.intrinsic_edge_length.value(it_surf.edge(d_info.dart)));
                        const uv = [2]f64{
                            d_info.uv[0] + l * @cos(d_info.global_angle),
                            d_info.uv[1] + l * @sin(d_info.global_angle),
                        };

                        if (patch_g2l.get(pointed_v.index)) |li| {
                            uv_f64.items[li] = uv;
                            d_center_f64.items[li] = @floatCast(d_info.distance);
                            remaining_patch_vertices -= 1;
                            if (remaining_patch_vertices == 0) break;
                        }

                        const a_prev = it_c.normalizedHalfedgeAngle(it_surf.phi2(d_info.dart));

                        var out_it = it_surf.vertexDartIterator(it_surf.dart(pointed_v));
                        while (out_it.next()) |out_d| {
                            const nv = it_surf.vertex(it_surf.phi1(out_d));
                            if (visited_it.contains(nv.index)) continue;

                            const a = it_c.normalizedHalfedgeAngle(out_d);
                            const delta_a = a - a_prev;
                            try dart_queue.push(alloc, .{
                                .dart = out_d,
                                .distance = d_info.distance + it_c.intrinsic_edge_length.value(it_surf.edge(out_d)),
                                .uv = uv,
                                .global_angle = @mod(d_info.global_angle + delta_a + std.math.pi, std.math.tau),
                            });
                        }
                    }
                }

                // Multi-source Dijkstra from the patch's interior rim vertices on M_IT for center-biased SLIM weights.
                const use_center_bias = job.patch.is_disk and config.boundary_weight_min < 1.0 - 1e-12 and job.boundary_segments_local.len > 0;
                var d_center_slice: ?[]const f64 = null;
                var d_boundary_slice: ?[]const f64 = null;
                if (use_center_bias) {
                    try d_boundary_f64.resize(alloc, nb_v);
                    @memset(d_boundary_f64.items, 0.0);

                    visited_it.clearRetainingCapacity();
                    dist_queue.clearRetainingCapacity();
                    rim_verts.clearRetainingCapacity();

                    for (job.boundary_segments_local) |seg| {
                        inline for (seg) |rv| {
                            const gv = job.local_to_global_v[rv];
                            const gop = try visited_it.getOrPut(alloc, gv.index);
                            if (!gop.found_existing) {
                                try rim_verts.append(alloc, rv);
                            }
                        }
                    }

                    var remaining_interior: usize = nb_v - rim_verts.items.len;
                    if (remaining_interior > 0) {
                        for (rim_verts.items) |rv| {
                            const gv = job.local_to_global_v[rv];
                            var b_dart_it = it_surf.vertexDartIterator(it_surf.dart(gv));
                            while (b_dart_it.next()) |d| {
                                const nv = it_surf.vertex(it_surf.phi1(d));
                                if (visited_it.contains(nv.index)) continue;
                                try dist_queue.push(alloc, .{
                                    .v = nv,
                                    .distance = it_c.intrinsic_edge_length.value(it_surf.edge(d)),
                                });
                            }
                        }

                        while (dist_queue.pop()) |node| {
                            const gop = try visited_it.getOrPut(alloc, node.v.index);
                            if (gop.found_existing) continue;

                            if (patch_g2l.get(node.v.index)) |li| {
                                d_boundary_f64.items[li] = @floatCast(node.distance);
                                remaining_interior -= 1;
                                if (remaining_interior == 0) break;
                            }

                            var out_it = it_surf.vertexDartIterator(it_surf.dart(node.v));
                            while (out_it.next()) |out_d| {
                                const nv = it_surf.vertex(it_surf.phi1(out_d));
                                if (visited_it.contains(nv.index)) continue;
                                try dist_queue.push(alloc, .{
                                    .v = nv,
                                    .distance = node.distance + it_c.intrinsic_edge_length.value(it_surf.edge(out_d)),
                                });
                            }
                        }
                    }

                    d_center_slice = d_center_f64.items;
                    d_boundary_slice = d_boundary_f64.items;
                }

                // Optimize / ensure injectivity on the extrinsic patch triangulation.
                const solve_res = try parameterization.parameterizePatch(
                    scratch_alloc,
                    &job.patch,
                    uv_f64.items,
                    d_center_slice,
                    d_boundary_slice,
                    config,
                );
                res.status = solve_res.status;
                res.slim_iterations = solve_res.slim_iterations;

                // Allocate output slices and convert UVs to f32.
                res.uvs = try alloc.alloc(Vec2f, nb_v);
                res.boundary_dists = try alloc.alloc(f32, nb_v);
                for (uv_f64.items, 0..) |uv_d, vi| {
                    res.uvs[vi] = .{ @floatCast(uv_d[0]), @floatCast(uv_d[1]) };
                }

                // Compute boundary distances in UV space and normalize to [0, 1], keeping UV origin on origin_v.
                for (0..nb_v) |vi| {
                    const p = res.uvs[vi];
                    var min_dist_sq = std.math.floatMax(f32);
                    for (job.boundary_segments_local) |seg| {
                        const a = res.uvs[seg[0]];
                        const b = res.uvs[seg[1]];
                        const d2 = if (vec.squaredNorm(vec.sub(b, a)) > 1e-24)
                            geometry_utils.squaredDistanceSegmentPoint(a, b, p)
                        else
                            vec.squaredNorm(vec.sub(p, a));
                        if (d2 < min_dist_sq) {
                            min_dist_sq = d2;
                        }
                    }
                    res.boundary_dists[vi] = if (job.boundary_segments_local.len > 0) @sqrt(min_dist_sq) else 0.0;
                }

                var max_dist: f32 = 0.0;
                for (res.boundary_dists) |d| {
                    if (d > max_dist) max_dist = d;
                }
                if (max_dist > 0.0) {
                    for (res.boundary_dists) |*d| {
                        d.* /= max_dist;
                    }
                }
            }
        };

        if (jobs.items.len > 0) {
            const cpu_count: usize = if (builtin.single_threaded) 1 else @max(1, std.Thread.getCpuCount() catch 1);
            const nb_workers = @min(jobs.items.len, cpu_count);
            var next_job: std.atomic.Value(usize) = .init(0);
            const worker_ctx = WorkerContext{
                .allocator = allocator,
                .it_ctx = it_ctx,
                .it_sm = it_sm,
                .slim_config = slim_config,
                .jobs = jobs.items,
                .results = results,
                .next_job = &next_job,
            };

            var wg: std.Io.Group = .init;
            for (1..nb_workers) |_| {
                wg.async(pd.app_ctx.io, WorkerContext.run, .{&worker_ctx});
            }
            WorkerContext.run(&worker_ctx);
            try wg.await(pd.app_ctx.io);
        }

        // Check for any worker errors before writing back results.
        for (results) |res| {
            if (res.err) |err| return err;
        }

        // ----------------------------------------------------------------- //
        // Stage 3: Sequential write-back, diagnostics & logging             //
        // ----------------------------------------------------------------- //
        var warm_start_samples = try ssm.getOrAddCellSet(.vertex, "slim_warm_start_samples");
        warm_start_samples.clear();
        var tutte_fallback_samples = try ssm.getOrAddCellSet(.vertex, "tutte_fallback_samples");
        tutte_fallback_samples.clear();
        var fixed_boundary_samples = try ssm.getOrAddCellSet(.vertex, "fixed_boundary_fallback_samples");
        fixed_boundary_samples.clear();
        var non_disk_samples = try ssm.getOrAddCellSet(.vertex, "non_disk_patch_samples");
        non_disk_samples.clear();

        var count_warm_start: usize = 0;
        var count_tutte_free: usize = 0;
        var count_fixed_boundary: usize = 0;
        var count_non_disk: usize = 0;
        var total_slim_iters: usize = 0;

        for (jobs.items, results) |job, res| {
            total_slim_iters += res.slim_iterations;
            switch (res.status) {
                .slim_warm_start => {
                    count_warm_start += 1;
                    try warm_start_samples.add(job.ssm_v);
                },
                .tutte_free_slim => {
                    count_tutte_free += 1;
                    try tutte_fallback_samples.add(job.ssm_v);
                },
                .tutte_fixed_boundary_slim => {
                    count_fixed_boundary += 1;
                    try fixed_boundary_samples.add(job.ssm_v);
                },
                .non_disk_fallback => {
                    count_non_disk += 1;
                    try non_disk_samples.add(job.ssm_v);
                    try problematic_vertices.add(job.origin_v);
                    zgp_log.warn("Sample {d} (vertex {d}) patch failed disk topology check; keeping log-map UVs", .{ job.sample, job.origin_v.index });
                },
            }

            for (job.faces, job.patch.tris) |f, tri| {
                const tri_uvs = pd.triangle_uvs.valuePtr(f);
                const slot = for (tri_uvs.samples, 0..) |s, idx| {
                    if (s == job.sample) break idx;
                } else continue;
                tri_uvs.uvs[slot] = .{
                    res.uvs[tri[0]],
                    res.uvs[tri[1]],
                    res.uvs[tri[2]],
                };
                tri_uvs.distance_to_boundary[slot] = .{
                    res.boundary_dists[tri[0]],
                    res.boundary_dists[tri[1]],
                    res.boundary_dists[tri[2]],
                };
            }
        }

        pd.app_ctx.surface_mesh_store.surfaceMeshCellSetUpdated(sm, .face, problematic_faces);
        pd.app_ctx.surface_mesh_store.surfaceMeshCellSetUpdated(sm, .vertex, problematic_vertices);
        pd.app_ctx.surface_mesh_store.surfaceMeshCellSetUpdated(ssm, .vertex, warm_start_samples);
        pd.app_ctx.surface_mesh_store.surfaceMeshCellSetUpdated(ssm, .vertex, tutte_fallback_samples);
        pd.app_ctx.surface_mesh_store.surfaceMeshCellSetUpdated(ssm, .vertex, fixed_boundary_samples);
        pd.app_ctx.surface_mesh_store.surfaceMeshCellSetUpdated(ssm, .vertex, non_disk_samples);
        pd.app_ctx.view.requestRedraw();

        pd.app_ctx.surface_mesh_store.surfaceMeshDataUpdated(sm, .face, SurfaceMesh.Dart, pd.triangle_dart);
        pd.uv_computed = true;
        pd.app_ctx.surface_mesh_store.surfaceMeshDataUpdated(sm, .face, TriangleUVs, pd.triangle_uvs);

        const elapsed: f64 = @floatFromInt(std.Io.Timestamp.untilNow(t, pd.app_ctx.io, .real).nanoseconds);
        const avg_iters: f64 = if (jobs.items.len > 0)
            @as(f64, @floatFromInt(total_slim_iters)) / @as(f64, @floatFromInt(jobs.items.len))
        else
            0.0;
        zgp_log.info(
            "Patches parameterized in {d:.3}ms ({d} total: {d} warm-start, {d} tutte+free-SLIM, {d} fixed-bdry-SLIM, {d} non-disk; avg {d:.2} SLIM iters)",
            .{ elapsed / std.time.ns_per_ms, jobs.items.len, count_warm_start, count_tutte_free, count_fixed_boundary, count_non_disk, avg_iters },
        );
    }

    const Distortion = struct {
        shearing: f64 = 0,
        area: f64 = 0,
        total: f64 = 0,
    };

    fn patchDistortion(F: Mat3d) Distortion {
        // tr(F Fᵀ) is the sum of the squared column lengths.
        const trace = vec.dot(F[0], F[0]) + vec.dot(F[1], F[1]) + vec.dot(F[2], F[2]);
        const det = vec.dot(F[0], vec.cross(F[1], F[2]));
        const root = std.math.cbrt(det);
        return .{
            .shearing = trace,
            .area = det * det,
            .total = @max(0.0, trace - 3.0 * root * root),
        };
    }

    fn logDistortion(value: f64) f32 {
        return @floatCast(@log10(@max(value, 1e-14)));
    }

    fn computeTriangleDistortion(
        pd: *const ParameterizationData,
        vertex_position: SurfaceMesh.VertexData(Vec3f),
    ) void {
        const sm = pd.surface_mesh;
        var shearing = pd.face_shearing.?;
        var area = pd.face_area_distortion.?;
        var total = pd.face_distortions.?;
        var face_it = sm.faceIterator();
        while (face_it.next()) |face| {
            const d = pd.triangle_dart.value(face);
            const positions = [3]Vec3f{
                vertex_position.value(sm.vertex(d)),
                vertex_position.value(sm.vertex(sm.phi1(d))),
                vertex_position.value(sm.vertex(sm.phi_1(d))),
            };
            const edge_01 = vec.sub(positions[1], positions[0]);
            const edge_02 = vec.sub(positions[2], positions[0]);
            const normal = vec.normalized(vec.cross(edge_01, edge_02));
            const X = mat.cast(f64, Mat3f{ edge_01, edge_02, normal });

            var closest_distortion: Distortion = .{};
            var closest_distance_sq = std.math.inf(f32);
            const triangle_uvs = pd.triangle_uvs.value(face);
            for (triangle_uvs.samples, triangle_uvs.uvs) |sample, uvs| {
                if (sample == invalid_index) continue;

                // Each patch is centered at its own UV origin.
                const centroid = vec.mulScalar(vec.add(vec.add(uvs[0], uvs[1]), uvs[2]), 1.0 / 3.0);
                const distance_sq = vec.dot(centroid, centroid);
                if (distance_sq >= closest_distance_sq) continue;

                var extended_uvs: [3]Vec3f = undefined;
                for (uvs, &extended_uvs) |uv, *extended| {
                    extended.* = .{ uv[0], uv[1], 0.0 };
                }
                const uv_edge_01 = vec.sub(extended_uvs[1], extended_uvs[0]);
                const uv_edge_02 = vec.sub(extended_uvs[2], extended_uvs[0]);
                const uv_normal: Vec3f = .{ 0.0, 0.0, 1.0 };
                const U: Mat3f = .{ uv_edge_01, uv_edge_02, uv_normal };

                // Eq. (4): F maps the extended UV basis to the geometric basis.
                const U_inv = eigen.computeInverse3d(mat.cast(f64, U)) orelse continue;
                const F = mat.mul(X, U_inv);
                closest_distance_sq = distance_sq;
                closest_distortion = patchDistortion(F);
            }
            shearing.valuePtr(face).* = logDistortion(closest_distortion.shearing);
            area.valuePtr(face).* = logDistortion(closest_distortion.area);
            total.valuePtr(face).* = logDistortion(closest_distortion.total);
        }
        for ([_]SurfaceMesh.FaceData(f32){ shearing, area, total }) |data| {
            pd.app_ctx.surface_mesh_store.surfaceMeshDataUpdated(sm, .face, f32, data);
        }
        pd.app_ctx.view.requestRedraw();
    }

    // this function is called when the underlying SurfaceMesh is destroyed
    fn surfaceMeshDestroyed(pd: *ParameterizationData) !void {
        defer pd.vertex_sample.deinit(pd.app_ctx.allocator);
        if (pd.it_ctx) |*it_ctx| {
            it_ctx.deinit();
            pd.it_ctx = null;
        }
        if (pd.samples_surface_mesh) |ssm| {
            pd.app_ctx.surface_mesh_store.destroySurfaceMesh(ssm); // triggers the samplesSurfaceMeshDestroyed function
        }
        if (pd.samples) |samples| {
            pd.app_ctx.point_cloud_store.destroyPointCloud(samples); // triggers the samplesDestroyed function
        }
    }

    // this function is called when then samples PointCloud is destroyed
    fn samplesDestroyed(pd: *ParameterizationData) !void {
        pd.vertex_sample.clearRetainingCapacity();
        pd.samples = null;
        pd.sample_position = undefined;
        pd.sample_surface_point = undefined;
        pd.sample_color = undefined;
        pd.samples_texture_position = undefined;
        pd.sample_ssm_vertex = undefined;
        // if the samples SurfaceMesh exists, destroy it
        if (pd.samples_surface_mesh) |ssm| {
            pd.app_ctx.surface_mesh_store.destroySurfaceMesh(ssm); // triggers the samplesSurfaceMeshDestroyed function
        }
    }

    // this function is called when the samples SurfaceMesh is destroyed
    fn samplesSurfaceMeshDestroyed(pd: *ParameterizationData) !void {
        var edge_path_it = pd.ssm_edge_path.data.iterator();
        while (edge_path_it.next()) |elem| {
            elem.value_ptr.deinit(pd.app_ctx.allocator);
        }
        pd.samples_connected = false;
        pd.uv_computed = false;
        pd.samples_surface_mesh = null;
        pd.ssm_vertex_position = undefined;
        pd.ssm_vertex_sample = undefined;
        pd.ssm_edge_path = undefined;
    }
};

app_ctx: *AppContext = undefined,
module: Module = .{
    .name = "Surface Mesh Parameterization",
    .supported_models = .{ .surface_mesh = true },
    .vtable = &.{
        .surfaceMeshCreated = surfaceMeshCreated,
        .surfaceMeshDestroyed = surfaceMeshDestroyed,
        .surfaceMeshConnectivityUpdated = surfaceMeshConnectivityUpdated,
        .surfaceMeshStdDataChanged = surfaceMeshStdDataChanged,
        .pointCloudDestroyed = pointCloudDestroyed,
        .selectedModelChanged = selectedModelChanged,
        .draw = draw,
        .sdlEvent = sdlEvent,
        .rightPanel = rightPanel,
    },
},
surface_meshes_data: std.AutoHashMapUnmanaged(*SurfaceMesh, ParameterizationData) = .empty,
hovered_cell: ?SurfaceMesh.Vertex = null,
hovered_cell_ibo: IBO = undefined,
selected_sample_ibo: IBO = undefined,
selecting: bool = false,
selection_radius: f32 = 0.005,
selecting_sample_texture_tile: bool = false,
point_sphere_shader_parameters: PointSphere.Parameters = undefined,

/// Modules are default-constructed in AppContext init function, and then initialized in AppContext wireUp function.
pub fn init(smp: *SurfaceMeshParameterization, app_ctx: *AppContext) !void {
    smp.app_ctx = app_ctx;
    smp.hovered_cell_ibo = .init();
    smp.selected_sample_ibo = .init();
    try app_ctx.point_cloud_store.addListener(&smp.module);
    try app_ctx.surface_mesh_store.addListener(&smp.module);
    var p = PointSphere.Parameters.init();
    p.sphere_radius = smp.selection_radius;
    p.sphere_color = .{ 1.0, 0.0, 0.0, 1.0 };
    smp.point_sphere_shader_parameters = p;
}

pub fn deinit(smp: *SurfaceMeshParameterization) void {
    var it = smp.surface_meshes_data.valueIterator();
    while (it.next()) |pd| {
        if (pd.samples_surface_mesh) |_| {
            var edge_path_it = pd.ssm_edge_path.data.iterator();
            while (edge_path_it.next()) |elem| {
                elem.value_ptr.deinit(smp.app_ctx.allocator);
            }
        }
        if (pd.it_ctx) |*it_ctx| {
            it_ctx.deinit();
        }
        pd.vertex_sample.deinit(smp.app_ctx.allocator);
    }
    smp.hovered_cell_ibo.deinit();
    smp.selected_sample_ibo.deinit();
    smp.surface_meshes_data.deinit(smp.app_ctx.allocator);
    smp.app_ctx.point_cloud_store.removeListener(&smp.module);
    smp.app_ctx.surface_mesh_store.removeListener(&smp.module);
}

pub fn surfaceMeshParameterizationData(smp: *SurfaceMeshParameterization, surface_mesh: *SurfaceMesh) *ParameterizationData {
    return smp.surface_meshes_data.getPtr(surface_mesh).?;
}

/// Part of the Module interface.
/// Create and store a ParameterizationData for the created SurfaceMesh.
pub fn surfaceMeshCreated(m: *Module, surface_mesh: *SurfaceMesh) void {
    const smp: *SurfaceMeshParameterization = @alignCast(@fieldParentPtr("module", m));
    smp.surface_meshes_data.put(smp.app_ctx.allocator, surface_mesh, .{
        .app_ctx = smp.app_ctx,
        .surface_mesh = surface_mesh,
    }) catch |err| {
        std.debug.print("Failed to store ParameterizationData for new SurfaceMesh: {}\n", .{err});
        return;
    };
}

/// Part of the Module interface.
/// If the destroyed SurfaceMesh is the samples SurfaceMesh for a SurfaceMesh, inform the associated ParameterizationData.
/// If the destroyed SurfaceMesh is the underlying SurfaceMesh of a ParameterizationData, inform the associated ParameterizationData.
pub fn surfaceMeshDestroyed(m: *Module, surface_mesh: *SurfaceMesh) void {
    const smp: *SurfaceMeshParameterization = @alignCast(@fieldParentPtr("module", m));
    // first case: the destroyed SurfaceMesh is the samples SurfaceMesh for a SurfaceMesh
    var it = smp.surface_meshes_data.valueIterator();
    while (it.next()) |pd| {
        if (pd.samples_surface_mesh == surface_mesh) {
            pd.samplesSurfaceMeshDestroyed() catch |err| {
                std.debug.print("Failed to handle destroyed samples SurfaceMesh for SurfaceMesh: {}\n", .{err});
            };
            // we can return here because a samples SurfaceMesh cannot be itself the underlying SurfaceMesh of a ParameterizationData
            // (or can it?)
            return;
        }
    }
    // second case: the destroyed SurfaceMesh is the underlying SurfaceMesh of a ParameterizationData
    const pd = smp.surface_meshes_data.getPtr(surface_mesh).?;
    pd.surfaceMeshDestroyed() catch |err| {
        std.debug.print("Failed to handle destroyed underlying SurfaceMesh for ParameterizationData: {}\n", .{err});
    };
    // remove the ParameterizationData from the hashmap
    _ = smp.surface_meshes_data.remove(surface_mesh);
}

/// Part of the Module interface.
/// The intrinsic triangulation is built from the connectivity of the underlying SurfaceMesh:
/// discard it when the connectivity changes so that it gets rebuilt on the next use.
pub fn surfaceMeshConnectivityUpdated(m: *Module, surface_mesh: *SurfaceMesh) void {
    const smp: *SurfaceMeshParameterization = @alignCast(@fieldParentPtr("module", m));
    const pd = smp.surface_meshes_data.getPtr(surface_mesh) orelse return;
    pd.samples_connected = false;
    pd.uv_computed = false;
    if (pd.it_ctx) |*it_ctx| {
        it_ctx.deinit();
        pd.it_ctx = null;
    }
}

/// Part of the Module interface.
/// Update FieldGeneratorData when standard data of SurfaceMesh changes.
pub fn surfaceMeshStdDataChanged(
    m: *Module,
    surface_mesh: *SurfaceMesh,
    std_data: SurfaceMeshStdData,
) void {
    const smp: *SurfaceMeshParameterization = @alignCast(@fieldParentPtr("module", m));
    const selected_surface_mesh = switch (smp.app_ctx.selected_model) {
        .surface_mesh => |selected| selected,
        else => return,
    };
    if (selected_surface_mesh != surface_mesh) return;

    switch (std_data) {
        .vertex_position => |maybe_vertex_position| {
            if (maybe_vertex_position) |vertex_position| {
                const position_vbo = smp.app_ctx.surface_mesh_store.dataVBO(vertex_position.gen());
                smp.point_sphere_shader_parameters.setVertexAttribArray(.position, position_vbo, 0, 0);
            } else {
                smp.point_sphere_shader_parameters.unsetVertexAttribArray(.position);
            }
        },
        else => return,
    }
}

pub fn selectedModelChanged(m: *Module) void {
    const smp: *SurfaceMeshParameterization = @alignCast(@fieldParentPtr("module", m));
    switch (smp.app_ctx.selected_model) {
        .surface_mesh => |surface_mesh| {
            const pd = smp.surface_meshes_data.getPtr(surface_mesh).?;
            const vertex_position = smp.app_ctx.surface_mesh_store.surfaceMeshInfo(surface_mesh).std_datas.vertex_position;
            if (vertex_position) |data| {
                const position_vbo = smp.app_ctx.surface_mesh_store.dataVBO(data.gen());
                smp.point_sphere_shader_parameters.setVertexAttribArray(.position, position_vbo, 0, 0);
            } else {
                smp.point_sphere_shader_parameters.unsetVertexAttribArray(.position);
            }
            smp.updateSelectedSampleIbo(surface_mesh, pd.original_vertex_sample_selected) catch |err| {
                std.debug.print("Failed to update selected sample highlight: {}\n", .{err});
            };
        },
        else => {
            smp.point_sphere_shader_parameters.unsetVertexAttribArray(.position);
            smp.selected_sample_ibo.fillFromIndexSlice(&.{}, &.{});
        },
    }
}

fn updateSelectedSampleIbo(smp: *SurfaceMeshParameterization, sm: *SurfaceMesh, vertex: ?SurfaceMesh.Vertex) !void {
    if (vertex) |v| {
        try smp.selected_sample_ibo.fillFromSurfaceMeshCellSlice(
            sm,
            &[_]SurfaceMesh.Vertex{v},
            smp.app_ctx.allocator,
        );
    } else {
        smp.selected_sample_ibo.fillFromIndexSlice(&.{}, &.{});
    }
}

pub fn draw(m: *Module, view_matrix: Mat4f, projection_matrix: Mat4f) void {
    const smp: *SurfaceMeshParameterization = @alignCast(@fieldParentPtr("module", m));
    // only draw selection for the currently selected SurfaceMesh & CellSet
    if (smp.app_ctx.selected_model.modelType() != .surface_mesh) return;
    const sm = smp.app_ctx.selected_model.surface_mesh;
    const pd = smp.surface_meshes_data.getPtr(sm) orelse return;
    if (!smp.selecting and pd.selected_sample == null) return;

    smp.point_sphere_shader_parameters.model_view_matrix = @bitCast(view_matrix);
    smp.point_sphere_shader_parameters.projection_matrix = @bitCast(projection_matrix);

    if (pd.selected_sample != null) {
        const sphere_radius_backup = smp.point_sphere_shader_parameters.sphere_radius;
        const sphere_color_backup = smp.point_sphere_shader_parameters.sphere_color;
        smp.point_sphere_shader_parameters.sphere_color = .{ 0.0, 1.0, 0.0, 0.5 };
        gl.Enable(gl.BLEND);
        gl.BlendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA);
        smp.point_sphere_shader_parameters.draw(smp.selected_sample_ibo);
        gl.Disable(gl.BLEND);
        smp.point_sphere_shader_parameters.sphere_radius = sphere_radius_backup;
        smp.point_sphere_shader_parameters.sphere_color = sphere_color_backup;
    }

    // draw currently hovered cell
    if (smp.selecting) if (smp.hovered_cell) |_| {
        const modState = c.SDL_GetModState();
        const action: SelectionAction = if (modState & c.SDL_KMOD_SHIFT != 0) .remove else .add;

        const sphere_radius_backup = smp.point_sphere_shader_parameters.sphere_radius;
        const sphere_color_backup = smp.point_sphere_shader_parameters.sphere_color;
        const sphere_color_basis = smp.point_sphere_shader_parameters.sphere_color;
        const sphere_color: vec.Vec4f = switch (action) {
            .add => .{ sphere_color_basis[0], sphere_color_basis[1], sphere_color_basis[2], 0.5 },
            .remove => blk: {
                const opposite_color = color.perceptualOppositeRGB(.{ sphere_color_basis[0], sphere_color_basis[1], sphere_color_basis[2] });
                break :blk .{ opposite_color[0], opposite_color[1], opposite_color[2], 0.8 };
            },
        };
        smp.point_sphere_shader_parameters.sphere_color = sphere_color;
        gl.Enable(gl.BLEND);
        gl.BlendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA);
        smp.point_sphere_shader_parameters.draw(smp.hovered_cell_ibo);
        gl.Disable(gl.BLEND);
        smp.point_sphere_shader_parameters.sphere_radius = sphere_radius_backup;
        smp.point_sphere_shader_parameters.sphere_color = sphere_color_backup;
    };
}

pub fn sdlEvent(m: *Module, event: *const c.SDL_Event) bool {
    const smp: *SurfaceMeshParameterization = @alignCast(@fieldParentPtr("module", m));
    const sm_store = &smp.app_ctx.surface_mesh_store;
    const sm = smp.app_ctx.selected_model.surface_mesh;
    const view = &smp.app_ctx.view;
    const pd: *ParameterizationData = smp.surface_meshes_data.getPtr(sm).?;
    const info = sm_store.surfaceMeshInfo(sm);

    return switch (event.type) {
        c.SDL_EVENT_MOUSE_MOTION => blk: {
            if (!smp.selecting and !smp.selecting_sample_texture_tile) break :blk false;
            const info_motion = sm_store.surfaceMeshInfo(sm);
            if (info_motion.bvh.initialized) {
                const ray = view.viewToWorldRay(event.motion.x, event.motion.y);
                smp.hovered_cell = info_motion.bvh.intersectedVertex(ray); // within sphere selection is always centered on a vertex
                if (smp.hovered_cell) |cell_index| {
                    smp.hovered_cell_ibo.fillFromSurfaceMeshCellSlice(sm, &[_]SurfaceMesh.Vertex{.{ .index = cell_index.index }}, smp.app_ctx.allocator) catch |err| {
                        std.debug.print("Failed to fill selecting cell IBO: {}\n", .{err});
                        break :blk false;
                    };
                } else {
                    smp.hovered_cell_ibo.fillFromIndexSlice(&.{}, &.{});
                }
                smp.app_ctx.view.requestRedraw();
                break :blk true;
            }

            break :blk false;
        },

        c.SDL_EVENT_KEY_DOWN => blk: {
            switch (event.key.key) {
                c.SDLK_P => {
                    smp.selecting = true;
                    smp.app_ctx.view.requestRedraw();
                    break :blk true;
                },
                else => {},
            }
            break :blk false;
        },
        c.SDL_EVENT_KEY_UP => blk: {
            switch (event.key.key) {
                c.SDLK_P => {
                    smp.selecting = false;
                    smp.app_ctx.view.requestRedraw();
                    break :blk true;
                },
                else => {},
            }
            break :blk false;
        },

        c.SDL_EVENT_MOUSE_BUTTON_DOWN => blk: {
            if (!smp.selecting) break :blk false;
            if (pd.samples) |samples| {
                if (smp.hovered_cell) |hovered_cell| {
                    if (info.std_datas.vertex_position) |vertex_position| {
                        const modState = c.SDL_GetModState();
                        const action: SelectionAction = if (modState & c.SDL_KMOD_SHIFT != 0) .remove else .add;

                        const sp: SurfacePoint = .{ .surface_mesh = sm, .type = .{ .vertex = sm.dart(hovered_cell) } };
                        const vertexFromSurfacePoint = pd.getVertexFromSurfacePoint(sp);
                        if (pd.vertex_sample.get(vertexFromSurfacePoint.index)) |_| {
                            const sample: u32 = @intCast(pd.samplesID_per_vertex.value(vertexFromSurfacePoint));
                            if (action == .remove) {
                                pd.removeSample(sample) catch |err| {
                                    std.debug.print("Failed to remove sample point: {}\n", .{err});
                                    break :blk false;
                                };
                                if (pd.selected_sample == sample) {
                                    pd.selected_sample = null;
                                    pd.original_vertex_sample_selected = null;
                                    smp.selected_sample_ibo.fillFromIndexSlice(&.{}, &.{});
                                }
                                if (pd.hot_reload_parameterization) {
                                    pd.connectSamples(info.std_datas.vertex_position.?, info.std_datas.edge_length.?, info.std_datas.corner_angle.?) catch |err| {
                                        std.debug.print("Error during samples connectivity computation: {}\n", .{err});
                                    };
                                    pd.parameterizeSamplePatches(info.std_datas.vertex_position.?, .{}) catch |err| {
                                        std.debug.print("Error during sample patches parameterization: {}\n", .{err});
                                    };
                                }
                                pd.app_ctx.point_cloud_store.pointCloudConnectivityUpdated(pd.samples.?);
                                pd.app_ctx.point_cloud_store.pointCloudDataUpdated(pd.samples.?, Vec3f, pd.sample_position);
                                pd.app_ctx.point_cloud_store.pointCloudDataUpdated(pd.samples.?, Vec3f, pd.sample_color);
                                smp.app_ctx.view.requestRedraw();
                            } else {
                                if (pd.selected_sample) |selected_sample| {
                                    if (selected_sample == sample) {
                                        pd.selected_sample = null;
                                        pd.original_vertex_sample_selected = null;
                                        smp.selected_sample_ibo.fillFromIndexSlice(&.{}, &.{});
                                        smp.app_ctx.view.requestRedraw();
                                        break :blk true;
                                    }
                                }
                                pd.selected_sample = sample;
                                pd.original_vertex_sample_selected = vertexFromSurfacePoint;
                                smp.updateSelectedSampleIbo(sm, vertexFromSurfacePoint) catch |err| {
                                    std.debug.print("Failed to update selected sample highlight: {}\n", .{err});
                                };
                                smp.app_ctx.view.requestRedraw();
                            }
                            break :blk true;
                        }
                        if (pd.selected_sample) |selected_sample| {
                            const original_vertex = pd.original_vertex_sample_selected orelse {
                                zgp_log.err("Selected sample has no original vertex.", .{});
                                break :blk false;
                            };
                            const moved_to = pd.snapSampleToSurfacePoint(selected_sample, sp, vertex_position) catch |err| {
                                std.debug.print("Failed to move selected sample to clicked vertex: {}\n", .{err});
                                break :blk false;
                            };
                            if (moved_to != null) {
                                pd.samples_connected = false;
                                pd.uv_computed = false;
                                _ = pd.vertex_sample.remove(original_vertex.index);
                                pd.samplesID_per_vertex.valuePtr(original_vertex).* = -1;
                                pd.selected_sample = null;
                                pd.original_vertex_sample_selected = null;
                                smp.selected_sample_ibo.fillFromIndexSlice(&.{}, &.{});
                                if (pd.hot_reload_parameterization) {
                                    pd.connectSamples(info.std_datas.vertex_position.?, info.std_datas.edge_length.?, info.std_datas.corner_angle.?) catch |err| {
                                        std.debug.print("Error during samples connectivity computation: {}\n", .{err});
                                    };
                                    pd.parameterizeSamplePatches(info.std_datas.vertex_position.?, .{}) catch |err| {
                                        std.debug.print("Error during sample patches parameterization: {}\n", .{err});
                                    };
                                }
                                pd.app_ctx.point_cloud_store.pointCloudConnectivityUpdated(pd.samples.?);
                                pd.app_ctx.point_cloud_store.pointCloudDataUpdated(pd.samples.?, Vec3f, pd.sample_position);
                                pd.app_ctx.point_cloud_store.pointCloudDataUpdated(pd.samples.?, Vec3f, pd.sample_color);
                                smp.app_ctx.view.requestRedraw();
                            }
                            break :blk true;
                        }
                        if (action == .remove) break :blk true;
                        const p = samples.addPoint() catch |err| {
                            std.debug.print("Failed to add sample point: {}\n", .{err});
                            break :blk false;
                        };
                        pd.samples_texture_position.valuePtr(p).* = .{ -1.0, -1.0 };
                        pd.samples_connected = false;
                        pd.uv_computed = false;
                        pd.sample_surface_point.valuePtr(p).* = sp;
                        pd.snapSampleToVertex(p, vertex_position) catch |err| {
                            std.debug.print("Failed to snap sample point to vertex: {}\n", .{err});
                        };
                        pd.assignRandomColorsToSample(p, smp.app_ctx.rng.random()) catch |err| {
                            std.debug.print("Failed to assign random color to sample point: {}\n", .{err});
                        };
                        if (pd.hot_reload_parameterization) {
                            pd.connectSamples(info.std_datas.vertex_position.?, info.std_datas.edge_length.?, info.std_datas.corner_angle.?) catch |err| {
                                std.debug.print("Error during samples connectivity computation: {}\n", .{err});
                            };
                            pd.parameterizeSamplePatches(info.std_datas.vertex_position.?, .{}) catch |err| {
                                std.debug.print("Error during sample patches parameterization: {}\n", .{err});
                            };
                        }
                        pd.app_ctx.point_cloud_store.pointCloudConnectivityUpdated(pd.samples.?);
                        pd.app_ctx.point_cloud_store.pointCloudDataUpdated(pd.samples.?, Vec3f, pd.sample_position);
                        pd.app_ctx.point_cloud_store.pointCloudDataUpdated(pd.samples.?, Vec3f, pd.sample_color);
                        pd.app_ctx.point_cloud_store.pointCloudDataUpdated(pd.samples.?, Vec2f, pd.samples_texture_position);
                        smp.app_ctx.view.requestRedraw();
                    }
                }
            }
            break :blk true;
        },
        c.SDL_EVENT_MOUSE_WHEEL => blk: {
            if (!smp.selecting) break :blk false;
            smp.point_sphere_shader_parameters.sphere_radius += event.wheel.y * 0.001;
            smp.app_ctx.view.requestRedraw();
            break :blk true;
        },
        else => {
            return false;
        },
    };
}
/// Part of the Module interface.
/// If the destroyed PointCloud is used as samples for a SurfaceMesh, inform the associated ParameterizationData.
pub fn pointCloudDestroyed(m: *Module, point_cloud: *PointCloud) void {
    const smp: *SurfaceMeshParameterization = @alignCast(@fieldParentPtr("module", m));
    var it = smp.surface_meshes_data.valueIterator();
    while (it.next()) |pd| {
        if (pd.samples == point_cloud) {
            pd.samplesDestroyed() catch |err| {
                std.debug.print("Failed to handle destroyed samples PointCloud for SurfaceMesh: {}\n", .{err});
            };
            break;
        }
    }
}

/// Part of the Module interface.
/// Show a UI panel to control the sampling of the selected SurfaceMesh.
pub fn rightPanel(m: *Module) void {
    const smp: *SurfaceMeshParameterization = @alignCast(@fieldParentPtr("module", m));
    const sm_store = &smp.app_ctx.surface_mesh_store;

    assert(smp.app_ctx.selected_model.modelType() == .surface_mesh);
    const sm = smp.app_ctx.selected_model.surface_mesh;
    const pd = smp.surface_meshes_data.getPtr(sm).?;
    const info = sm_store.surfaceMeshInfo(sm);

    const UiData = struct {
        var poisson_radius: f32 = 0.03;
        var curvature_biased: bool = false;
        var num_buckets: c_int = 6;
        var max_valid_candidates: c_int = 5;
        var use_hard_reject: bool = false;
        var hard_reject_threshold: f32 = 0.8;
        var slim_boundary_weight_min: f32 = 0.2;
        var slim_weight_falloff_exponent: f32 = 1.0;
        var selected_vertex_set: ?*SurfaceMesh.VertexSet = null;
    };

    const style = c.ImGui_GetStyle();

    c.ImGui_PushItemWidth(c.ImGui_GetWindowWidth() - style.*.ItemSpacing.x * 2);
    defer c.ImGui_PopItemWidth();

    {
        if (c.ImGui_Checkbox("Hot reload Parameterization", &pd.hot_reload_parameterization))
            pd.app_ctx.view.requestRedraw();
        c.ImGui_SeparatorText("Samples generation");
        c.ImGui_Text("Minimum distance");
        c.ImGui_PushID("Minimum distance");
        _ = c.ImGui_InputFloat("", @ptrCast(&UiData.poisson_radius));
        c.ImGui_PopID();
        _ = c.ImGui_Checkbox("Curvature biased", &UiData.curvature_biased);
        if (UiData.curvature_biased) {
            c.ImGui_Text("Buckets");
            c.ImGui_PushID("BiasBuckets");
            _ = c.ImGui_SliderIntEx("", &UiData.num_buckets, 1, 16, "%d", c.ImGuiSliderFlags_AlwaysClamp);
            c.ImGui_PopID();
            c.ImGui_Text("Max valid candidates");
            c.ImGui_PushID("BiasMaxValidCandidates");
            _ = c.ImGui_SliderIntEx("", &UiData.max_valid_candidates, 1, 20, "%d", c.ImGuiSliderFlags_AlwaysClamp);
            c.ImGui_PopID();
            _ = c.ImGui_Checkbox("Hard reject threshold", &UiData.use_hard_reject);
            if (UiData.use_hard_reject) {
                c.ImGui_PushID("BiasHardRejectThreshold");
                _ = c.ImGui_SliderFloatEx("", &UiData.hard_reject_threshold, 0.0, 1.0, "%.2f", c.ImGuiSliderFlags_AlwaysClamp);
                c.ImGui_PopID();
            }
        }
        const curvature_datas = smp.app_ctx.surface_mesh_curvature.surfaceMeshCurvatureDatas(sm);
        const disabled =
            !info.bvh.initialized or
            info.std_datas.vertex_position == null or
            info.std_datas.face_normal == null or
            (UiData.curvature_biased and curvature_datas.vertex_kgaussian == null);
        if (disabled) {
            c.ImGui_BeginDisabled(true);
        }
        if (c.ImGui_ButtonEx("Generate samples", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            const avoidance_bias: ?sampling.AvoidanceBiasConfig = if (UiData.curvature_biased) .{
                .avoidance = curvature_datas.vertex_kgaussian.?,
                .transform = .abs,
                .vertex_area = info.std_datas.vertex_area,
                .num_buckets = @intCast(@max(UiData.num_buckets, 1)),
                .max_valid_candidates = @intCast(@max(UiData.max_valid_candidates, 1)),
                .hard_reject_threshold = if (UiData.use_hard_reject) UiData.hard_reject_threshold else null,
            } else null;
            pd.generateSamples(
                &info.bvh,
                info.std_datas.vertex_position.?,
                info.std_datas.face_normal.?,
                UiData.poisson_radius,
                avoidance_bias,
            ) catch |err| {
                std.debug.print("Error during sampling: {}\n", .{err});
            };
        }
        if (disabled) {
            imgui_utils.tooltip(
                \\ Requires:
                \\ - BVH
                \\ Following data should be available:
                \\ - std vertex_position
                \\ - std face_normal
                \\ - Gaussian curvature (when curvature biased)
            );
            c.ImGui_EndDisabled();
        }
    }
    {
        c.ImGui_SeparatorText("Samples connectivity");
        const disabled =
            pd.samples == null or
            info.std_datas.vertex_position == null or
            info.std_datas.edge_length == null or
            info.std_datas.corner_angle == null;
        if (disabled) {
            c.ImGui_BeginDisabled(true);
        }
        if (c.ImGui_ButtonEx("Connect samples", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            pd.connectSamples(info.std_datas.vertex_position.?, info.std_datas.edge_length.?, info.std_datas.corner_angle.?) catch |err| {
                std.debug.print("Error during samples connectivity computation: {}\n", .{err});
            };
        }
        if (disabled) {
            imgui_utils.tooltip(
                \\ Requires:
                \\ - generated samples
                \\ Following data should be available:
                \\ - std vertex_position
                \\ - std edge_length
                \\ - std corner_angle
            );
            c.ImGui_EndDisabled();
        }
    }
    {
        c.ImGui_SeparatorText("Sample patches parameterization");
        c.ImGui_Text("Boundary weight (w_min)");
        c.ImGui_PushID("BoundaryWeightMin");
        _ = c.ImGui_SliderFloatEx("", &UiData.slim_boundary_weight_min, 0.05, 1.0, "%.2f", c.ImGuiSliderFlags_AlwaysClamp);
        imgui_utils.tooltip("Minimum triangle weight at patch boundary relative to center (1.0 = uniform area weights, 0.1 = 10x center bias)");
        c.ImGui_PopID();
        c.ImGui_Text("Falloff exponent (p)");
        c.ImGui_PushID("WeightFalloffExponent");
        _ = c.ImGui_SliderFloatEx("", &UiData.slim_weight_falloff_exponent, 0.25, 4.0, "%.2f", c.ImGuiSliderFlags_AlwaysClamp);
        imgui_utils.tooltip("Center-to-boundary weight falloff profile (< 1: broad protected core, 1: linear, > 1: tight center core)");
        c.ImGui_PopID();
        const disabled =
            pd.samples == null or
            pd.samples_surface_mesh == null or
            info.std_datas.vertex_position == null;
        if (disabled) {
            c.ImGui_BeginDisabled(true);
        }
        if (c.ImGui_ButtonEx("Parameterize sample patches", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            pd.parameterizeSamplePatches(
                info.std_datas.vertex_position.?,
                .{
                    .boundary_weight_min = @floatCast(UiData.slim_boundary_weight_min),
                    .weight_falloff_exponent = @floatCast(UiData.slim_weight_falloff_exponent),
                },
            ) catch |err| {
                std.debug.print("Error during sample patches parameterization: {}\n", .{err});
            };
        }
        if (disabled) {
            imgui_utils.tooltip(
                \\ Requires:
                \\ - generated & connected samples
                \\ Following data should be available:
                \\ - std vertex_position
            );
            c.ImGui_EndDisabled();
        }
    }
    {
        c.ImGui_SeparatorText("Triangle distortion");
        const outputs = [_]struct { label: [:0]const u8, name: [:0]const u8, target: *?SurfaceMesh.FaceData(f32) }{
            .{ .label = "Shearing (log10)", .name = "face_shearing", .target = &pd.face_shearing },
            .{ .label = "Area distortion (log10)", .name = "face_area_distortion", .target = &pd.face_area_distortion },
            .{ .label = "Total distortion (log10)", .name = "face_distortions", .target = &pd.face_distortions },
        };
        for (outputs) |output| {
            c.ImGui_Text("%s", output.label.ptr);
            c.ImGui_PushID(output.name.ptr);
            switch (imgui_utils.surfaceMeshCellDataComboBox(sm, .face, f32, output.target.*)) {
                .unchanged => {},
                .cleared => output.target.* = null,
                .changed => |data| output.target.* = data,
            }
            c.ImGui_PopID();
        }
        if (c.ImGui_ButtonEx(c.ICON_FA_DATABASE ++ " Create distortion data", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            for (outputs) |output| {
                const data, const created = sm.getOrAddData(.face, f32, output.name) catch |err| {
                    zgp_log.err("Error creating {s}: {}", .{ output.name, err });
                    return;
                };
                if (created) {
                    data.data.fill(0.0);
                    sm_store.surfaceMeshDataUpdated(sm, .face, f32, data);
                }
                output.target.* = data;
            }
        }
        const missing = pd.face_shearing == null or pd.face_area_distortion == null or pd.face_distortions == null;
        const duplicate = !missing and (pd.face_shearing.?.gen() == pd.face_area_distortion.?.gen() or
            pd.face_shearing.?.gen() == pd.face_distortions.?.gen() or pd.face_area_distortion.?.gen() == pd.face_distortions.?.gen());
        if (duplicate) c.ImGui_Text("Select three distinct face attributes.");
        const disabled = !pd.uv_computed or info.std_datas.vertex_position == null or missing or duplicate;
        if (disabled) c.ImGui_BeginDisabled(true);
        if (c.ImGui_ButtonEx("Compute per-triangle distortion", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            pd.computeTriangleDistortion(info.std_datas.vertex_position.?);
        }
        if (disabled) c.ImGui_EndDisabled();
    }
    {
        c.ImGui_SeparatorText("Display vertices UVs");
        if (pd.samples_surface_mesh) |ssm| {
            c.ImGui_Text("Samples SurfaceMesh Vertex set:");
            c.ImGui_PushID("vertex set");
            switch (imgui_utils.surfaceMeshCellSetComboBox(ssm, .vertex, UiData.selected_vertex_set)) {
                .unchanged => {},
                .cleared => UiData.selected_vertex_set = null,
                .changed => |cell_set| UiData.selected_vertex_set = cell_set,
            }
            c.ImGui_PopID();
            const disabled = !pd.uv_computed or
                UiData.selected_vertex_set == null;
            if (disabled) {
                c.ImGui_BeginDisabled(true);
            }
            if (c.ImGui_ButtonEx("Display UVs", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
                var vertex_uv, _ = sm.getOrAddData(.vertex, Vec2f, "vertex_uv") catch |err| {
                    std.debug.print("Failed to get or add vertex_uv data: {}\n", .{err});
                    return;
                };
                vertex_uv.data.fill(.{ 0.0, 0.0 });
                var vertex_boundary_dist, _ = sm.getOrAddData(.vertex, f32, "vertex_boundary_dist") catch |err| {
                    std.debug.print("Failed to get or add vertex_boundary_dist data: {}\n", .{err});
                    return;
                };
                vertex_boundary_dist.data.fill(0.0);
                var selected_samples = std.ArrayList(u32).initCapacity(smp.app_ctx.allocator, UiData.selected_vertex_set.?.cells.items.len) catch |err| {
                    std.debug.print("Failed to initialize selected_samples array: {}\n", .{err});
                    return;
                };
                defer selected_samples.deinit(smp.app_ctx.allocator);
                for (UiData.selected_vertex_set.?.cells.items) |v| {
                    selected_samples.appendAssumeCapacity(pd.ssm_vertex_sample.value(v));
                }
                var f_it = sm.faceIterator();
                while (f_it.next()) |f| {
                    const tri_dart = pd.triangle_dart.value(f);
                    const tri_uvs = pd.triangle_uvs.value(f);
                    for (tri_uvs.samples, 0..) |s, idx| {
                        for (selected_samples.items) |selected_sample| {
                            if (s == selected_sample) {
                                const v0 = pd.surface_mesh.vertex(tri_dart);
                                const v1 = pd.surface_mesh.vertex(pd.surface_mesh.phi1(tri_dart));
                                const v2 = pd.surface_mesh.vertex(pd.surface_mesh.phi_1(tri_dart));
                                vertex_uv.valuePtr(v0).* = tri_uvs.uvs[idx][0];
                                vertex_uv.valuePtr(v1).* = tri_uvs.uvs[idx][1];
                                vertex_uv.valuePtr(v2).* = tri_uvs.uvs[idx][2];
                                vertex_boundary_dist.valuePtr(v0).* = tri_uvs.distance_to_boundary[idx][0];
                                vertex_boundary_dist.valuePtr(v1).* = tri_uvs.distance_to_boundary[idx][1];
                                vertex_boundary_dist.valuePtr(v2).* = tri_uvs.distance_to_boundary[idx][2];
                            }
                        }
                    }
                }
                sm_store.surfaceMeshDataUpdated(sm, .vertex, Vec2f, vertex_uv);
                sm_store.surfaceMeshDataUpdated(sm, .vertex, f32, vertex_boundary_dist);
                smp.app_ctx.view.requestRedraw();
            }
            if (disabled) {
                c.ImGui_EndDisabled();
            }
        }
    }
}
