const std = @import("std");
const assert = std.debug.assert;

const SurfaceMesh = @import("SurfaceMesh.zig");
const invalid_index = @import("../../utils/data.zig").invalid_index;

const vec = @import("../../geometry/vec.zig");
const Vec2f = vec.Vec2f;
const Vec3f = vec.Vec3f;

const eigen = @import("../../geometry/eigen.zig");
const SparseMatrix = eigen.SparseMatrix;
const FactorizedSparseMatrix = eigen.FactorizedSparseMatrix;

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

/// Configuration parameters for Symmetric Dirichlet SLIM patch parameterization.
pub const SlimConfig = struct {
    max_iterations: u32 = 20,
    rel_energy_tol: f64 = 1e-4,
    isometric_tol: f64 = 1e-4,
    min_area_ratio: f64 = 1e-8,
    /// Minimum weight ratio applied at patch boundary triangles relative to central triangles.
    /// Set to 1.0 to disable bias and use uniform 3D triangle areas.
    boundary_weight_min: f64 = 0.2,
    /// Exponent controlling the center-to-boundary weight falloff profile.
    weight_falloff_exponent: f64 = 1.0,
};

/// Outcome of parameterizing a single patch.
pub const PatchStatus = enum {
    slim_warm_start,
    tutte_free_slim,
    tutte_fixed_boundary_slim,
    non_disk_fallback,
};

/// Result of parameterizing a single patch.
pub const PatchSolveResult = struct {
    status: PatchStatus,
    slim_iterations: u32,
};

/// Precomputed 2D local rest frame and UV-gradient operator B_t for a 3D triangle.
/// B_t = [ -a,      a, 0 ]
///       [ -(b+c),  b, c ]
/// mapping [u0, u1, u2]^T to the 2D gradient vector in the triangle's local orthonormal frame.
pub const TriRestFrame = struct {
    area: f64,
    a: f64,
    b: f64,
    c: f64,

    pub fn fromPositions3d(p0: [3]f64, p1: [3]f64, p2: [3]f64) TriRestFrame {
        const min_len: f64 = 1e-12;
        const e1 = [3]f64{ p1[0] - p0[0], p1[1] - p0[1], p1[2] - p0[2] };
        const e2 = [3]f64{ p2[0] - p0[0], p2[1] - p0[1], p2[2] - p0[2] };

        const raw_x1 = @sqrt(e1[0] * e1[0] + e1[1] * e1[1] + e1[2] * e1[2]);
        if (raw_x1 < min_len) {
            return .{
                .area = 0.5 * min_len * min_len,
                .a = 1.0 / min_len,
                .b = 0.0,
                .c = 1.0 / min_len,
            };
        }

        const x_hat = [3]f64{ e1[0] / raw_x1, e1[1] / raw_x1, e1[2] / raw_x1 };
        const x2 = e2[0] * x_hat[0] + e2[1] * x_hat[1] + e2[2] * x_hat[2];
        const e2_perp = [3]f64{
            e2[0] - x2 * x_hat[0],
            e2[1] - x2 * x_hat[1],
            e2[2] - x2 * x_hat[2],
        };
        const raw_y2 = @sqrt(e2_perp[0] * e2_perp[0] + e2_perp[1] * e2_perp[1] + e2_perp[2] * e2_perp[2]);
        const y2 = @max(raw_y2, min_len);

        return .{
            .area = 0.5 * raw_x1 * y2,
            .a = 1.0 / raw_x1,
            .b = -x2 / (raw_x1 * y2),
            .c = 1.0 / y2,
        };
    }

    pub inline fn jacobian(rf: TriRestFrame, uv0: [2]f64, uv1: [2]f64, uv2: [2]f64) [4]f64 {
        const d1x = uv1[0] - uv0[0];
        const d2x = uv2[0] - uv0[0];
        const d1y = uv1[1] - uv0[1];
        const d2y = uv2[1] - uv0[1];
        return .{
            rf.a * d1x,
            rf.b * d1x + rf.c * d2x,
            rf.a * d1y,
            rf.b * d1y + rf.c * d2y,
        };
    }
};

/// Compact local representation of an extrinsic SurfaceMesh patch for UV parameterization.
pub const PatchMesh = struct {
    nb_vertices: u32,
    origin_local: u32,
    ref_neighbor_local: ?u32,
    tris: [][3]u32,
    rest_frames: []TriRestFrame,
    total_area: f64,
    boundary_loop: []u32,
    boundary_edge_lengths: []f64,
    is_disk: bool,
    positions_3d: [][3]f64,

    pub fn deinit(pm: *PatchMesh, allocator: std.mem.Allocator) void {
        allocator.free(pm.tris);
        allocator.free(pm.rest_frames);
        allocator.free(pm.boundary_loop);
        allocator.free(pm.boundary_edge_lengths);
        allocator.free(pm.positions_3d);
        pm.* = undefined;
    }

    /// Build a compact local PatchMesh from a list of extrinsic SurfaceMesh faces and validate disk topology.
    /// `local_to_global_v` is cleared and filled with the global SurfaceMesh.Vertex for each local index `0..nb_vertices`.
    /// `global_to_local` is a caller-reusable scratch map cleared internally.
    pub fn initFromExtrinsicFaces(
        allocator: std.mem.Allocator,
        sm: *const SurfaceMesh,
        vertex_position: SurfaceMesh.VertexData(Vec3f),
        patch_faces: []const SurfaceMesh.Face,
        origin_v: SurfaceMesh.Vertex,
        local_to_global_v: *std.ArrayList(SurfaceMesh.Vertex),
        global_to_local: *std.AutoHashMapUnmanaged(u32, u32),
    ) !PatchMesh {
        local_to_global_v.clearRetainingCapacity();
        global_to_local.clearRetainingCapacity();

        const tris = try allocator.alloc([3]u32, patch_faces.len);
        errdefer allocator.free(tris);

        const getOrAddLocal = struct {
            fn call(
                alloc: std.mem.Allocator,
                l2g: *std.ArrayList(SurfaceMesh.Vertex),
                g2l: *std.AutoHashMapUnmanaged(u32, u32),
                v: SurfaceMesh.Vertex,
            ) !u32 {
                const gop = try g2l.getOrPut(alloc, v.index);
                if (!gop.found_existing) {
                    const local_idx: u32 = @intCast(l2g.items.len);
                    try l2g.append(alloc, v);
                    gop.value_ptr.* = local_idx;
                }
                return gop.value_ptr.*;
            }
        }.call;

        const origin_local = try getOrAddLocal(allocator, local_to_global_v, global_to_local, origin_v);

        for (patch_faces, 0..) |f, ti| {
            const d0 = sm.dart(f);
            const d1 = sm.phi1(d0);
            const d2 = sm.phi_1(d0);
            tris[ti] = .{
                try getOrAddLocal(allocator, local_to_global_v, global_to_local, sm.vertex(d0)),
                try getOrAddLocal(allocator, local_to_global_v, global_to_local, sm.vertex(d1)),
                try getOrAddLocal(allocator, local_to_global_v, global_to_local, sm.vertex(d2)),
            };
        }

        const ref_neighbor_v = sm.vertex(sm.phi1(sm.dart(origin_v)));
        const ref_neighbor_local = global_to_local.get(ref_neighbor_v.index);

        const nb_vertices: u32 = @intCast(local_to_global_v.items.len);
        const positions_3d = try allocator.alloc([3]f64, nb_vertices);
        errdefer allocator.free(positions_3d);
        for (local_to_global_v.items, 0..) |gv, li| {
            const p = vertex_position.value(gv);
            positions_3d[li] = .{ @floatCast(p[0]), @floatCast(p[1]), @floatCast(p[2]) };
        }

        const rest_frames = try allocator.alloc(TriRestFrame, tris.len);
        errdefer allocator.free(rest_frames);
        var total_area: f64 = 0.0;
        for (tris, 0..) |tri, ti| {
            const rf = TriRestFrame.fromPositions3d(
                positions_3d[tri[0]],
                positions_3d[tri[1]],
                positions_3d[tri[2]],
            );
            rest_frames[ti] = rf;
            total_area += rf.area;
        }

        const bdry = try extractDiskBoundary(allocator, nb_vertices, tris, positions_3d);
        errdefer {
            allocator.free(bdry.boundary_loop);
            allocator.free(bdry.boundary_edge_lengths);
        }

        return .{
            .nb_vertices = nb_vertices,
            .origin_local = origin_local,
            .ref_neighbor_local = ref_neighbor_local,
            .tris = tris,
            .rest_frames = rest_frames,
            .total_area = total_area,
            .boundary_loop = bdry.boundary_loop,
            .boundary_edge_lengths = bdry.boundary_edge_lengths,
            .is_disk = bdry.is_disk,
            .positions_3d = positions_3d,
        };
    }

    /// Build a standalone PatchMesh from raw local vertex positions and triangles (primarily for unit tests).
    pub fn initRaw(
        allocator: std.mem.Allocator,
        positions_3d_in: []const [3]f64,
        tris_in: []const [3]u32,
        origin_local: u32,
        ref_neighbor_local: ?u32,
    ) !PatchMesh {
        const nb_vertices: u32 = @intCast(positions_3d_in.len);
        const positions_3d = try allocator.dupe([3]f64, positions_3d_in);
        errdefer allocator.free(positions_3d);
        const tris = try allocator.dupe([3]u32, tris_in);
        errdefer allocator.free(tris);

        const rest_frames = try allocator.alloc(TriRestFrame, tris.len);
        errdefer allocator.free(rest_frames);
        var total_area: f64 = 0.0;
        for (tris, 0..) |tri, ti| {
            const rf = TriRestFrame.fromPositions3d(
                positions_3d[tri[0]],
                positions_3d[tri[1]],
                positions_3d[tri[2]],
            );
            rest_frames[ti] = rf;
            total_area += rf.area;
        }

        const bdry = try extractDiskBoundary(allocator, nb_vertices, tris, positions_3d);
        errdefer {
            allocator.free(bdry.boundary_loop);
            allocator.free(bdry.boundary_edge_lengths);
        }

        return .{
            .nb_vertices = nb_vertices,
            .origin_local = origin_local,
            .ref_neighbor_local = ref_neighbor_local,
            .tris = tris,
            .rest_frames = rest_frames,
            .total_area = total_area,
            .boundary_loop = bdry.boundary_loop,
            .boundary_edge_lengths = bdry.boundary_edge_lengths,
            .is_disk = bdry.is_disk,
            .positions_3d = positions_3d,
        };
    }
};

