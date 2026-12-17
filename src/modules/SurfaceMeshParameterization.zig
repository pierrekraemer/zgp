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
const bvh = @import("../geometry/bvh.zig");
const geometry_utils = @import("../geometry/utils.zig");
const SurfaceMeshStdData = @import("../models/SurfaceMeshStore.zig").SurfaceMeshStdData;

const sampling = @import("../models/surface/sampling.zig");
const distance = @import("../models/surface/distance.zig");
const intrinsic_triangulation = @import("../models/surface/intrinsic_triangulation.zig");
const selection = @import("../models/surface/selection.zig");
const IBO = @import("../rendering/IBO.zig");
const mat = @import("../geometry/mat.zig");
const eigen = @import("../geometry/eigen.zig");
const PointSphere = @import("../rendering/shaders/point_sphere/PointSphere.zig");
const color = @import("../utils/color.zig");
const gl = @import("gl");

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
    // each sample gives rise to a local parameterization patch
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
    // each edge of the samples SurfaceMesh is associated with a shortest edge path on the underlying SurfaceMesh
    samples_surface_mesh: ?*SurfaceMesh = null,
    ssm_vertex_sample: SurfaceMesh.VertexData(PointCloud.Point) = undefined, // for each vertex, the corresponding sample
    ssm_edge_path: SurfaceMesh.EdgeData(std.ArrayList(SurfaceMesh.Dart)) = undefined, // for each edge, the corresponding shortest edge path on the underlying SurfaceMesh
    ssm_vertex_position: SurfaceMesh.VertexData(Vec3f) = undefined, // optional, only useful for inspection of the samples SurfaceMesh

    // a parameterization patch is computed for each sample within the region of the underlying SurfaceMesh that corresponds to the 1-ring of the sample in the samples SurfaceMesh
    // each triangle of the samples SurfaceMesh corresponds to a region of the underlying SurfaceMesh delimited by the shortest edge paths between the 3 samples of the triangle
    // each triangle of the underlying SurfaceMesh is thus associated with 3 parameterization patches, one for each of the 3 samples of the triangle of the samples SurfaceMesh that contains it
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
    ref_direction_per_sample: SurfaceMesh.VertexData(Vec3f) = undefined,
    // for each sample, the normal of the underlying SurfaceMesh vertex to which it is snapped
    normal_per_sample: SurfaceMesh.VertexData(Vec3f) = undefined,

    hot_reload_parameterization: bool = true, // whether to recompute the parameterization patches and UV coordinates of the underlying SurfaceMesh triangles whenever a sample is added, removed or moved
    selected_sample: ?u32 = null, // the sample that is currently selected by the user, if any
    original_vertex_sample_selected: ?SurfaceMesh.Vertex = null, // the underlying SurfaceMesh vertex to which the selected sample was originally snapped, before it was moved by the user
    pub const TriangleUVs = struct {
        samples: [3]u32, // the index of the 3 samples (i.e. patches) that contain the triangle
        uvs: [3][3]Vec2f, // the UV coordinates of the 3 vertices of the triangle in each of the 3 patches
        distance_to_boundary: [3][3]f32, // the distance of the 3 vertices of the triangle to the boundary of the patch in which it is contained (in the UV space of that patch)

        // samples are snapped to vertices of the underlying SurfaceMesh
        // the X axis of the UV coordinates frame of a sample corresponds to a Dart of its underlying SurfaceMesh vertex
        // this Dart is the one that is used as the zero angle reference in the intrinsic triangulation initialized from the underlying SurfaceMesh

        // const t_uvs: TriangleUVs = ... // given a TriangleUVs
        // const s = t_uvs.samples[0]; // and its first sample
        // const sm_v = pd.sample_surface_point.value(s).type.vertex; // underlying SurfaceMesh vertex corresponding to the sample
        // const it_v = pd.intrinsic_triangulation_data.extrinsic_vertex_intrinsic_vertex.value(sm_v); // intrinsic vertex corresponding to the underlying SurfaceMesh vertex
        // const it_v_sp = pd.intrinsic_triangulation_data.intrinsic_vertex_extrinsic_sp.value(it_v); // extrinsic SurfacePoint (i.e. in the underlying SurfaceMesh and here necessarily of vertex type) corresponding to the intrinsic vertex
        // const uv_origin_dart = it_v_sp.type.vertex.dart();

        // this is a bit convoluted, but necessary
        // sm_v is already a vertex of the underlying SurfaceMesh, however, sm_v.dart() might not be the same as
        // the Dart used to represent the extrinsic SurfacePoint associated to the corresponding intrinsic vertex (it_v_sp.type.vertex.dart())
        // which is the one that is used as the zero angle reference for the tangent space of the intrinsic vertex (and thus for the UV coordinates of the patch associated to the sample)
        // so we go from sample -> underlying SurfaceMesh vertex -> intrinsic vertex -> extrinsic SurfacePoint -> Dart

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
        // var connectivity_updated = false;
        var point_it = pd.samples.?.pointIterator();
        while (point_it.next()) |sample| {
            snapSampleToVertex(pd, sample, vertex_position) catch |err| {
                zgp_log.err("Failed to snap sample to vertex: {}", .{err});
                return err;
            };
        }

        point_it.reset();
        while (point_it.next()) |point| {
            assignRandomColorsToSample(pd, point, pd.app_ctx.rng.random()) catch |err| {
                zgp_log.err("Failed to assign random color to sample: {}", .{err});
                return err;
            };
            pd.samples_texture_position.valuePtr(point).* = .{ -1.0, -1.0 };
        }

        const elapsed: f64 = @floatFromInt(std.Io.Timestamp.untilNow(t, pd.app_ctx.io, .real).nanoseconds);
        zgp_log.info("Samples computed in : {d:.3}ms", .{elapsed / std.time.ns_per_ms});

        // if (connectivity_updated) {
        //     if (builtin.mode == .Debug) {
        //         const ok = try pd.surface_mesh.checkIntegrity();
        //         if (!ok) {
        //             zgp_log.err("SurfaceMesh integrity check failed after snapping samples to vertices", .{});
        //             return error.InvalidSurfaceMesh;
        //         }
        //     }
        //     pd.app_ctx.surface_mesh_store.surfaceMeshDataUpdated(pd.surface_mesh, .vertex, Vec3f, vertex_position);
        //     pd.app_ctx.surface_mesh_store.surfaceMeshConnectivityUpdated(pd.surface_mesh);
        // }

        pd.app_ctx.point_cloud_store.pointCloudConnectivityUpdated(pd.samples.?);
        pd.app_ctx.point_cloud_store.pointCloudDataUpdated(pd.samples.?, Vec3f, pd.sample_position);
        pd.app_ctx.point_cloud_store.pointCloudDataUpdated(pd.samples.?, Vec3f, pd.sample_color);
        pd.app_ctx.point_cloud_store.pointCloudDataUpdated(pd.samples.?, Vec2f, pd.samples_texture_position);
        pd.app_ctx.view.requestRedraw();
    }

    pub fn connectSamples(
        pd: *ParameterizationData,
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
            pd.ref_direction_per_sample, _ = try pd.samples_surface_mesh.?.getOrAddData(.vertex, Vec3f, "dir_ref_tile");
            pd.app_ctx.surface_mesh_store.setSurfaceMeshStdData(pd.samples_surface_mesh.?, .{ .vertex_position = pd.ssm_vertex_position });
        }

        const t = std.Io.Timestamp.now(pd.app_ctx.io, .real);

        // Partition the original edge graph, so every dual edge can follow its own
        // contact arc back to the seeds on the mesh used by the patch flood fill.
        var source_vertices: std.ArrayList(SurfaceMesh.Vertex) = try .initCapacity(pd.app_ctx.allocator, pd.samples.?.nbPoints());
        defer source_vertices.deinit(pd.app_ctx.allocator);

        // maps each source vertex of the underlying SurfaceMesh (represented by its index) back to its corresponding sample
        var source_vertex_sample: std.AutoArrayHashMapUnmanaged(u32, PointCloud.Point) = .empty;
        defer source_vertex_sample.deinit(pd.app_ctx.allocator);

        var point_it = pd.samples.?.pointIterator();
        while (point_it.next()) |sample| {
            const sp = pd.sample_surface_point.value(sample);
            if (sp.type != .vertex) return error.SampleNotSnappedToVertex;
            const v = pd.surface_mesh.vertex(sp.type.vertex);
            if (source_vertex_sample.contains(v.index)) return error.DuplicateSeedVertex;
            try source_vertices.append(pd.app_ctx.allocator, v);
            try source_vertex_sample.put(pd.app_ctx.allocator, v.index, sample);
        }

        // Voronoi labels, graph distances, and shortest-path tree on the input mesh.
        var closest_source_distance, _ = try pd.surface_mesh.getOrAddData(.vertex, f32, "closest_source_distance");
        var closest_source_vertex = try pd.surface_mesh.addData(.vertex, ?SurfaceMesh.Vertex, "closest_source_vertex");
        defer pd.surface_mesh.removeData(closest_source_vertex);
        var predecessor = try pd.surface_mesh.addData(.vertex, ?SurfaceMesh.Dart, "__voronoi_predecessor");
        defer pd.surface_mesh.removeData(predecessor);
        // build the samples SurfaceMesh as the dual of the partition of the underlying SurfaceMesh induced by the computed closest source vertices
        defer {
            // declare connectivity and position update after the samples SurfaceMesh has been built
            pd.app_ctx.surface_mesh_store.surfaceMeshConnectivityUpdated(pd.samples_surface_mesh.?);
            pd.app_ctx.surface_mesh_store.surfaceMeshDataUpdated(pd.samples_surface_mesh.?, .vertex, Vec3f, pd.ssm_vertex_position);
            pd.app_ctx.view.requestRedraw();
        }
        const allocator = pd.app_ctx.allocator;
        const input_topology = try meshTopology(pd.surface_mesh);
        const initial_count = source_vertices.items.len;
        defer if (source_vertices.items.len != initial_count) {
            pd.app_ctx.point_cloud_store.pointCloudConnectivityUpdated(pd.samples.?);
            pd.app_ctx.point_cloud_store.pointCloudDataUpdated(pd.samples.?, Vec3f, pd.sample_position);
            pd.app_ctx.point_cloud_store.pointCloudDataUpdated(pd.samples.?, Vec3f, pd.sample_color);
            pd.app_ctx.point_cloud_store.pointCloudDataUpdated(pd.samples.?, Vec2f, pd.samples_texture_position);
        };
        while (true) {
            try distance.multiSourceDijkstraTree(
                allocator,
                pd.surface_mesh,
                source_vertices.items,
                edge_length,
                &closest_source_distance,
                &closest_source_vertex,
                &predecessor,
            );
            var repair: ?SurfaceMesh.Vertex = null;
            var vertices = pd.surface_mesh.vertexIterator();
            while (vertices.next()) |v| {
                if (closest_source_vertex.value(v) == null) {
                    repair = v; // Give a previously unseeded component its first source.
                    break;
                }
            }
            if (repair == null) {
                var repair_owner: ?SurfaceMesh.Vertex = null;
                pd.buildSampleDual(edge_length, &source_vertex_sample, closest_source_distance, closest_source_vertex, predecessor, input_topology, &repair_owner) catch |err| switch (err) {
                    error.BoundaryMismatch, error.SeedWithoutIncidentTriangle, error.SplitSeedFan, error.TopologyMismatch => {
                        if (err == error.BoundaryMismatch) repair = try pd.boundaryRepairVertex(closest_source_distance);
                        // Split the defective cell at its farthest unseeded vertex.
                        // A single-vertex cell may instead need a neighbour to split.
                        var best: f32 = -1;
                        var local = false;
                        vertices.reset();
                        if (repair == null) while (vertices.next()) |v| {
                            if (source_vertex_sample.contains(v.index)) continue;
                            const in_cell = repair_owner != null and closest_source_vertex.value(v).?.index == repair_owner.?.index;
                            if (local and !in_cell) continue;
                            const d = closest_source_distance.value(v);
                            if ((!local and in_cell) or d > best) {
                                local = in_cell;
                                best = d;
                                repair = v;
                            }
                        };
                        if (repair == null) return err;
                    },
                    else => return err,
                };
            }
            const vertex = repair orelse break;
            try source_vertices.ensureUnusedCapacity(allocator, 1);
            try source_vertex_sample.ensureUnusedCapacity(allocator, 1);
            const sample = try pd.addRepairSample(vertex);
            source_vertices.appendAssumeCapacity(vertex);
            source_vertex_sample.putAssumeCapacityNoClobber(vertex.index, sample);
        }

        // Publish the final partition for inspection.
        var vertex_color, _ = try pd.surface_mesh.getOrAddData(.vertex, Vec3f, "closest_sample_color");
        var vertex_it = pd.surface_mesh.vertexIterator();
        while (vertex_it.next()) |v| {
            const source = closest_source_vertex.value(v).?;
            const sample = source_vertex_sample.get(source.index).?;
            vertex_color.valuePtr(v).* = pd.sample_color.value(sample);
        }
        pd.app_ctx.surface_mesh_store.surfaceMeshDataUpdated(pd.surface_mesh, .vertex, f32, closest_source_distance);
        pd.app_ctx.surface_mesh_store.surfaceMeshDataUpdated(pd.surface_mesh, .vertex, Vec3f, vertex_color);

        const ssm = pd.samples_surface_mesh.?;
        var sample_it = pd.samples_surface_mesh.?.vertexIterator();
        const info_sm = pd.app_ctx.surface_mesh_store.surfaceMeshInfo(pd.surface_mesh);
        pd.normal_per_sample, _ = try ssm.getOrAddData(.vertex, Vec3f, "sample_normal");

        while (sample_it.next()) |ssm_vertex| {
            const s = pd.ssm_vertex_sample.value(ssm_vertex);
            const sm_v = pd.sample_surface_point.value(s).type.vertex;

            const normal = vec.normalized(info_sm.std_datas.vertex_normal.?.value(pd.surface_mesh.vertex(sm_v)));
            pd.normal_per_sample.valuePtr(ssm_vertex).* = normal;

            const origin_it_v = pd.it_ctx.?.intrinsic_vertex_extrinsic_sp.value(pd.surface_mesh.vertex(sm_v)).type.vertex;
            const next_it_v = pd.surface_mesh.vertex(pd.it_ctx.?.intrinsic_surface_mesh.phi1(origin_it_v));
            const edge_direction = vec.sub(info_sm.std_datas.vertex_position.?.value(next_it_v), info_sm.std_datas.vertex_position.?.value(pd.it_ctx.?.intrinsic_surface_mesh.vertex(origin_it_v)));
            const ref_direction = vec.normalized(edge_direction);
            pd.ref_direction_per_sample.valuePtr(ssm_vertex).* = ref_direction;
        }
        pd.app_ctx.view.requestRedraw();

        pd.app_ctx.surface_mesh_store.surfaceMeshCellSetUpdated(pd.surface_mesh, .edge, pd.surface_mesh.getCellSet(.edge, "shortest_paths").?);
        const elapsed: f64 = @floatFromInt(std.Io.Timestamp.untilNow(t, pd.app_ctx.io, .real).nanoseconds);
        pd.samples_connected = true;
        zgp_log.info("Connected {d} input seeds with {d} additional repair seeds", .{ initial_count, source_vertices.items.len - initial_count });
        zgp_log.info("Samples SurfaceMesh computed in : {d:.3}ms", .{elapsed / std.time.ns_per_ms});
    }

    fn addRepairSample(pd: *ParameterizationData, v: SurfaceMesh.Vertex) !PointCloud.Point {
        const sm = pd.surface_mesh;
        const positions = pd.app_ctx.surface_mesh_store.surfaceMeshInfo(sm).std_datas.vertex_position.?;
        try pd.vertex_sample.ensureUnusedCapacity(pd.app_ctx.allocator, 1);
        const p = try pd.samples.?.addPoint();
        pd.sample_surface_point.valuePtr(p).* = .{ .surface_mesh = sm, .type = .{ .vertex = sm.dart(v) } };
        pd.sample_position.valuePtr(p).* = positions.value(v);
        pd.samples_texture_position.valuePtr(p).* = .{ -1.0, -1.0 };
        try pd.assignRandomColorsToSample(p, pd.app_ctx.rng.random());
        pd.vertex_sample.putAssumeCapacity(v.index, {});
        pd.samplesID_per_vertex.valuePtr(v).* = @intCast(p);
        return p;
    }

    const Topology = struct { euler: i64, boundaries: u32 };

    fn meshTopology(sm: *SurfaceMesh) !Topology {
        return .{
            .euler = @as(i64, sm.nbCells(.vertex)) - sm.nbCells(.edge) + sm.nbCells(.face),
            .boundaries = try sm.nbBoundaryFaces(),
        };
    }

    // When the dual merges or fills boundary loops, refine on an actual boundary.
    // Prefer the least represented loop so a small hole is not starved by a large one.
    fn boundaryRepairVertex(pd: *ParameterizationData, distances: SurfaceMesh.VertexData(f32)) !?SurfaceMesh.Vertex {
        const sm = pd.surface_mesh;
        var visited = try SurfaceMesh.DartMarker.init(sm);
        defer visited.deinit();
        var result: ?SurfaceMesh.Vertex = null;
        var min_seeds: usize = std.math.maxInt(usize);
        var darts = sm.dartIterator();
        while (darts.next()) |d| {
            if (!sm.isBoundaryDart(d) or visited.isMarked(d)) continue;
            var count: usize = 0;
            var candidate: ?SurfaceMesh.Vertex = null;
            var farthest: f32 = -1;
            var loop = sm.faceDartIterator(d);
            while (loop.next()) |bd| {
                visited.mark(bd);
                const v = sm.vertex(bd);
                if (pd.vertex_sample.contains(v.index)) {
                    count += 1;
                } else if (distances.value(v) > farthest) {
                    candidate = v;
                    farthest = distances.value(v);
                }
            }
            if (candidate != null and count < min_seeds) {
                result = candidate;
                min_seeds = count;
            }
        }
        return result;
    }

    fn buildSampleDual(
        pd: *ParameterizationData,
        edge_length: SurfaceMesh.EdgeData(f32),
        source_vertex_sample: *const std.AutoArrayHashMapUnmanaged(u32, PointCloud.Point),
        closest_source_distance: SurfaceMesh.VertexData(f32),
        closest_source_vertex: SurfaceMesh.VertexData(?SurfaceMesh.Vertex),
        predecessor: SurfaceMesh.VertexData(?SurfaceMesh.Dart),
        input_topology: Topology,
        repair_owner: *?SurfaceMesh.Vertex,
    ) !void {
        const ssm = pd.samples_surface_mesh.?;
        errdefer ssm.clearRetainingCapacity();
        // Each side of a dual triangle starts on a specific crossed mesh edge.
        var dual_side: std.AutoArrayHashMapUnmanaged(SurfaceMesh.Dart, SurfaceMesh.Dart) = .empty;
        defer dual_side.deinit(pd.app_ctx.allocator);
        var crossings: std.AutoHashMapUnmanaged(SurfaceMesh.Dart, SurfaceMesh.Dart) = .empty;
        defer crossings.deinit(pd.app_ctx.allocator);
        // this data is used to map each sample to the index of its corresponding vertex in the samples SurfaceMesh
        var sample_ssm_vertex = try pd.samples.?.addData(SurfaceMesh.Vertex, "sample_ssm_vertex_index");
        defer pd.samples.?.removeData(sample_ssm_vertex);
        // create a vertex in the samples SurfaceMesh for each sample
        var point_it = pd.samples.?.pointIterator();
        while (point_it.next()) |sample| {
            const sp = pd.sample_surface_point.value(sample);
            if (sp.type == .vertex) { // all samples are snapped to vertices, so this is always true
                const vertex = try pd.samples_surface_mesh.?.addCell(.vertex); // get a new vertex
                pd.ssm_vertex_position.valuePtr(vertex).* = pd.sample_position.value(sample); // copy the position of the sample to the new vertex
                pd.ssm_vertex_sample.valuePtr(vertex).* = sample; // map the new vertex to the sample
                sample_ssm_vertex.valuePtr(sample).* = vertex; // map the sample to the new vertex
            } else unreachable; // all samples are snapped to vertices, so this should never happen
        }
        var represented: std.AutoHashMapUnmanaged(u32, void) = .empty;
        defer represented.deinit(pd.app_ctx.allocator);
        const sm = pd.surface_mesh;
        var faces = sm.faceIterator();
        while (faces.next()) |f| {
            const d = sm.dart(f);
            const darts = [3]SurfaceMesh.Dart{ d, sm.phi1(d), sm.phi_1(d) };
            var labels: [3]u32 = undefined;
            for (darts, 0..) |fd, k| labels[k] = closest_source_vertex.value(sm.vertex(fd)).?.index;
            if (labels[0] == labels[1] or labels[1] == labels[2] or labels[2] == labels[0]) continue;
            var side = try ssm.addUnboundedFace(3);
            for (darts, labels) |fd, label| {
                const sample = source_vertex_sample.get(label).?;
                ssm.setDartCell(side, sample_ssm_vertex.value(sample));
                try represented.put(pd.app_ctx.allocator, sample, {});
                try dual_side.put(pd.app_ctx.allocator, fd, side);
                side = ssm.phi1(side);
            }
        }
        if (represented.count() != source_vertex_sample.count()) {
            var seeds = source_vertex_sample.iterator();
            while (seeds.next()) |entry| {
                if (!represented.contains(entry.value_ptr.*)) {
                    repair_owner.* = .{ .index = entry.key_ptr.* };
                    return error.SeedWithoutIncidentTriangle;
                }
            }
        }

        var nb_boundary_edges: usize = 0;
        var sides = dual_side.iterator();
        while (sides.next()) |entry| {
            const side = entry.value_ptr.*;
            if (ssm.phi2(side) != side) continue;
            var crossed = entry.key_ptr.*;
            var best = crossed;
            var best_cost = std.math.inf(f32);
            while (true) {
                const cost = closest_source_distance.value(sm.vertex(crossed)) +
                    edge_length.value(sm.edge(crossed)) +
                    closest_source_distance.value(sm.vertex(sm.phi1(crossed)));
                if (cost < best_cost) {
                    best_cost = cost;
                    best = crossed;
                }
                const across = sm.phi2(crossed);
                if (sm.isBoundaryDart(across)) {
                    nb_boundary_edges += 1;
                    break;
                }
                if (dual_side.get(across)) |other| {
                    ssm.phi2Sew(side, other);
                    try crossings.put(pd.app_ctx.allocator, other, sm.phi2(best));
                    break;
                }
                // A two-region triangle has exactly one other side on this interface.
                const next = sm.phi1(across);
                crossed = if (closest_source_vertex.value(sm.vertex(next)).?.index !=
                    closest_source_vertex.value(sm.vertex(sm.phi1(next))).?.index) next else sm.phi_1(across);
            }
            try crossings.put(pd.app_ctx.allocator, side, best);
        }
        if (nb_boundary_edges > 0) {
            _ = try ssm.close();
        }

        try ssm.initCells(.vertex);
        try ssm.initCells(.edge);
        // Cleanup may visit every edge even if connectivity or a later path fails.
        pd.ssm_edge_path.data.fill(.empty);
        errdefer {
            var paths = pd.ssm_edge_path.data.iterator();
            while (paths.next()) |entry| entry.value_ptr.deinit(pd.app_ctx.allocator);
        }
        try ssm.initCells(.face);

        var vertices = ssm.vertexIterator();
        while (vertices.next()) |v| {
            var fan = ssm.vertexDartIterator(ssm.dart(v));
            var count: u32 = 0;
            while (fan.next() != null) count += 1;
            if (count != ssm.degree(v)) {
                const sample = pd.ssm_vertex_sample.value(v);
                repair_owner.* = sm.vertex(pd.sample_surface_point.value(sample).type.vertex);
                return error.SplitSeedFan;
            }
        }
        const topology = try meshTopology(ssm);
        if (topology.boundaries != input_topology.boundaries) return error.BoundaryMismatch;
        if (topology.euler != input_topology.euler) {
            // A connected Voronoi cell with a handle or a hole cannot be represented
            // by one dual vertex. Its monochromatic subcomplex has Euler number < 1.
            const chi = try pd.app_ctx.allocator.alloc(i64, source_vertex_sample.count());
            defer pd.app_ctx.allocator.free(chi);
            @memset(chi, 0);
            var vi = sm.vertexIterator();
            while (vi.next()) |v| chi[source_vertex_sample.getIndex(closest_source_vertex.value(v).?.index).?] += 1;
            var ei = sm.edgeIterator();
            while (ei.next()) |e| {
                const d = sm.dart(e);
                const a = closest_source_vertex.value(sm.vertex(d)).?.index;
                const b = closest_source_vertex.value(sm.vertex(sm.phi2(d))).?.index;
                if (a == b) chi[source_vertex_sample.getIndex(a).?] -= 1;
            }
            faces.reset();
            while (faces.next()) |f| {
                const d = sm.dart(f);
                const a = closest_source_vertex.value(sm.vertex(d)).?.index;
                const b = closest_source_vertex.value(sm.vertex(sm.phi1(d))).?.index;
                const c_label = closest_source_vertex.value(sm.vertex(sm.phi_1(d))).?.index;
                if (a == b and a == c_label) chi[source_vertex_sample.getIndex(a).?] += 1;
            }
            for (chi, source_vertex_sample.keys()) |value, seed| {
                if (value < 1) {
                    repair_owner.* = .{ .index = seed };
                    break;
                }
            }
            return error.TopologyMismatch;
        }
        if (builtin.mode == .debug and !try ssm.checkIntegrity()) return error.InvalidSamplesSurfaceMesh;

        const shortest_paths_set = try sm.getOrAddCellSet(.edge, "shortest_paths");
        shortest_paths_set.clear();
        errdefer shortest_paths_set.clear();
        var edges = ssm.edgeIterator();
        while (edges.next()) |e| {
            const bridge = crossings.get(ssm.dart(e)).?;
            const path = pd.ssm_edge_path.valuePtr(e);
            var v = sm.vertex(bridge);
            while (predecessor.value(v)) |d| {
                try path.append(pd.app_ctx.allocator, d);
                v = sm.vertex(d);
            }
            std.mem.reverse(SurfaceMesh.Dart, path.items);
            try path.append(pd.app_ctx.allocator, bridge);
            v = sm.vertex(sm.phi1(bridge));
            while (predecessor.value(v)) |d| {
                try path.append(pd.app_ctx.allocator, sm.phi2(d));
                v = sm.vertex(d);
            }
            for (path.items) |d| try shortest_paths_set.add(sm.edge(d));
        }
    }

    pub fn parameterizeSamplePatches(
        pd: *ParameterizationData,
    ) !void {
        if (!pd.samples_connected) {
            return error.SamplesNotConnected;
        }

        if (!pd.uv_computed) {
            pd.triangle_dart, _ = try pd.surface_mesh.getOrAddData(.face, SurfaceMesh.Dart, "triangle_dart");
            pd.triangle_uvs, _ = try pd.surface_mesh.getOrAddData(.face, TriangleUVs, "triangle_uvs");
        }

        const t = std.Io.Timestamp.now(pd.app_ctx.io, .real);

        // init the triangle canonical Dart & UVs data
        var sm_f_it = pd.surface_mesh.faceIterator();
        while (sm_f_it.next()) |f| {
            pd.triangle_dart.valuePtr(f).* = pd.surface_mesh.dart(f);
            pd.triangle_uvs.valuePtr(f).* = .init();
        }

        // storage for the UV coordinates of the vertices of the patch currently being processed, in the tangent
        // space of its origin vertex; reused (and fully overwritten before being read) for each patch
        var current_patch_uv = try pd.surface_mesh.addData(.vertex, Vec2f, "__current_patch_uv");
        defer pd.surface_mesh.removeData(current_patch_uv);
        // storage for the distance of the vertices of the patch currently being processed to the boundary of the patch; reused (and fully overwritten before being read) for each patch
        var current_patch_distance_to_boundary = try pd.surface_mesh.addData(.vertex, f32, "__current_patch_distance_to_boundary");
        defer pd.surface_mesh.removeData(current_patch_distance_to_boundary);

        // this data is used to store the incoming dart for each vertex in the shortest path tree
        // a null value indicates a vertex that has not been reached yet
        var incoming_dart = try pd.it_ctx.?.intrinsic_surface_mesh.addData(.vertex, ?SurfaceMesh.Dart, "__incoming_dart");
        defer pd.it_ctx.?.intrinsic_surface_mesh.removeData(incoming_dart);

        // Priority queue type for darts of the SurfaceMesh to expand from, ordered by their distance from the origin vertex
        const DartInfo = struct {
            const DartInfo = @This();
            dart: SurfaceMesh.Dart,
            distance: f32, // distance, as a sum of edge lengths, from the origin vertex to the vertex pointed to by the dart
            uv: Vec2f, // UV coordinate of the vertex of the dart in the patch of the origin vertex
            global_angle: f32, // angle formed by the edge of the dart w.r.t. the tangent space of the origin vertex
            pub fn cmp(_: void, a: DartInfo, b: DartInfo) std.math.Order {
                const distance_order = std.math.order(a.distance, b.distance);
                if (distance_order != .eq) return distance_order;
                // tie-breaker: use Dart indices to have a deterministic order
                return std.math.order(a.dart, b.dart);
            }
        };
        const DartQueue = std.PriorityQueue(DartInfo, void, DartInfo.cmp);

        // the dart queue used to expand the shortest path tree from the origin vertex
        var dart_queue: DartQueue = .empty;
        defer dart_queue.deinit(pd.app_ctx.allocator);

        // the set of vertex indices (in the underlying SurfaceMesh) that belong to the patch of the origin vertex,
        // established during the flood fill over the faces of the underlying SurfaceMesh (see below)
        // vertices are progressively removed from this set as their UV coordinates are computed and the expansion is stopped when the set is empty
        // this design is due to the fact that the UV coordinates are computed on the intrinsic triangulation which does not share the same connectivity
        var patch_vertex_indices_set: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
        defer patch_vertex_indices_set.deinit(pd.app_ctx.allocator);
        // the list of vertices (in the underlying SurfaceMesh) that belong to the patch of the origin vertex
        // built progressively while removing vertices from the patch_vertex_indices_set as their UV coordinates are computed
        // used afterwards to compute the distance of each vertex of the patch to the boundary of the patch
        var patch_vertices: std.ArrayList(SurfaceMesh.Vertex) = .empty;
        defer patch_vertices.deinit(pd.app_ctx.allocator);
        // the set of edge indices (in the underlying SurfaceMesh) that bound the patch
        // built from the edge paths registered on the edges of the samples SurfaceMesh that are opposite to the origin vertex in each of its incident faces
        // used to delimit the flood fill over the faces of the underlying SurfaceMesh that belong to the patch of the origin vertex
        var patch_boundary_edge_indices: std.AutoArrayHashMapUnmanaged(u32, void) = .empty;
        defer patch_boundary_edge_indices.deinit(pd.app_ctx.allocator);
        // the list of segments (pairs of vertices in the underlying SurfaceMesh) that bound the patch (built alongside the patch_boundary_edge_indices)
        // used to compute the distance of each vertex of the patch to the boundary of the patch
        var patch_boundary_segments: std.ArrayList([2]SurfaceMesh.Vertex) = .empty;
        defer patch_boundary_segments.deinit(pd.app_ctx.allocator);
        // the queue and marker used to flood fill the faces of the underlying SurfaceMesh that belong to the patch
        // used to establish the set of vertices that belong to the patch, starting from the faces incident to the origin vertex
        var patch_faces: std.ArrayList(SurfaceMesh.Face) = .empty;
        defer patch_faces.deinit(pd.app_ctx.allocator);
        var patch_faces_visited: SurfaceMesh.FaceMarker = try .init(pd.surface_mesh);
        defer patch_faces_visited.deinit();

        var problematic_faces = try pd.surface_mesh.getOrAddCellSet(.face, "problematic_faces");
        problematic_faces.clear();
        var problematic_vertices = try pd.surface_mesh.getOrAddCellSet(.vertex, "problematic_vertices");
        problematic_vertices.clear();

        var ssm_v_it = pd.samples_surface_mesh.?.vertexIterator();
        while (ssm_v_it.next()) |ssm_v| {
            const sample = pd.ssm_vertex_sample.value(ssm_v);
            const origin_v = pd.surface_mesh.vertex(pd.sample_surface_point.value(sample).type.vertex);

            // collect the edges that delimit the patch of the underlying SurfaceMesh that will be parameterized around the origin vertex
            patch_boundary_edge_indices.clearRetainingCapacity();
            patch_boundary_segments.clearRetainingCapacity();
            {
                var dart_it = pd.samples_surface_mesh.?.vertexDartIterator(pd.samples_surface_mesh.?.dart(ssm_v));
                while (dart_it.next()) |d| {
                    if (pd.samples_surface_mesh.?.isBoundaryDart(d)) continue;
                    const d1 = pd.samples_surface_mesh.?.phi1(d);
                    const edge_path = pd.ssm_edge_path.value(pd.samples_surface_mesh.?.edge(d1));
                    for (edge_path.items) |dart| {
                        try patch_boundary_edge_indices.put(pd.app_ctx.allocator, pd.surface_mesh.edge(dart).index, {});
                        try patch_boundary_segments.append(pd.app_ctx.allocator, .{
                            pd.surface_mesh.vertex(dart),
                            pd.surface_mesh.vertex(pd.surface_mesh.phi1(dart)),
                        });
                    }
                }
            }
            // flood fill the faces of the underlying SurfaceMesh, starting from the faces incident to the origin vertex
            // and without crossing the boundary edges collected above, to establish the list of vertices that belong to the patch
            // and register the sample in each triangle of the patch
            // WARNING: in some degenerate cases, in a samples SurfaceMesh triangle ABC, the shortest path from A to C may completely overlap with the shortest path from A to B and B to C (the shortest path from A to C goes through B)
            // in these cases, the triangle ABC has an empty region in the underlying SurfaceMesh, and some triangles incident to the origin vertex actually do not belong to the patch of the origin vertex
            // and the flood fill will not be bounded by the boundary edges and will go over the whole mesh
            patch_vertex_indices_set.clearRetainingCapacity();
            patch_vertices.clearRetainingCapacity();
            patch_faces.clearRetainingCapacity();
            {
                var problematic = false;
                var origin_dart_it = pd.surface_mesh.vertexDartIterator(pd.surface_mesh.dart(origin_v));
                while (origin_dart_it.next()) |d| {
                    if (pd.surface_mesh.isBoundaryDart(d)) continue;
                    const f = pd.surface_mesh.face(d);
                    if (!patch_faces_visited.isMarked(f)) {
                        patch_faces_visited.mark(f);
                        try patch_faces.append(pd.app_ctx.allocator, f);
                        pd.triangle_uvs.valuePtr(f).registerSample(sample) catch {
                            // std.debug.print("Error registering sample {d} in triangle {d}: {}\n", .{ sample, f.index(), err });
                            try problematic_faces.add(f);
                            problematic = true;
                        };
                    }
                }
                var i: usize = 0;
                while (i < patch_faces.items.len) : (i += 1) {
                    const f = patch_faces.items[i];
                    var face_dart_it = pd.surface_mesh.faceDartIterator(pd.surface_mesh.dart(f));
                    while (face_dart_it.next()) |d| {
                        try patch_vertex_indices_set.put(pd.app_ctx.allocator, pd.surface_mesh.vertex(d).index, {});
                        if (patch_boundary_edge_indices.contains(pd.surface_mesh.edge(d).index)) {
                            continue; // do not cross a patch boundary edge
                        }
                        const opposite = pd.surface_mesh.phi2(d);
                        if (pd.surface_mesh.isBoundaryDart(opposite)) continue;
                        const nf = pd.surface_mesh.face(opposite);
                        if (!patch_faces_visited.isMarked(nf)) {
                            patch_faces_visited.mark(nf);
                            try patch_faces.append(pd.app_ctx.allocator, nf);
                            pd.triangle_uvs.valuePtr(nf).registerSample(sample) catch {
                                // std.debug.print("Error registering sample {d} in triangle {d}: {}\n", .{ sample, nf.index(), err });
                                try problematic_faces.add(nf);
                                problematic = true;
                            };
                        }
                    }
                }
                if (problematic and patch_faces.items.len > 1000) {
                    try problematic_vertices.add(origin_v);
                }
                // unmark the visited faces so the marker can be reused for the next origin vertex
                for (patch_faces.items) |f| {
                    patch_faces_visited.unmark(f);
                }
                // the origin vertex is never popped from the shortest path tree expansion below, so remove it now
                _ = patch_vertex_indices_set.swapRemove(origin_v.index);
                try patch_vertices.append(pd.app_ctx.allocator, origin_v);
            }

            // initialize the queue with the darts outgoing from the origin vertex
            dart_queue.clearRetainingCapacity();
            {
                const origin_v_angle_sum = pd.it_ctx.?.extrinsic_vertex_angle_sum.value(origin_v);
                var dart_it = pd.it_ctx.?.intrinsic_surface_mesh.vertexDartIterator(pd.it_ctx.?.intrinsic_surface_mesh.dart(origin_v));
                while (dart_it.next()) |d| {
                    try dart_queue.push(
                        pd.app_ctx.allocator,
                        .{
                            .dart = d,
                            .distance = pd.it_ctx.?.intrinsic_edge_length.value(pd.it_ctx.?.intrinsic_surface_mesh.edge(d)),
                            .uv = .{ 0.0, 0.0 },
                            .global_angle = pd.it_ctx.?.intrinsic_halfedge_extrinsic_sp_angle.data.value(d) / origin_v_angle_sum * std.math.tau,
                        },
                    );
                }
                current_patch_uv.valuePtr(origin_v).* = .{ 0.0, 0.0 };
            }

            incoming_dart.data.fill(null);
            while (dart_queue.pop()) |d_info| {
                const pointed_v = pd.it_ctx.?.intrinsic_surface_mesh.vertex(pd.it_ctx.?.intrinsic_surface_mesh.phi1(d_info.dart));
                // if the pointed vertex has already been reached, or is the origin vertex, skip it
                if (incoming_dart.value(pointed_v) != null or pointed_v.index == origin_v.index) {
                    continue;
                }
                // the queue is ordered by distance, so the first time we reach a vertex is the shortest path to it
                incoming_dart.valuePtr(pointed_v).* = d_info.dart;

                // the UV coordinate of pointed_v is the UV coordinate of v + the vector from v to pointed_v in the tangent space of the origin vertex
                const l = pd.it_ctx.?.intrinsic_edge_length.value(pd.it_ctx.?.intrinsic_surface_mesh.edge(d_info.dart));
                const uv = vec.add(d_info.uv, .{
                    l * std.math.cos(d_info.global_angle),
                    l * std.math.sin(d_info.global_angle),
                });

                // the UV coordinate is only recorded if the vertex belongs to the patch of the origin vertex;
                // the patch is completely covered when all of its vertices have been reached, and the expansion can then stop
                if (patch_vertex_indices_set.swapRemove(pointed_v.index)) { // return true if the vertex was in the set and has been removed
                    try patch_vertices.append(pd.app_ctx.allocator, pointed_v);
                    current_patch_uv.valuePtr(pointed_v).* = uv;
                    if (patch_vertex_indices_set.count() == 0) {
                        break; // all vertices of the patch have been reached, we can stop the expansion
                    }
                }
                // otherwise, enqueue the edges outgoing from pointed_v
                var dart_it = pd.it_ctx.?.intrinsic_surface_mesh.vertexDartIterator(pd.it_ctx.?.intrinsic_surface_mesh.dart(pointed_v));
                // a_prev is the angle of the edge from pointed_v to v (i.e. looking back in the shortest path towards the origin vertex)
                // in the local tangent space of pointed_v
                const pointed_v_angle_sum = pd.it_ctx.?.extrinsic_vertex_angle_sum.value(pointed_v);
                const a_prev = pd.it_ctx.?.intrinsic_halfedge_extrinsic_sp_angle.data.value(pd.it_ctx.?.intrinsic_surface_mesh.phi2(d_info.dart)) / pointed_v_angle_sum * std.math.tau;
                while (dart_it.next()) |out_d| {
                    const nv = pd.it_ctx.?.intrinsic_surface_mesh.vertex(pd.it_ctx.?.intrinsic_surface_mesh.phi1(out_d));
                    // if the neighbor vertex across the edge has already been reached, skip it
                    if (incoming_dart.value(nv) != null) {
                        continue;
                    }
                    // a is the angle of the edge from pointed_v to nv in the local tangent space of pointed_v
                    const a = pd.it_ctx.?.intrinsic_halfedge_extrinsic_sp_angle.data.value(out_d) / pointed_v_angle_sum * std.math.tau;
                    const delta_a = a - a_prev; // this encodes the difference between where we go and where we come from
                    try dart_queue.push(
                        pd.app_ctx.allocator,
                        .{
                            .dart = out_d,
                            .distance = d_info.distance + pd.it_ctx.?.intrinsic_edge_length.value(pd.it_ctx.?.intrinsic_surface_mesh.edge(out_d)),
                            .uv = uv,
                            // the global angle (i.e. angle in the tangent space of the origin vertex) for this outgoing dart
                            // is the global angle of the edge we come from + delta_a + PI (modulo 2*PI)
                            .global_angle = @mod(d_info.global_angle + delta_a + std.math.pi, std.math.tau),
                        },
                    );
                }
            }

            // compute the distance of each vertex of the patch to the boundary of the patch, in the UV space of the patch
            for (patch_vertices.items) |v| {
                const p = current_patch_uv.value(v);
                var min_dist_squared = std.math.floatMax(f32);
                for (patch_boundary_segments.items) |segment| {
                    const a = current_patch_uv.value(segment[0]);
                    const b = current_patch_uv.value(segment[1]);
                    const dist = geometry_utils.squaredDistanceSegmentPoint(a, b, p);
                    if (dist < min_dist_squared) {
                        min_dist_squared = dist;
                    }
                }
                current_patch_distance_to_boundary.valuePtr(v).* = std.math.sqrt(min_dist_squared);
            }

            // re-center the patch's UV space on its farthest-from-the-boundary vertex instead of on the origin (sample) vertex
            // and normalize the distance to boundary values accordingly, so that the distance at the origin is 1 and the distance on the boundary is 0
            {
                var farthest_v = origin_v;
                var farthest_dist = current_patch_distance_to_boundary.value(origin_v);
                for (patch_vertices.items) |v| {
                    const d = current_patch_distance_to_boundary.value(v);
                    if (d > farthest_dist) {
                        farthest_dist = d;
                        farthest_v = v;
                    }
                }
                const new_origin_uv = current_patch_uv.value(farthest_v);
                for (patch_vertices.items) |v| {
                    current_patch_uv.valuePtr(v).* = vec.sub(current_patch_uv.value(v), new_origin_uv);
                    // commented out version normalizes the distance smoothly to 0 at the boundary and 1 at the farthest vertex, even if the farthest vertex is not the origin vertex
                    // not useful now that the origin of the patch is re-centered on the farthest vertex
                    current_patch_distance_to_boundary.valuePtr(v).* /= farthest_dist; // / (current_patch_distance_to_boundary.value(v) + vec.norm(current_patch_uv.value(v)));
                }
            }

            // now that the UV coordinates and distance to boundary of the patch vertices are known, write them directly into the triangle_uvs
            // data of the patch faces, in the order induced by the canonical dart of each triangle
            for (patch_faces.items) |f| {
                const tri_dart = pd.triangle_dart.value(f);
                const v0 = pd.surface_mesh.vertex(tri_dart);
                const v1 = pd.surface_mesh.vertex(pd.surface_mesh.phi1(tri_dart));
                const v2 = pd.surface_mesh.vertex(pd.surface_mesh.phi_1(tri_dart));
                const tri_uvs = pd.triangle_uvs.valuePtr(f);
                const slot = for (tri_uvs.samples, 0..) |s, idx| {
                    if (s == sample) break idx;
                } else continue; // unreachable; // the sample was registered in this face during the flood fill above, so it must be found
                tri_uvs.uvs[slot] = .{
                    current_patch_uv.value(v0),
                    current_patch_uv.value(v1),
                    current_patch_uv.value(v2),
                };
                tri_uvs.distance_to_boundary[slot] = .{
                    current_patch_distance_to_boundary.value(v0),
                    current_patch_distance_to_boundary.value(v1),
                    current_patch_distance_to_boundary.value(v2),
                };
            }
        }

        pd.app_ctx.surface_mesh_store.surfaceMeshCellSetUpdated(pd.surface_mesh, .face, problematic_faces);
        pd.app_ctx.surface_mesh_store.surfaceMeshCellSetUpdated(pd.surface_mesh, .vertex, problematic_vertices);
        pd.app_ctx.surface_mesh_store.surfaceMeshDataUpdated(pd.surface_mesh, .face, TriangleUVs, pd.triangle_uvs);
        pd.app_ctx.view.requestRedraw();

        pd.uv_computed = true;

        const elapsed: f64 = @floatFromInt(std.Io.Timestamp.untilNow(t, pd.app_ctx.io, .real).nanoseconds);
        zgp_log.info("Patches parameterized in : {d:.3}ms", .{elapsed / std.time.ns_per_ms});
    }

    const Distortion = struct {
        shearing: f64 = 0,
        area: f64 = 0,
        total: f64 = 0,
    };

    fn patchDistortion(F: mat.Mat3d) Distortion {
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
            const X = mat.mat3fToMat3d(.{ edge_01, edge_02, normal });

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
                const U: mat.Mat3f = .{ uv_edge_01, uv_edge_02, uv_normal };

                // Eq. (4): F maps the extended UV basis to the geometric basis.
                const U_inv = eigen.computeInverse3d(mat.mat3fToMat3d(U)) orelse continue;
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
/// If the destroyed SurfaceMesh is used as samples SurfaceMesh for a SurfaceMesh, inform the associated ParameterizationData.
/// If the destroyed SurfaceMesh is the underlying SurfaceMesh of a ParameterizationData, inform the associated ParameterizationData.
pub fn surfaceMeshDestroyed(m: *Module, surface_mesh: *SurfaceMesh) void {
    const smp: *SurfaceMeshParameterization = @alignCast(@fieldParentPtr("module", m));
    // first case: the destroyed SurfaceMesh is used as samples SurfaceMesh for a SurfaceMesh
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
                const position_vbo = smp.app_ctx.surface_mesh_store.dataVBO(.vertex, Vec3f, vertex_position);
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
                const position_vbo = smp.app_ctx.surface_mesh_store.dataVBO(.vertex, Vec3f, data);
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

pub fn draw(m: *Module, view_matrix: mat.Mat4f, projection_matrix: mat.Mat4f) void {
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
                                    pd.connectSamples(info.std_datas.edge_length.?, info.std_datas.corner_angle.?) catch |err| {
                                        std.debug.print("Error during samples connectivity computation: {}\n", .{err});
                                    };
                                    pd.parameterizeSamplePatches() catch |err| {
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
                                    pd.connectSamples(info.std_datas.edge_length.?, info.std_datas.corner_angle.?) catch |err| {
                                        std.debug.print("Error during samples connectivity computation: {}\n", .{err});
                                    };
                                    pd.parameterizeSamplePatches() catch |err| {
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
                            pd.connectSamples(info.std_datas.edge_length.?, info.std_datas.corner_angle.?) catch |err| {
                                std.debug.print("Error during samples connectivity computation: {}\n", .{err});
                            };
                            pd.parameterizeSamplePatches() catch |err| {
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
                \\ - a BVH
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
            info.std_datas.edge_length == null or
            info.std_datas.corner_angle == null;
        if (disabled) {
            c.ImGui_BeginDisabled(true);
        }
        if (c.ImGui_ButtonEx("Connect samples", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            pd.connectSamples(info.std_datas.edge_length.?, info.std_datas.corner_angle.?) catch |err| {
                std.debug.print("Error during samples connectivity computation: {}\n", .{err});
            };
        }
        if (disabled) {
            imgui_utils.tooltip(
                \\ Requires:
                \\ - generated samples
                \\ Following data should be available:
                \\ - std edge_length
                \\ - std corner_angle
            );
            c.ImGui_EndDisabled();
        }
    }
    {
        c.ImGui_SeparatorText("Sample patches parameterization");
        const disabled =
            pd.samples == null or
            !pd.samples_connected;
        if (disabled) {
            c.ImGui_BeginDisabled(true);
        }
        if (c.ImGui_ButtonEx("Parameterize sample patches", c.ImVec2{ .x = c.ImGui_GetContentRegionAvail().x, .y = 0.0 })) {
            pd.parameterizeSamplePatches() catch |err| {
                std.debug.print("Error during sample patches parameterization: {}\n", .{err});
            };
        }
        if (disabled) {
            imgui_utils.tooltip(
                \\ Requires:
                \\ - generated & connected samples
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