const BoundaryExtractionResult = struct {
    boundary_loop: []u32,
    boundary_edge_lengths: []f64,
    is_disk: bool,
};

inline fn halfedgeKey(u: u32, v: u32) u64 {
    return (@as(u64, u) << 32) | @as(u64, v);
}

fn extractDiskBoundary(
    allocator: std.mem.Allocator,
    nb_vertices: u32,
    tris: []const [3]u32,
    positions_3d: []const [3]f64,
) !BoundaryExtractionResult {
    const empty_res = BoundaryExtractionResult{
        .boundary_loop = try allocator.alloc(u32, 0),
        .boundary_edge_lengths = try allocator.alloc(f64, 0),
        .is_disk = false,
    };

    if (nb_vertices < 3 or tris.len == 0) {
        return empty_res;
    }

    var halfedge_set: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer halfedge_set.deinit(allocator);
    try halfedge_set.ensureTotalCapacity(allocator, @intCast(tris.len * 3));

    // Duplicate directed halfedges indicate non-manifold edge orientation in the patch.
    var manifold_halfedges = true;
    for (tris) |tri| {
        const pairs = [3][2]u32{
            .{ tri[0], tri[1] },
            .{ tri[1], tri[2] },
            .{ tri[2], tri[0] },
        };
        for (pairs) |p| {
            const gop = halfedge_set.getOrPutAssumeCapacity(halfedgeKey(p[0], p[1]));
            if (gop.found_existing) {
                manifold_halfedges = false;
            }
        }
    }
    if (!manifold_halfedges) {
        return empty_res;
    }

    const out_next = try allocator.alloc(u32, nb_vertices);
    defer allocator.free(out_next);
    @memset(out_next, invalid_index);
    const out_deg = try allocator.alloc(u32, nb_vertices);
    defer allocator.free(out_deg);
    @memset(out_deg, 0);
    const in_deg = try allocator.alloc(u32, nb_vertices);
    defer allocator.free(in_deg);
    @memset(in_deg, 0);

    var interior_halfedges: u64 = 0;
    var boundary_halfedges: u64 = 0;
    var first_boundary_u: u32 = invalid_index;

    var he_it = halfedge_set.keyIterator();
    while (he_it.next()) |key_ptr| {
        const key = key_ptr.*;
        const u: u32 = @intCast(key >> 32);
        const v: u32 = @intCast(key & 0xFFFFFFFF);
        if (halfedge_set.contains(halfedgeKey(v, u))) {
            interior_halfedges += 1;
        } else {
            boundary_halfedges += 1;
            if (first_boundary_u == invalid_index) first_boundary_u = u;
            out_next[u] = v;
            out_deg[u] += 1;
            in_deg[v] += 1;
        }
    }

    if (boundary_halfedges < 3 or first_boundary_u == invalid_index) {
        return empty_res;
    }

    // Check Euler characteristic chi = V - E + F == 1.
    assert(interior_halfedges % 2 == 0);
    const nb_edges: i64 = @intCast(interior_halfedges / 2 + boundary_halfedges);
    const chi: i64 = @as(i64, nb_vertices) - nb_edges + @as(i64, @intCast(tris.len));
    if (chi != 1) {
        return empty_res;
    }

    // Check manifold boundary: every boundary vertex must have out_deg == 1 and in_deg == 1 (no pinch vertices).
    for (0..nb_vertices) |vi| {
        if (out_deg[vi] != in_deg[vi] or out_deg[vi] > 1) {
            return empty_res;
        }
    }

    // Trace the single boundary cycle in CCW order.
    const loop_len: usize = @intCast(boundary_halfedges);
    var loop: std.ArrayList(u32) = try .initCapacity(allocator, loop_len);
    errdefer loop.deinit(allocator);

    var cur = first_boundary_u;
    for (0..loop_len) |_| {
        if (cur == invalid_index) break;
        loop.appendAssumeCapacity(cur);
        cur = out_next[cur];
    }

    if (loop.items.len != loop_len or cur != first_boundary_u) {
        loop.deinit(allocator);
        return empty_res;
    }

    const boundary_loop = try loop.toOwnedSlice(allocator);
    errdefer allocator.free(boundary_loop);
    const boundary_edge_lengths = try allocator.alloc(f64, loop_len);
    for (0..loop_len) |k| {
        const a = positions_3d[boundary_loop[k]];
        const b = positions_3d[boundary_loop[(k + 1) % loop_len]];
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        const dz = b[2] - a[2];
        boundary_edge_lengths[k] = @sqrt(dx * dx + dy * dy + dz * dz);
    }

    allocator.free(empty_res.boundary_loop);
    allocator.free(empty_res.boundary_edge_lengths);

    return .{
        .boundary_loop = boundary_loop,
        .boundary_edge_lengths = boundary_edge_lengths,
        .is_disk = true,
    };
}

/// Check that every patch triangle has finite UV coordinates and positive signed area above `min_area_ratio * 2 * A_t`.
pub fn isMapLocallyInjective(patch: *const PatchMesh, uv: []const [2]f64, min_area_ratio: f64) bool {
    for (patch.tris, patch.rest_frames) |tri, rf| {
        const a = uv[tri[0]];
        const b = uv[tri[1]];
        const c = uv[tri[2]];
        if (!std.math.isFinite(a[0]) or !std.math.isFinite(a[1]) or
            !std.math.isFinite(b[0]) or !std.math.isFinite(b[1]) or
            !std.math.isFinite(c[0]) or !std.math.isFinite(c[1]))
        {
            return false;
        }
        const det = (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
        if (det <= min_area_ratio * (2.0 * rf.area)) {
            return false;
        }
    }
    return true;
}

inline fn orient2dF64(a: [2]f64, b: [2]f64, c: [2]f64) f64 {
    return (b[0] - a[0]) * (c[1] - a[1]) - (b[1] - a[1]) * (c[0] - a[0]);
}

inline fn onSegmentBoundingBox(a: [2]f64, b: [2]f64, p: [2]f64) bool {
    const min_x = @min(a[0], b[0]);
    const max_x = @max(a[0], b[0]);
    const min_y = @min(a[1], b[1]);
    const max_y = @max(a[1], b[1]);
    return p[0] >= min_x and p[0] <= max_x and p[1] >= min_y and p[1] <= max_y;
}

fn segmentsIntersect2d(a: [2]f64, b: [2]f64, c: [2]f64, d: [2]f64) bool {
    // Quick AABB rejection
    if (@max(a[0], b[0]) < @min(c[0], d[0]) or @max(c[0], d[0]) < @min(a[0], b[0]) or
        @max(a[1], b[1]) < @min(c[1], d[1]) or @max(c[1], d[1]) < @min(a[1], b[1]))
    {
        return false;
    }

    const o1 = orient2dF64(a, b, c);
    const o2 = orient2dF64(a, b, d);
    const o3 = orient2dF64(c, d, a);
    const o4 = orient2dF64(c, d, b);

    if (((o1 > 0.0 and o2 < 0.0) or (o1 < 0.0 and o2 > 0.0)) and
        ((o3 > 0.0 and o4 < 0.0) or (o3 < 0.0 and o4 > 0.0)))
    {
        return true;
    }

    const eps: f64 = 1e-18;
    if (@abs(o1) <= eps and onSegmentBoundingBox(a, b, c)) return true;
    if (@abs(o2) <= eps and onSegmentBoundingBox(a, b, d)) return true;
    if (@abs(o3) <= eps and onSegmentBoundingBox(c, d, a)) return true;
    if (@abs(o4) <= eps and onSegmentBoundingBox(c, d, b)) return true;

    return false;
}

/// Check that the ordered boundary loop in UV space is a simple CCW polygon (no self-intersections, turning angle = +2*pi).
pub fn isBoundarySimple(patch: *const PatchMesh, uv: []const [2]f64) bool {
    const m = patch.boundary_loop.len;
    if (m < 3) return false;

    for (0..m) |k| {
        const a = uv[patch.boundary_loop[k]];
        const b = uv[patch.boundary_loop[(k + 1) % m]];
        if (!std.math.isFinite(a[0]) or !std.math.isFinite(a[1]) or
            !std.math.isFinite(b[0]) or !std.math.isFinite(b[1]))
        {
            return false;
        }
        const dx = b[0] - a[0];
        const dy = b[1] - a[1];
        if (dx * dx + dy * dy <= 1e-24) {
            return false;
        }
    }

    // Check all non-adjacent boundary segment pairs for intersection.
    for (0..m) |p| {
        const a = uv[patch.boundary_loop[p]];
        const b = uv[patch.boundary_loop[(p + 1) % m]];
        var q = p + 2;
        while (q < m) : (q += 1) {
            if (p == 0 and q == m - 1) continue; // adjacent across wrap-around
            const c = uv[patch.boundary_loop[q]];
            const d = uv[patch.boundary_loop[(q + 1) % m]];
            if (segmentsIntersect2d(a, b, c, d)) {
                return false;
            }
        }
    }

    // Verify CCW winding (+2*pi total exterior turning angle).
    var turning_angle: f64 = 0.0;
    for (0..m) |k| {
        const p0 = uv[patch.boundary_loop[k]];
        const p1 = uv[patch.boundary_loop[(k + 1) % m]];
        const p2 = uv[patch.boundary_loop[(k + 2) % m]];
        const e1x = p1[0] - p0[0];
        const e1y = p1[1] - p0[1];
        const e2x = p2[0] - p1[0];
        const e2y = p2[1] - p1[1];
        const cross = e1x * e2y - e1y * e2x;
        const dot = e1x * e2x + e1y * e2y;
        turning_angle += std.math.atan2(cross, dot);
    }

    return turning_angle > std.math.pi and turning_angle < 3.0 * std.math.pi;
}

/// Check global bijectivity for a topological disk patch: disk topology + all positive triangles + simple CCW boundary.
pub fn isMapGloballyBijective(patch: *const PatchMesh, uv: []const [2]f64, min_area_ratio: f64) bool {
    return patch.is_disk and isMapLocallyInjective(patch, uv, min_area_ratio) and isBoundarySimple(patch, uv);
}

/// Compute a guaranteed-bijective Tutte embedding on an area-matched circle using strictly positive symmetric edge weights.
pub fn computeTutteInitialization(
    allocator: std.mem.Allocator,
    patch: *const PatchMesh,
    uv: [][2]f64,
) !void {
    assert(patch.is_disk);
    assert(uv.len == patch.nb_vertices);

    const m = patch.boundary_loop.len;
    var total_perim: f64 = 0.0;
    for (patch.boundary_edge_lengths) |l| {
        total_perim += l;
    }

    const radius = @max(@sqrt(patch.total_area / std.math.pi), 1e-6);

    const is_boundary = try allocator.alloc(bool, patch.nb_vertices);
    defer allocator.free(is_boundary);
    @memset(is_boundary, false);

    var cum_len: f64 = 0.0;
    for (0..m) |k| {
        const bv = patch.boundary_loop[k];
        is_boundary[bv] = true;
        const theta = if (total_perim > 1e-12)
            std.math.tau * (cum_len / total_perim)
        else
            std.math.tau * (@as(f64, @floatFromInt(k)) / @as(f64, @floatFromInt(m)));
        uv[bv] = .{ radius * @cos(theta), radius * @sin(theta) };
        cum_len += patch.boundary_edge_lengths[k];
    }

    const interior_idx = try allocator.alloc(u32, patch.nb_vertices);
    defer allocator.free(interior_idx);
    var nb_interior: u32 = 0;
    for (0..patch.nb_vertices) |vi| {
        if (is_boundary[vi]) {
            interior_idx[vi] = invalid_index;
        } else {
            interior_idx[vi] = nb_interior;
            nb_interior += 1;
        }
    }

    if (nb_interior == 0) return;

    // Collect unique undirected edges from triangles so edge weights are counted once per edge.
    var edge_set: std.AutoHashMapUnmanaged(u64, void) = .empty;
    defer edge_set.deinit(allocator);
    try edge_set.ensureTotalCapacity(allocator, @intCast(patch.tris.len * 3));
    for (patch.tris) |tri| {
        const pairs = [3][2]u32{
            .{ tri[0], tri[1] },
            .{ tri[1], tri[2] },
            .{ tri[2], tri[0] },
        };
        for (pairs) |p| {
            const a = @min(p[0], p[1]);
            const b = @max(p[0], p[1]);
            edge_set.putAssumeCapacity(halfedgeKey(a, b), {});
        }
    }

    try solveTutteWithWeights(allocator, patch, &edge_set, interior_idx, nb_interior, uv, false);
    if (!isMapLocallyInjective(patch, uv, 0.0)) {
        // Fallback to uniform weights if extreme edge length ratios caused numerical underflow.
        try solveTutteWithWeights(allocator, patch, &edge_set, interior_idx, nb_interior, uv, true);
    }
}

fn solveTutteWithWeights(
    allocator: std.mem.Allocator,
    patch: *const PatchMesh,
    edge_set: *const std.AutoHashMapUnmanaged(u64, void),
    interior_idx: []const u32,
    nb_interior: u32,
    uv: [][2]f64,
    uniform_weights: bool,
) !void {
    var triplets: std.ArrayList(SparseMatrix.Triplet) = try .initCapacity(allocator, edge_set.count() * 4);
    defer triplets.deinit(allocator);

    var rhs: eigen.DenseMatrix = try .init(allocator, @intCast(nb_interior), 2);
    defer rhs.deinit(allocator);
    var sol: eigen.DenseMatrix = try .init(allocator, @intCast(nb_interior), 2);
    defer sol.deinit(allocator);

    var it = edge_set.keyIterator();
    while (it.next()) |key_ptr| {
        const key = key_ptr.*;
        const u: u32 = @intCast(key >> 32);
        const v: u32 = @intCast(key & 0xFFFFFFFF);
        const w: f64 = if (uniform_weights) 1.0 else blk: {
            const pu = patch.positions_3d[u];
            const pv = patch.positions_3d[v];
            const dx = pv[0] - pu[0];
            const dy = pv[1] - pu[1];
            const dz = pv[2] - pu[2];
            break :blk 1.0 / @max(@sqrt(dx * dx + dy * dy + dz * dz), 1e-12);
        };

        const iu = interior_idx[u];
        const iv = interior_idx[v];

        if (iu != invalid_index) {
            triplets.appendAssumeCapacity(.{ .row = @intCast(iu), .col = @intCast(iu), .value = w });
            if (iv != invalid_index) {
                triplets.appendAssumeCapacity(.{ .row = @intCast(iu), .col = @intCast(iv), .value = -w });
            } else {
                rhs.atPtr(@intCast(iu), 0).* += w * uv[v][0];
                rhs.atPtr(@intCast(iu), 1).* += w * uv[v][1];
            }
        }
        if (iv != invalid_index) {
            triplets.appendAssumeCapacity(.{ .row = @intCast(iv), .col = @intCast(iv), .value = w });
            if (iu != invalid_index) {
                triplets.appendAssumeCapacity(.{ .row = @intCast(iv), .col = @intCast(iu), .value = -w });
            } else {
                rhs.atPtr(@intCast(iv), 0).* += w * uv[u][0];
                rhs.atPtr(@intCast(iv), 1).* += w * uv[u][1];
            }
        }
    }

    var L: SparseMatrix = .initFromTriplets(@intCast(nb_interior), @intCast(nb_interior), triplets.items);
    defer L.deinit();
    var fac: FactorizedSparseMatrix = .init(L, @intCast(nb_interior));
    defer fac.deinit();
    fac.solveMultipleRHS(&rhs, &sol);

    for (0..patch.nb_vertices) |vi| {
        const idx = interior_idx[vi];
        if (idx != invalid_index) {
            uv[vi] = .{ sol.at(@intCast(idx), 0), sol.at(@intCast(idx), 1) };
        }
    }
}

pub const SignedSVD2x2Result = struct {
    sigma1: f64,
    sigma2: f64,
    /// Rows of closest rotation R = U * V^T
    r0: [2]f64,
    r1: [2]f64,
    /// Symmetric 2x2 matrix W^2 = V * diag(w1^2, w2^2) * V^T
    w2_00: f64,
    w2_01: f64,
    w2_11: f64,
};

/// Closed-form 2x2 signed SVD and SLIM right-multiplied Symmetric Dirichlet weights.
/// Input `j = [j00, j01, j10, j11]` in row-major order.
pub fn signedSVD2x2(j: [4]f64) SignedSVD2x2Result {
    const j00 = j[0];
    const j01 = j[1];
    const j10 = j[2];
    const j11 = j[3];

    const E = 0.5 * (j00 + j11);
    const F = 0.5 * (j00 - j11);
    const G = 0.5 * (j10 + j01);
    const H = 0.5 * (j10 - j01);

    const Q = @sqrt(E * E + H * H);
    const R = @sqrt(F * F + G * G);

    const sigma1 = Q + R;
    const sigma2 = @max(Q - R, 1e-8);

    const a1 = std.math.atan2(G, F);
    const a2 = std.math.atan2(H, E);

    const c_r, const s_r = if (Q > 1e-15)
        .{ E / Q, H / Q }
    else
        .{ 1.0, 0.0 };
    const r0 = [2]f64{ c_r, -s_r };
    const r1 = [2]f64{ s_r, c_r };

    const beta = 0.5 * (a1 - a2);
    const ct = @cos(beta);
    const st = @sin(beta);

    const s1_c = @max(sigma1, 1e-6);
    const inv1 = 1.0 / s1_c;
    const w1_sq = 1.0 + inv1 + inv1 * inv1 + inv1 * inv1 * inv1;

    const s2_c = @max(sigma2, 1e-6);
    const inv2 = 1.0 / s2_c;
    const w2_sq = 1.0 + inv2 + inv2 * inv2 + inv2 * inv2 * inv2;

    return .{
        .sigma1 = sigma1,
        .sigma2 = sigma2,
        .r0 = r0,
        .r1 = r1,
        .w2_00 = w1_sq * ct * ct + w2_sq * st * st,
        .w2_01 = (w1_sq - w2_sq) * ct * st,
        .w2_11 = w1_sq * st * st + w2_sq * ct * ct,
    };
}

/// Compute center-biased triangle weights `out_weights[t] = A_t * (w_min + (1 - w_min) * t_f^p)`
/// from per-vertex distances to the center (`d_center`) and patch boundary (`d_boundary`).
/// Falls back to radial decay `1 - d_center / max_d_center` when `d_boundary` is absent or zero at `origin_local`.
/// Returns the sum of all triangle weights.
pub fn computeTriangleWeights(
    patch: *const PatchMesh,
    d_center: ?[]const f64,
    d_boundary: ?[]const f64,
    config: SlimConfig,
    out_weights: []f64,
) f64 {
    assert(out_weights.len == patch.tris.len);

    const w_min = std.math.clamp(config.boundary_weight_min, 1e-4, 1.0);
    const p = @max(config.weight_falloff_exponent, 1e-3);

    if (w_min >= 1.0 - 1e-12 or d_center == null) {
        for (patch.rest_frames, 0..) |rf, ti| {
            out_weights[ti] = rf.area;
        }
        return patch.total_area;
    }

    const dc = d_center.?;
    assert(dc.len == patch.nb_vertices);
    if (d_boundary) |db| {
        assert(db.len == patch.nb_vertices);
    }

    const use_ratio = if (d_boundary) |db| db[patch.origin_local] > 1e-12 else false;
    var max_ds: f64 = 0.0;
    if (!use_ratio) {
        for (dc) |d| {
            if (d > max_ds) max_ds = d;
        }
    }

    var total_weight: f64 = 0.0;
    for (patch.tris, patch.rest_frames, 0..) |tri, rf, ti| {
        var t_sum: f64 = 0.0;
        inline for (tri) |vi| {
            const t_v: f64 = if (use_ratio) blk: {
                const ds = dc[vi];
                const db = d_boundary.?[vi];
                const denom = db + ds;
                break :blk if (denom > 1e-12) std.math.clamp(db / denom, 0.0, 1.0) else 0.0;
            } else blk: {
                break :blk if (max_ds > 1e-12) std.math.clamp(1.0 - dc[vi] / max_ds, 0.0, 1.0) else 1.0;
            };
            t_sum += t_v;
        }
        const t_f = t_sum / 3.0;
        const bias = w_min + (1.0 - w_min) * std.math.pow(f64, t_f, p);
        const w = rf.area * bias;
        out_weights[ti] = w;
        total_weight += w;
    }

    return total_weight;
}

/// Evaluate total weighted Symmetric Dirichlet energy:
/// sum_t w_t * (||J_t||_F^2 + ||J_t^{-1}||_F^2), where `w_t = tri_weights[t]` (or `rf.area` if null).
/// Returns +inf if any triangle is inverted or degenerate (det <= 0).
pub fn symmetricDirichletEnergyWeighted(
    patch: *const PatchMesh,
    uv: []const [2]f64,
    tri_weights: ?[]const f64,
) f64 {
    if (tri_weights) |tw| assert(tw.len == patch.tris.len);
    var total: f64 = 0.0;
    for (patch.tris, patch.rest_frames, 0..) |tri, rf, ti| {
        const j = rf.jacobian(uv[tri[0]], uv[tri[1]], uv[tri[2]]);
        const det = j[0] * j[3] - j[1] * j[2];
        if (!(det > 0.0) or !std.math.isFinite(det)) {
            return std.math.inf(f64);
        }
        const frob_sq = j[0] * j[0] + j[1] * j[1] + j[2] * j[2] + j[3] * j[3];
        if (!std.math.isFinite(frob_sq)) {
            return std.math.inf(f64);
        }
        const w_t = if (tri_weights) |tw| tw[ti] else rf.area;
        total += w_t * frob_sq * (1.0 + 1.0 / (det * det));
    }
    return total;
}

/// Evaluate total area-weighted Symmetric Dirichlet energy:
/// sum_t A_t * (||J_t||_F^2 + ||J_t^{-1}||_F^2).
/// Returns +inf if any triangle is inverted or degenerate (det <= 0).
pub fn symmetricDirichletEnergy(patch: *const PatchMesh, uv: []const [2]f64) f64 {
    return symmetricDirichletEnergyWeighted(patch, uv, null);
}

/// Minimize Symmetric Dirichlet energy using SLIM with exact quadratic flip-preventing line search.
/// When `pin_boundary` is false, only `patch.origin_local` is pinned (free boundary).
/// When `pin_boundary` is true, all boundary vertices are pinned.
/// Optional `tri_weights` overrides per-triangle area weights (must have length `patch.tris.len`).
pub fn solveSLIM(
    allocator: std.mem.Allocator,
    patch: *const PatchMesh,
    uv: [][2]f64,
    pin_boundary: bool,
    tri_weights: ?[]const f64,
    config: SlimConfig,
) !u32 {
    assert(uv.len == patch.nb_vertices);
    if (tri_weights) |tw| assert(tw.len == patch.tris.len);
    if (patch.nb_vertices <= 1 or patch.tris.len == 0) return 0;

    const free_idx = try allocator.alloc(u32, patch.nb_vertices);
    defer allocator.free(free_idx);
    @memset(free_idx, 0);

    if (pin_boundary) {
        for (patch.boundary_loop) |bv| {
            free_idx[bv] = invalid_index;
        }
    } else {
        free_idx[patch.origin_local] = invalid_index;
    }

    var nb_free: u32 = 0;
    for (free_idx) |*slot| {
        if (slot.* != invalid_index) {
            slot.* = nb_free;
            nb_free += 1;
        }
    }
    if (nb_free == 0) return 0;

    const total_weight: f64 = if (tri_weights) |tw| blk: {
        var sum: f64 = 0.0;
        for (tw) |w| sum += w;
        break :blk sum;
    } else patch.total_area;

    var cur_energy = symmetricDirichletEnergyWeighted(patch, uv, tri_weights);
    if (!std.math.isFinite(cur_energy)) return 0;
    const ideal_energy = 4.0 * total_weight;
    if (ideal_energy > 0.0 and (cur_energy / ideal_energy - 1.0) < config.isometric_tol) {
        return 0;
    }

    var triplets: std.ArrayList(SparseMatrix.Triplet) = try .initCapacity(allocator, patch.tris.len * 9);
    defer triplets.deinit(allocator);

    var rhs: eigen.DenseMatrix = try .init(allocator, @intCast(nb_free), 2);
    defer rhs.deinit(allocator);
    var sol: eigen.DenseMatrix = try .init(allocator, @intCast(nb_free), 2);
    defer sol.deinit(allocator);

    const cand_uv = try allocator.alloc([2]f64, patch.nb_vertices);
    defer allocator.free(cand_uv);
    const du = try allocator.alloc([2]f64, patch.nb_vertices);
    defer allocator.free(du);

    var completed_iters: u32 = 0;
    for (0..config.max_iterations) |_| {
        triplets.clearRetainingCapacity();
        @memset(rhs.data, 0.0);

        for (patch.tris, patch.rest_frames, 0..) |tri, rf, ti| {
            const w_t = if (tri_weights) |tw| tw[ti] else rf.area;
            const j = rf.jacobian(uv[tri[0]], uv[tri[1]], uv[tri[2]]);
            const svd = signedSVD2x2(j);

            const b0 = [3]f64{ -rf.a, rf.a, 0.0 };
            const b1 = [3]f64{ -(rf.b + rf.c), rf.b, rf.c };

            // M = W^2 * B_t (2x3)
            const m0 = [3]f64{
                svd.w2_00 * b0[0] + svd.w2_01 * b1[0],
                svd.w2_00 * b0[1] + svd.w2_01 * b1[1],
                svd.w2_00 * b0[2] + svd.w2_01 * b1[2],
            };
            const m1 = [3]f64{
                svd.w2_01 * b0[0] + svd.w2_11 * b1[0],
                svd.w2_01 * b0[1] + svd.w2_11 * b1[1],
                svd.w2_01 * b0[2] + svd.w2_11 * b1[2],
            };

            // W^2 * r_0 and W^2 * r_1
            const wr0 = [2]f64{
                svd.w2_00 * svd.r0[0] + svd.w2_01 * svd.r0[1],
                svd.w2_01 * svd.r0[0] + svd.w2_11 * svd.r0[1],
            };
            const wr1 = [2]f64{
                svd.w2_00 * svd.r1[0] + svd.w2_01 * svd.r1[1],
                svd.w2_01 * svd.r1[0] + svd.w2_11 * svd.r1[1],
            };

            for (0..3) |ia| {
                const fa = free_idx[tri[ia]];
                if (fa == invalid_index) continue;

                const fx_ia = w_t * (b0[ia] * wr0[0] + b1[ia] * wr0[1]);
                const fy_ia = w_t * (b0[ia] * wr1[0] + b1[ia] * wr1[1]);
                rhs.atPtr(@intCast(fa), 0).* += fx_ia;
                rhs.atPtr(@intCast(fa), 1).* += fy_ia;

                for (0..3) |ib| {
                    const fb = free_idx[tri[ib]];
                    const k_ab = w_t * (b0[ia] * m0[ib] + b1[ia] * m1[ib]);
                    if (fb != invalid_index) {
                        triplets.appendAssumeCapacity(.{ .row = @intCast(fa), .col = @intCast(fb), .value = k_ab });
                    } else {
                        rhs.atPtr(@intCast(fa), 0).* -= k_ab * uv[tri[ib]][0];
                        rhs.atPtr(@intCast(fa), 1).* -= k_ab * uv[tri[ib]][1];
                    }
                }
            }
        }

        var H: SparseMatrix = .initFromTriplets(@intCast(nb_free), @intCast(nb_free), triplets.items);
        defer H.deinit();
        var fac: FactorizedSparseMatrix = .init(H, @intCast(nb_free));
        defer fac.deinit();
        fac.solveMultipleRHS(&rhs, &sol);

        for (0..patch.nb_vertices) |vi| {
            const fi = free_idx[vi];
            if (fi == invalid_index) {
                du[vi] = .{ 0.0, 0.0 };
            } else {
                const sx = sol.at(@intCast(fi), 0);
                const sy = sol.at(@intCast(fi), 1);
                if (!std.math.isFinite(sx) or !std.math.isFinite(sy)) {
                    return completed_iters;
                }
                du[vi] = .{ sx - uv[vi][0], sy - uv[vi][1] };
            }
        }

        // Compute largest flip-free step size alpha_max across all triangles.
        var alpha_max = std.math.inf(f64);
        for (patch.tris) |tri| {
            const p0 = uv[tri[0]];
            const p1 = uv[tri[1]];
            const p2 = uv[tri[2]];
            const d0 = du[tri[0]];
            const d1 = du[tri[1]];
            const d2 = du[tri[2]];

            const e1x = p1[0] - p0[0];
            const e1y = p1[1] - p0[1];
            const e2x = p2[0] - p0[0];
            const e2y = p2[1] - p0[1];
            const d1x = d1[0] - d0[0];
            const d1y = d1[1] - d0[1];
            const d2x = d2[0] - d0[0];
            const d2y = d2[1] - d0[1];

            const qa = d1x * d2y - d1y * d2x;
            const qb = (e1x * d2y - e1y * d2x) + (d1x * e2y - d1y * e2x);
            const qc = e1x * e2y - e1y * e2x;

            if (@abs(qa) < 1e-14) {
                if (qb < -1e-14) {
                    const root = -qc / qb;
                    if (root > 0.0) alpha_max = @min(alpha_max, root);
                }
            } else {
                const disc = qb * qb - 4.0 * qa * qc;
                if (disc >= 0.0) {
                    const sqrt_d = @sqrt(disc);
                    const r1 = (-qb - sqrt_d) / (2.0 * qa);
                    const r2 = (-qb + sqrt_d) / (2.0 * qa);
                    if (r1 > 0.0) alpha_max = @min(alpha_max, r1);
                    if (r2 > 0.0) alpha_max = @min(alpha_max, r2);
                }
            }
        }

        var alpha: f64 = if (std.math.isFinite(alpha_max)) @min(1.0, 0.8 * alpha_max) else 1.0;
        var accepted = false;
        while (alpha > 1e-12) {
            for (0..patch.nb_vertices) |vi| {
                cand_uv[vi] = .{
                    uv[vi][0] + alpha * du[vi][0],
                    uv[vi][1] + alpha * du[vi][1],
                };
            }
            const cand_energy = symmetricDirichletEnergyWeighted(patch, cand_uv, tri_weights);
            if (cand_energy < cur_energy) {
                @memcpy(uv, cand_uv);
                const rel_improve = (cur_energy - cand_energy) / cur_energy;
                cur_energy = cand_energy;
                completed_iters += 1;
                accepted = true;
                if (rel_improve < config.rel_energy_tol or
                    (ideal_energy > 0.0 and (cur_energy / ideal_energy - 1.0) < config.isometric_tol))
                {
                    return completed_iters;
                }
                break;
            }
            alpha *= 0.5;
        }
        if (!accepted) break;
    }

    return completed_iters;
}

/// Rigidly translate and rotate `uv` so `patch.origin_local` sits at (0, 0)
/// and `patch.ref_neighbor_local` (if present) points along +X.
pub fn alignCanonicalFrame(patch: *const PatchMesh, uv: [][2]f64) void {
    const origin_uv = uv[patch.origin_local];
    for (uv) |*p| {
        p[0] -= origin_uv[0];
        p[1] -= origin_uv[1];
    }

    if (patch.ref_neighbor_local) |ref_idx| {
        const dx = uv[ref_idx][0];
        const dy = uv[ref_idx][1];
        const len = @sqrt(dx * dx + dy * dy);
        if (len > 1e-12) {
            const c = dx / len;
            const s = -dy / len;
            for (uv) |*p| {
                const x = p[0];
                const y = p[1];
                p[0] = c * x - s * y;
                p[1] = s * x + c * y;
            }
        }
    }
}

/// Parameterize a patch in-place.
/// `uv_inout` initially holds the intrinsic log-map UVs and is used as a warm start if globally bijective.
/// Otherwise falls back to Tutte initialization followed by free-boundary SLIM (and fixed-boundary SLIM if needed).
/// When `d_center` is provided and `config.boundary_weight_min < 1.0`, SLIM triangle weights are biased
/// toward `patch.origin_local` using `d_center` and `d_boundary`.
pub fn parameterizePatch(
    allocator: std.mem.Allocator,
    patch: *const PatchMesh,
    uv_inout: [][2]f64,
    d_center: ?[]const f64,
    d_boundary: ?[]const f64,
    config: SlimConfig,
) !PatchSolveResult {
    assert(uv_inout.len == patch.nb_vertices);

    if (!patch.is_disk) {
        return .{ .status = .non_disk_fallback, .slim_iterations = 0 };
    }

    var tri_weights_owned: ?[]f64 = null;
    defer if (tri_weights_owned) |tw| allocator.free(tw);
    if (config.boundary_weight_min < 1.0 - 1e-12 and d_center != null) {
        const tw = try allocator.alloc(f64, patch.tris.len);
        _ = computeTriangleWeights(patch, d_center, d_boundary, config, tw);
        tri_weights_owned = tw;
    }

    const logmap_valid = isMapGloballyBijective(patch, uv_inout, config.min_area_ratio);
    var used_tutte = false;
    if (!logmap_valid) {
        try computeTutteInitialization(allocator, patch, uv_inout);
        used_tutte = true;
    }

    // Center at origin_local before pinning it in free-boundary SLIM.
    const origin_uv = uv_inout[patch.origin_local];
    for (uv_inout) |*p| {
        p[0] -= origin_uv[0];
        p[1] -= origin_uv[1];
    }

    const free_iters = try solveSLIM(allocator, patch, uv_inout, false, tri_weights_owned, config);

    if (!isBoundarySimple(patch, uv_inout)) {
        try computeTutteInitialization(allocator, patch, uv_inout);
        const fixed_iters = try solveSLIM(allocator, patch, uv_inout, true, tri_weights_owned, config);
        alignCanonicalFrame(patch, uv_inout);
        return .{
            .status = .tutte_fixed_boundary_slim,
            .slim_iterations = free_iters + fixed_iters,
        };
    }

    alignCanonicalFrame(patch, uv_inout);
    return .{
        .status = if (used_tutte) .tutte_free_slim else .slim_warm_start,
        .slim_iterations = free_iters,
    };
}

// ------------------------------------------------------------------------- //
// Unit Tests
// ------------------------------------------------------------------------- //

test "signedSVD2x2 reconstructs Jacobian and matches Symmetric Dirichlet gradient" {
    const j = [4]f64{ 1.35, -0.25, 0.42, 0.88 };
    const svd = signedSVD2x2(j);

    // Check ||J||_F^2 = sigma1^2 + sigma2^2 and det(J) = sigma1 * sigma2
    const frob_sq = j[0] * j[0] + j[1] * j[1] + j[2] * j[2] + j[3] * j[3];
    const det = j[0] * j[3] - j[1] * j[2];
    try std.testing.expectApproxEqAbs(frob_sq, svd.sigma1 * svd.sigma1 + svd.sigma2 * svd.sigma2, 1e-12);
    try std.testing.expectApproxEqAbs(det, svd.sigma1 * svd.sigma2, 1e-12);

    // Check R^T * R == I and det(R) == +1
    const r0 = svd.r0;
    const r1 = svd.r1;
    try std.testing.expectApproxEqAbs(r0[0] * r0[0] + r0[1] * r0[1], 1.0, 1e-12);
    try std.testing.expectApproxEqAbs(r1[0] * r1[0] + r1[1] * r1[1], 1.0, 1e-12);
    try std.testing.expectApproxEqAbs(r0[0] * r1[0] + r0[1] * r1[1], 0.0, 1e-12);
    try std.testing.expectApproxEqAbs(r0[0] * r1[1] - r0[1] * r1[0], 1.0, 1e-12);

    // Check SLIM gradient identity: 2 * (J - R) * W^2 == d(psi_SD)/dJ via central finite differences
    const diff_00 = j[0] - r0[0];
    const diff_01 = j[1] - r0[1];
    const diff_10 = j[2] - r1[0];
    const diff_11 = j[3] - r1[1];
    const grad_slim = [4]f64{
        2.0 * (diff_00 * svd.w2_00 + diff_01 * svd.w2_01),
        2.0 * (diff_00 * svd.w2_01 + diff_01 * svd.w2_11),
        2.0 * (diff_10 * svd.w2_00 + diff_11 * svd.w2_01),
        2.0 * (diff_10 * svd.w2_01 + diff_11 * svd.w2_11),
    };

    const evalSD = struct {
        fn call(m: [4]f64) f64 {
            const d = m[0] * m[3] - m[1] * m[2];
            const f2 = m[0] * m[0] + m[1] * m[1] + m[2] * m[2] + m[3] * m[3];
            return f2 * (1.0 + 1.0 / (d * d));
        }
    }.call;

    const h: f64 = 1e-7;
    for (0..4) |k| {
        var jp = j;
        var jm = j;
        jp[k] += h;
        jm[k] -= h;
        const fd = (evalSD(jp) - evalSD(jm)) / (2.0 * h);
        try std.testing.expectApproxEqAbs(fd, grad_slim[k], 1e-6);
    }
}

test "isBoundarySimple distinguishes simple CCW, bowtie, and CW boundaries" {
    const allocator = std.testing.allocator;
    // 4-triangle fan around origin 0 with boundary [1, 2, 3, 4]
    const pos = [_][3]f64{
        .{ 0.0, 0.0, 0.0 },
        .{ 1.0, 0.0, 0.0 },
        .{ 0.0, 1.0, 0.0 },
        .{ -1.0, 0.0, 0.0 },
        .{ 0.0, -1.0, 0.0 },
    };
    const tris = [_][3]u32{
        .{ 0, 1, 2 },
        .{ 0, 2, 3 },
        .{ 0, 3, 4 },
        .{ 0, 4, 1 },
    };
    var patch = try PatchMesh.initRaw(allocator, &pos, &tris, 0, 1);
    defer patch.deinit(allocator);
    try std.testing.expect(patch.is_disk);

    // Simple CCW square
    const uv_ccw = [_][2]f64{
        .{ 0.0, 0.0 },
        .{ 1.0, 0.0 },
        .{ 0.0, 1.0 },
        .{ -1.0, 0.0 },
        .{ 0.0, -1.0 },
    };
    try std.testing.expect(isBoundarySimple(&patch, &uv_ccw));

    // Self-intersecting bowtie boundary
    const uv_bowtie = [_][2]f64{
        .{ 0.0, 0.0 },
        .{ 1.0, -1.0 },
        .{ -1.0, 1.0 },
        .{ 1.0, 1.0 },
        .{ -1.0, -1.0 },
    };
    try std.testing.expect(!isBoundarySimple(&patch, &uv_bowtie));

    // CW square (wrong winding)
    const uv_cw = [_][2]f64{
        .{ 0.0, 0.0 },
        .{ 1.0, 0.0 },
        .{ 0.0, -1.0 },
        .{ -1.0, 0.0 },
        .{ 0.0, 1.0 },
    };
    try std.testing.expect(!isBoundarySimple(&patch, &uv_cw));
}

test "flat disk patch uses warm start with near-zero iterations and canonical alignment" {
    const allocator = std.testing.allocator;
    const pos = [_][3]f64{
        .{ 0.0, 0.0, 0.0 },
        .{ 1.0, 0.0, 0.0 },
        .{ 0.5, 0.8660254, 0.0 },
        .{ -0.5, 0.8660254, 0.0 },
        .{ -1.0, 0.0, 0.0 },
        .{ -0.5, -0.8660254, 0.0 },
        .{ 0.5, -0.8660254, 0.0 },
    };
    const tris = [_][3]u32{
        .{ 0, 1, 2 },
        .{ 0, 2, 3 },
        .{ 0, 3, 4 },
        .{ 0, 4, 5 },
        .{ 0, 5, 6 },
        .{ 0, 6, 1 },
    };
    var patch = try PatchMesh.initRaw(allocator, &pos, &tris, 0, 1);
    defer patch.deinit(allocator);

    // Rotated/translated valid log-map UVs
    const angle: f64 = 0.7;
    const ca = @cos(angle);
    const sa = @sin(angle);
    var uv: [7][2]f64 = undefined;
    for (pos, 0..) |p, i| {
        uv[i] = .{ ca * p[0] - sa * p[1] + 2.5, sa * p[0] + ca * p[1] - 1.3 };
    }

    const res = try parameterizePatch(allocator, &patch, &uv, null, null, .{});
    try std.testing.expectEqual(PatchStatus.slim_warm_start, res.status);
    try std.testing.expectEqual(@as(u32, 0), res.slim_iterations);
    try std.testing.expect(isMapGloballyBijective(&patch, &uv, 1e-8));
    try std.testing.expectApproxEqAbs(uv[0][0], 0.0, 1e-12);
    try std.testing.expectApproxEqAbs(uv[0][1], 0.0, 1e-12);
    try std.testing.expect(uv[1][0] > 0.0);
    try std.testing.expectApproxEqAbs(uv[1][1], 0.0, 1e-10);
}

test "steep bump patch with inverted log-map falls back to Tutte + free SLIM with 0 flips" {
    const allocator = std.testing.allocator;
    // 2-ring hex grid (19 vertices, 24 triangles) with a steep Gaussian bump at origin
    const grid_n = 2;
    var pos_list: std.ArrayList([3]f64) = .empty;
    defer pos_list.deinit(allocator);
    var coord_to_idx: std.AutoHashMapUnmanaged([2]i32, u32) = .empty;
    defer coord_to_idx.deinit(allocator);

    var r_idx: i32 = -grid_n;
    while (r_idx <= grid_n) : (r_idx += 1) {
        var q_idx: i32 = -grid_n;
        while (q_idx <= grid_n) : (q_idx += 1) {
            if (@abs(q_idx + r_idx) > grid_n) continue;
            const x = @as(f64, @floatFromInt(q_idx)) + 0.5 * @as(f64, @floatFromInt(r_idx));
            const y = (std.math.sqrt(3.0) * 0.5) * @as(f64, @floatFromInt(r_idx));
            const r2 = x * x + y * y;
            const z = 3.0 * @exp(-1.2 * r2);
            const idx: u32 = @intCast(pos_list.items.len);
            try pos_list.append(allocator, .{ x, y, z });
            try coord_to_idx.put(allocator, .{ q_idx, r_idx }, idx);
        }
    }

    var tri_list: std.ArrayList([3]u32) = .empty;
    defer tri_list.deinit(allocator);
    r_idx = -grid_n;
    while (r_idx <= grid_n) : (r_idx += 1) {
        var q_idx: i32 = -grid_n;
        while (q_idx <= grid_n) : (q_idx += 1) {
            const v00 = coord_to_idx.get(.{ q_idx, r_idx }) orelse continue;
            if (coord_to_idx.get(.{ q_idx + 1, r_idx })) |v10| {
                if (coord_to_idx.get(.{ q_idx, r_idx + 1 })) |v01| {
                    try tri_list.append(allocator, .{ v00, v10, v01 });
                }
            }
            if (coord_to_idx.get(.{ q_idx + 1, r_idx - 1 })) |v1m1| {
                if (coord_to_idx.get(.{ q_idx + 1, r_idx })) |v10| {
                    try tri_list.append(allocator, .{ v00, v1m1, v10 });
                }
            }
        }
    }

    const origin_local = coord_to_idx.get(.{ 0, 0 }).?;
    const ref_local = coord_to_idx.get(.{ 1, 0 }).?;
    var patch = try PatchMesh.initRaw(allocator, pos_list.items, tri_list.items, origin_local, ref_local);
    defer patch.deinit(allocator);
    try std.testing.expect(patch.is_disk);

    // Compute Tutte energy baseline first
    const uv_tutte = try allocator.alloc([2]f64, patch.nb_vertices);
    defer allocator.free(uv_tutte);
    try computeTutteInitialization(allocator, &patch, uv_tutte);
    try std.testing.expect(isMapGloballyBijective(&patch, uv_tutte, 1e-8));
    const tutte_energy = symmetricDirichletEnergy(&patch, uv_tutte);

    // Feed intentionally inverted "bad log-map" UVs into parameterizePatch
    const uv = try allocator.alloc([2]f64, patch.nb_vertices);
    defer allocator.free(uv);
    for (pos_list.items, 0..) |p, i| {
        uv[i] = .{ -p[0], p[1] }; // flipped orientation
    }

    const res = try parameterizePatch(allocator, &patch, uv, null, null, .{});
    try std.testing.expectEqual(PatchStatus.tutte_free_slim, res.status);
    try std.testing.expect(res.slim_iterations > 0);
    try std.testing.expect(isMapGloballyBijective(&patch, uv, 1e-8));
    const slim_energy = symmetricDirichletEnergy(&patch, uv);
    try std.testing.expect(slim_energy < tutte_energy);
    try std.testing.expectApproxEqAbs(uv[origin_local][0], 0.0, 1e-12);
    try std.testing.expectApproxEqAbs(uv[origin_local][1], 0.0, 1e-12);
    try std.testing.expect(uv[ref_local][0] > 0.0);
    try std.testing.expectApproxEqAbs(uv[ref_local][1], 0.0, 1e-10);
}

test "fixed-boundary SLIM preserves bijectivity and reduces Symmetric Dirichlet energy" {
    const allocator = std.testing.allocator;
    const pos = [_][3]f64{
        .{ 0.0, 0.0, 2.2 }, // steep spike at interior vertex
        .{ 1.0, 0.0, 0.0 },
        .{ 0.0, 1.0, -0.6 },
        .{ -1.0, 0.0, 0.0 },
        .{ 0.0, -1.0, -0.6 },
    };
    const tris = [_][3]u32{
        .{ 0, 1, 2 },
        .{ 0, 2, 3 },
        .{ 0, 3, 4 },
        .{ 0, 4, 1 },
    };
    var patch = try PatchMesh.initRaw(allocator, &pos, &tris, 0, 1);
    defer patch.deinit(allocator);

    var uv: [5][2]f64 = undefined;
    try computeTutteInitialization(allocator, &patch, &uv);
    // Perturb interior vertex off-center while keeping all triangles positive
    uv[0] = .{ 0.3, 0.1 };
    const init_energy = symmetricDirichletEnergy(&patch, &uv);
    const iters = try solveSLIM(allocator, &patch, &uv, true, null, .{});
    try std.testing.expect(iters > 0);
    try std.testing.expect(isMapGloballyBijective(&patch, &uv, 1e-8));
    try std.testing.expect(symmetricDirichletEnergy(&patch, &uv) < init_energy);
}

test "open-mesh patch with origin on boundary stays bijective" {
    const allocator = std.testing.allocator;
    // Half-disk fan where origin 0 lies on the boundary loop
    const pos = [_][3]f64{
        .{ 0.0, 0.0, 0.0 },
        .{ 1.0, 0.0, 0.0 },
        .{ 0.5, 0.8660254, 0.4 },
        .{ -0.5, 0.8660254, 0.4 },
        .{ -1.0, 0.0, 0.0 },
    };
    const tris = [_][3]u32{
        .{ 0, 1, 2 },
        .{ 0, 2, 3 },
        .{ 0, 3, 4 },
    };
    var patch = try PatchMesh.initRaw(allocator, &pos, &tris, 0, 1);
    defer patch.deinit(allocator);
    try std.testing.expect(patch.is_disk);

    // Inverted input forces Tutte + free SLIM
    var uv = [_][2]f64{
        .{ 0.0, 0.0 },
        .{ -1.0, 0.0 },
        .{ -0.5, 0.8 },
        .{ 0.5, 0.8 },
        .{ 1.0, 0.0 },
    };
    const res = try parameterizePatch(allocator, &patch, &uv, null, null, .{});
    try std.testing.expect(res.status != .non_disk_fallback);
    try std.testing.expect(isMapGloballyBijective(&patch, &uv, 1e-8));
}

test "non-disk pinch patch returns non_disk_fallback without modifying UVs" {
    const allocator = std.testing.allocator;
    // Two triangles sharing only vertex 0 (pinch vertex)
    const pos = [_][3]f64{
        .{ 0.0, 0.0, 0.0 },
        .{ 1.0, 0.0, 0.0 },
        .{ 0.5, 0.8, 0.0 },
        .{ -1.0, 0.0, 0.0 },
        .{ -0.5, -0.8, 0.0 },
    };
    const tris = [_][3]u32{
        .{ 0, 1, 2 },
        .{ 0, 3, 4 },
    };
    var patch = try PatchMesh.initRaw(allocator, &pos, &tris, 0, 1);
    defer patch.deinit(allocator);
    try std.testing.expect(!patch.is_disk);

    const orig_uv = [_][2]f64{
        .{ 0.0, 0.0 },
        .{ 1.0, 0.0 },
        .{ 0.5, 0.8 },
        .{ -1.0, 0.0 },
        .{ -0.5, -0.8 },
    };
    var uv = orig_uv;
    const res = try parameterizePatch(allocator, &patch, &uv, null, null, .{});
    try std.testing.expectEqual(PatchStatus.non_disk_fallback, res.status);
    try std.testing.expectEqualSlices([2]f64, &orig_uv, &uv);
}

test "PatchMesh.initFromExtrinsicFaces builds disk patch from SurfaceMesh and aligns canonical dart" {
    const allocator = std.testing.allocator;
    var sm: SurfaceMesh = undefined;
    try sm.init(allocator, std.testing.io);
    defer sm.deinit();

    var pos = try sm.addData(.vertex, Vec3f, "position");

    const v0 = try sm.addCell(.vertex);
    const v1 = try sm.addCell(.vertex);
    const v2 = try sm.addCell(.vertex);
    const v3 = try sm.addCell(.vertex);
    const v4 = try sm.addCell(.vertex);
    pos.valuePtr(v0).* = .{ 0.0, 0.0, 1.5 };
    pos.valuePtr(v1).* = .{ 1.0, 0.0, 0.0 };
    pos.valuePtr(v2).* = .{ 0.0, 1.0, 0.0 };
    pos.valuePtr(v3).* = .{ -1.0, 0.0, 0.0 };
    pos.valuePtr(v4).* = .{ 0.0, -1.0, 0.0 };

    const d0 = try sm.addUnboundedFace(3);
    sm.setDartCell(d0, v0);
    sm.setDartCell(sm.phi1(d0), v1);
    sm.setDartCell(sm.phi_1(d0), v2);

    const d1 = try sm.addUnboundedFace(3);
    sm.setDartCell(d1, v0);
    sm.setDartCell(sm.phi1(d1), v2);
    sm.setDartCell(sm.phi_1(d1), v3);

    const d2 = try sm.addUnboundedFace(3);
    sm.setDartCell(d2, v0);
    sm.setDartCell(sm.phi1(d2), v3);
    sm.setDartCell(sm.phi_1(d2), v4);

    const d3 = try sm.addUnboundedFace(3);
    sm.setDartCell(d3, v0);
    sm.setDartCell(sm.phi1(d3), v4);
    sm.setDartCell(sm.phi_1(d3), v1);

    sm.phi2Sew(sm.phi_1(d0), d1);
    sm.phi2Sew(sm.phi_1(d1), d2);
    sm.phi2Sew(sm.phi_1(d2), d3);
    sm.phi2Sew(sm.phi_1(d3), d0);

    _ = try sm.close();
    try sm.initCells(.vertex);
    try sm.initCells(.edge);
    try sm.initCells(.face);
    try std.testing.expect(try sm.checkIntegrity());

    var faces: std.ArrayList(SurfaceMesh.Face) = .empty;
    defer faces.deinit(allocator);
    var f_it = sm.faceIterator();
    while (f_it.next()) |f| try faces.append(allocator, f);

    var l2g: std.ArrayList(SurfaceMesh.Vertex) = .empty;
    defer l2g.deinit(allocator);
    var g2l: std.AutoHashMapUnmanaged(u32, u32) = .empty;
    defer g2l.deinit(allocator);

    var patch = try PatchMesh.initFromExtrinsicFaces(allocator, &sm, pos, faces.items, v0, &l2g, &g2l);
    defer patch.deinit(allocator);
    try std.testing.expect(patch.is_disk);
    try std.testing.expectEqual(@as(u32, 5), patch.nb_vertices);
    try std.testing.expect(patch.ref_neighbor_local != null);

    const uv = try allocator.alloc([2]f64, patch.nb_vertices);
    defer allocator.free(uv);
    // Start with invalid/zero UVs to trigger Tutte + free SLIM
    @memset(uv, .{ 0.0, 0.0 });
    const res = try parameterizePatch(allocator, &patch, uv, null, null, .{});
    try std.testing.expectEqual(PatchStatus.tutte_free_slim, res.status);
    try std.testing.expect(isMapGloballyBijective(&patch, uv, 1e-8));
    try std.testing.expectApproxEqAbs(uv[patch.origin_local][0], 0.0, 1e-12);
    try std.testing.expectApproxEqAbs(uv[patch.origin_local][1], 0.0, 1e-12);
    const ref_idx = patch.ref_neighbor_local.?;
    try std.testing.expect(uv[ref_idx][0] > 0.0);
    try std.testing.expectApproxEqAbs(uv[ref_idx][1], 0.0, 1e-10);
}

test "computeTriangleWeights handles center-to-boundary ratio, disabled bias, and boundary-origin fallback" {
    const allocator = std.testing.allocator;
    // 2-ring hex grid (19 vertices, 24 triangles)
    const grid_n = 2;
    var pos_list: std.ArrayList([3]f64) = .empty;
    defer pos_list.deinit(allocator);
    var coord_to_idx: std.AutoHashMapUnmanaged([2]i32, u32) = .empty;
    defer coord_to_idx.deinit(allocator);

    var r_idx: i32 = -grid_n;
    while (r_idx <= grid_n) : (r_idx += 1) {
        var q_idx: i32 = -grid_n;
        while (q_idx <= grid_n) : (q_idx += 1) {
            if (@abs(q_idx + r_idx) > grid_n) continue;
            const x = @as(f64, @floatFromInt(q_idx)) + 0.5 * @as(f64, @floatFromInt(r_idx));
            const y = (std.math.sqrt(3.0) * 0.5) * @as(f64, @floatFromInt(r_idx));
            const idx: u32 = @intCast(pos_list.items.len);
            try pos_list.append(allocator, .{ x, y, 0.0 });
            try coord_to_idx.put(allocator, .{ q_idx, r_idx }, idx);
        }
    }

    var tri_list: std.ArrayList([3]u32) = .empty;
    defer tri_list.deinit(allocator);
    r_idx = -grid_n;
    while (r_idx <= grid_n) : (r_idx += 1) {
        var q_idx: i32 = -grid_n;
        while (q_idx <= grid_n) : (q_idx += 1) {
            const v00 = coord_to_idx.get(.{ q_idx, r_idx }) orelse continue;
            if (coord_to_idx.get(.{ q_idx + 1, r_idx })) |v10| {
                if (coord_to_idx.get(.{ q_idx, r_idx + 1 })) |v01| {
                    try tri_list.append(allocator, .{ v00, v10, v01 });
                }
            }
            if (coord_to_idx.get(.{ q_idx + 1, r_idx - 1 })) |v1m1| {
                if (coord_to_idx.get(.{ q_idx + 1, r_idx })) |v10| {
                    try tri_list.append(allocator, .{ v00, v1m1, v10 });
                }
            }
        }
    }

    const origin_local = coord_to_idx.get(.{ 0, 0 }).?;
    const ref_local = coord_to_idx.get(.{ 1, 0 }).?;
    var patch = try PatchMesh.initRaw(allocator, pos_list.items, tri_list.items, origin_local, ref_local);
    defer patch.deinit(allocator);

    const d_center = try allocator.alloc(f64, patch.nb_vertices);
    defer allocator.free(d_center);
    const d_boundary = try allocator.alloc(f64, patch.nb_vertices);
    defer allocator.free(d_boundary);
    for (pos_list.items, 0..) |p, vi| {
        const dx = p[0] - pos_list.items[origin_local][0];
        const dy = p[1] - pos_list.items[origin_local][1];
        d_center[vi] = @sqrt(dx * dx + dy * dy);
        var min_b = std.math.inf(f64);
        for (patch.boundary_loop) |bv| {
            const bp = pos_list.items[bv];
            const bdx = p[0] - bp[0];
            const bdy = p[1] - bp[1];
            min_b = @min(min_b, @sqrt(bdx * bdx + bdy * bdy));
        }
        d_boundary[vi] = min_b;
    }

    const weights = try allocator.alloc(f64, patch.tris.len);
    defer allocator.free(weights);

    // 1. w_min = 1.0 disables bias and returns exact areas
    const sum_uniform = computeTriangleWeights(&patch, d_center, d_boundary, .{ .boundary_weight_min = 1.0 }, weights);
    try std.testing.expectApproxEqAbs(patch.total_area, sum_uniform, 1e-12);
    for (patch.rest_frames, weights) |rf, w| {
        try std.testing.expectApproxEqAbs(rf.area, w, 1e-12);
    }

    // 2. w_min = 0.1, p = 2.0 gives larger weight ratio on center-incident triangles than boundary-only triangles
    const sum_biased = computeTriangleWeights(&patch, d_center, d_boundary, .{
        .boundary_weight_min = 0.1,
        .weight_falloff_exponent = 2.0,
    }, weights);
    try std.testing.expect(sum_biased < patch.total_area);
    var center_ratio_sum: f64 = 0.0;
    var center_count: usize = 0;
    var outer_ratio_sum: f64 = 0.0;
    var outer_count: usize = 0;
    for (patch.tris, patch.rest_frames, weights) |tri, rf, w| {
        const ratio = w / rf.area;
        try std.testing.expect(ratio >= 0.1 - 1e-12 and ratio <= 1.0 + 1e-12);
        if (tri[0] == origin_local or tri[1] == origin_local or tri[2] == origin_local) {
            center_ratio_sum += ratio;
            center_count += 1;
        } else {
            outer_ratio_sum += ratio;
            outer_count += 1;
        }
    }
    try std.testing.expect(center_ratio_sum / @as(f64, @floatFromInt(center_count)) >
        outer_ratio_sum / @as(f64, @floatFromInt(outer_count)));

    // 3. Boundary-origin fallback (d_boundary[origin] == 0) uses radial decay
    d_boundary[origin_local] = 0.0;
    _ = computeTriangleWeights(&patch, d_center, d_boundary, .{
        .boundary_weight_min = 0.1,
        .weight_falloff_exponent = 1.0,
    }, weights);
    var fallback_center_sum: f64 = 0.0;
    var fallback_outer_sum: f64 = 0.0;
    for (patch.tris, patch.rest_frames, weights) |tri, rf, w| {
        const ratio = w / rf.area;
        if (tri[0] == origin_local or tri[1] == origin_local or tri[2] == origin_local) {
            fallback_center_sum += ratio;
        } else {
            fallback_outer_sum += ratio;
        }
    }
    try std.testing.expect(fallback_center_sum / @as(f64, @floatFromInt(center_count)) >
        fallback_outer_sum / @as(f64, @floatFromInt(outer_count)));
}

test "biased SLIM reduces central triangle distortion on steep bump compared to uniform SLIM" {
    const allocator = std.testing.allocator;
    const grid_n = 2;
    var pos_list: std.ArrayList([3]f64) = .empty;
    defer pos_list.deinit(allocator);
    var coord_to_idx: std.AutoHashMapUnmanaged([2]i32, u32) = .empty;
    defer coord_to_idx.deinit(allocator);

    var r_idx: i32 = -grid_n;
    while (r_idx <= grid_n) : (r_idx += 1) {
        var q_idx: i32 = -grid_n;
        while (q_idx <= grid_n) : (q_idx += 1) {
            if (@abs(q_idx + r_idx) > grid_n) continue;
            const x = @as(f64, @floatFromInt(q_idx)) + 0.5 * @as(f64, @floatFromInt(r_idx));
            const y = (std.math.sqrt(3.0) * 0.5) * @as(f64, @floatFromInt(r_idx));
            const r2 = x * x + y * y;
            const z = 2.5 * @exp(-0.8 * r2);
            const idx: u32 = @intCast(pos_list.items.len);
            try pos_list.append(allocator, .{ x, y, z });
            try coord_to_idx.put(allocator, .{ q_idx, r_idx }, idx);
        }
    }

    var tri_list: std.ArrayList([3]u32) = .empty;
    defer tri_list.deinit(allocator);
    r_idx = -grid_n;
    while (r_idx <= grid_n) : (r_idx += 1) {
        var q_idx: i32 = -grid_n;
        while (q_idx <= grid_n) : (q_idx += 1) {
            const v00 = coord_to_idx.get(.{ q_idx, r_idx }) orelse continue;
            if (coord_to_idx.get(.{ q_idx + 1, r_idx })) |v10| {
                if (coord_to_idx.get(.{ q_idx, r_idx + 1 })) |v01| {
                    try tri_list.append(allocator, .{ v00, v10, v01 });
                }
            }
            if (coord_to_idx.get(.{ q_idx + 1, r_idx - 1 })) |v1m1| {
                if (coord_to_idx.get(.{ q_idx + 1, r_idx })) |v10| {
                    try tri_list.append(allocator, .{ v00, v1m1, v10 });
                }
            }
        }
    }

    const origin_local = coord_to_idx.get(.{ 0, 0 }).?;
    const ref_local = coord_to_idx.get(.{ 1, 0 }).?;
    var patch = try PatchMesh.initRaw(allocator, pos_list.items, tri_list.items, origin_local, ref_local);
    defer patch.deinit(allocator);

    const d_center = try allocator.alloc(f64, patch.nb_vertices);
    defer allocator.free(d_center);
    const d_boundary = try allocator.alloc(f64, patch.nb_vertices);
    defer allocator.free(d_boundary);
    for (pos_list.items, 0..) |p, vi| {
        const dx = p[0] - pos_list.items[origin_local][0];
        const dy = p[1] - pos_list.items[origin_local][1];
        const dz = p[2] - pos_list.items[origin_local][2];
        d_center[vi] = @sqrt(dx * dx + dy * dy + dz * dz);
        var min_b = std.math.inf(f64);
        for (patch.boundary_loop) |bv| {
            const bp = pos_list.items[bv];
            const bdx = p[0] - bp[0];
            const bdy = p[1] - bp[1];
            const bdz = p[2] - bp[2];
            min_b = @min(min_b, @sqrt(bdx * bdx + bdy * bdy + bdz * bdz));
        }
        d_boundary[vi] = min_b;
    }

    const uv_uniform = try allocator.alloc([2]f64, patch.nb_vertices);
    defer allocator.free(uv_uniform);
    const uv_biased = try allocator.alloc([2]f64, patch.nb_vertices);
    defer allocator.free(uv_biased);
    @memset(uv_uniform, .{ 0.0, 0.0 });
    @memset(uv_biased, .{ 0.0, 0.0 });

    _ = try parameterizePatch(allocator, &patch, uv_uniform, d_center, d_boundary, .{
        .boundary_weight_min = 1.0,
    });
    _ = try parameterizePatch(allocator, &patch, uv_biased, d_center, d_boundary, .{
        .boundary_weight_min = 0.1,
        .weight_falloff_exponent = 1.0,
    });

    try std.testing.expect(isMapGloballyBijective(&patch, uv_uniform, 1e-8));
    try std.testing.expect(isMapGloballyBijective(&patch, uv_biased, 1e-8));

    // Compare Symmetric Dirichlet energy over the central 1-ring triangles incident to origin_local
    var center_sd_uniform: f64 = 0.0;
    var center_sd_biased: f64 = 0.0;
    for (patch.tris, patch.rest_frames) |tri, rf| {
        if (tri[0] != origin_local and tri[1] != origin_local and tri[2] != origin_local) continue;
        const ju = rf.jacobian(uv_uniform[tri[0]], uv_uniform[tri[1]], uv_uniform[tri[2]]);
        const du_det = ju[0] * ju[3] - ju[1] * ju[2];
        const fu = ju[0] * ju[0] + ju[1] * ju[1] + ju[2] * ju[2] + ju[3] * ju[3];
        center_sd_uniform += rf.area * fu * (1.0 + 1.0 / (du_det * du_det));

        const jb = rf.jacobian(uv_biased[tri[0]], uv_biased[tri[1]], uv_biased[tri[2]]);
        const db_det = jb[0] * jb[3] - jb[1] * jb[2];
        const fb = jb[0] * jb[0] + jb[1] * jb[1] + jb[2] * jb[2] + jb[3] * jb[3];
        center_sd_biased += rf.area * fb * (1.0 + 1.0 / (db_det * db_det));
    }

    try std.testing.expect(center_sd_biased < center_sd_uniform);
}
