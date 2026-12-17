const std = @import("std");
const assert = std.debug.assert;

const PointCloud = @import("../point/PointCloud.zig");
const SurfaceMesh = @import("../surface/SurfaceMesh.zig");
const SurfacePoint = @import("../surface/SurfacePoint.zig");

const vec = @import("../../geometry/vec.zig");
const Vec3f = vec.Vec3f;
const geometry_utils = @import("../../geometry/utils.zig");

const bvh = @import("../../geometry/bvh.zig");

/// Given a SurfaceMesh, fills the given PointCloud with points uniformly sampled on the surface.
/// The given PointCloud is supposed to be empty.
pub fn uniformlySamplePointsOnSurface(
    random: std.Random,
    sm: *SurfaceMesh,
    vertex_position: SurfaceMesh.VertexData(Vec3f),
    face_area: SurfaceMesh.FaceData(f32),
    pc: *PointCloud,
    sample_position: *PointCloud.PointData(Vec3f),
    sample_surface_point: *PointCloud.PointData(SurfacePoint),
    nb_points: usize,
) !void {
    if (sm.nbCells(.face) == 0) return;
    // ensure the inactive indices in the face_area data count
    // for 0 proportion in the subsequent weightedIndex call
    face_area.data.fillInactive(0.0);
    for (0..nb_points) |_| {
        const p = try pc.addPoint();
        const r1 = random.float(f32);
        const r2 = random.float(f32);
        const sqrt_r1 = @sqrt(r1);
        const bcoords: Vec3f = .{ 1.0 - sqrt_r1, sqrt_r1 * (1.0 - r2), sqrt_r1 * r2 };
        const face_index: u32 = @intCast(random.weightedIndex(f32, face_area.data.storage.items));
        const face_dart = sm.dart(SurfaceMesh.Face{ .index = face_index });
        const sp: SurfacePoint = .{
            .surface_mesh = sm,
            .type = .{
                .face = .{ .dart = face_dart, .bcoords = bcoords },
            },
        };
        sample_surface_point.valuePtr(p).* = sp;
        sample_position.valuePtr(p).* = sp.readData(Vec3f, .vertex, vertex_position);
    }
}

pub const AvoidanceTransform = enum {
    /// Raw value normalized from [min, max] -> [0, 1] (higher values = stronger avoidance).
    identity,
    /// Absolute value |x| normalized from [min(|x|), max(|x|)] -> [0, 1] (values far from 0 = stronger avoidance, e.g., signed fields).
    abs,
    /// Inverted normalized value 1 - (x - min) / (max - min) -> [0, 1] (lower values = stronger avoidance, e.g., preference/quality fields).
    inverted,
};

pub const AvoidanceBiasConfig = struct {
    /// Per-vertex scalar field guiding the sampling (read-only, dynamically normalized to [0, 1]).
    avoidance: SurfaceMesh.VertexData(f32),
    /// How raw vertex values are mapped before [0, 1] normalization.
    transform: AvoidanceTransform = .identity,
    /// Optional per-vertex dual area (e.g., std vertex_area) for area-weighted quantile buckets.
    /// When null, uses unweighted vertex quantiles.
    vertex_area: ?SurfaceMesh.VertexData(f32) = null,
    /// Number of coarse tiers in the active queue (clamped to >= 1).
    num_buckets: u32 = 6,
    /// Max number of valid non-fast candidates evaluated per active point before committing the best
    /// (clamped to [1, max_attempts]).
    max_valid_candidates: u32 = 5,
    /// Number of annulus attempts `k` per active point (clamped to >= 1).
    max_attempts: u32 = 20,
    /// Candidates with normalized avoidance <= this threshold (in [0, 1]) are accepted immediately.
    /// When null, defaults automatically to the upper bound of bucket 0.
    fast_accept_threshold: ?f32 = null,
    /// Optional strict upper bound (in normalized [0, 1] space): candidates with avoidance strictly
    /// above this value are rejected before spatial-grid lookup.
    hard_reject_threshold: ?f32 = null,
};

fn gridCellIndex(pos: Vec3f, center: Vec3f, grid_unit_size: f32) [3]i32 {
    const coord = vec.divScalar(vec.sub(pos, center), grid_unit_size);
    return .{
        @intFromFloat(@floor(coord[0])),
        @intFromFloat(@floor(coord[1])),
        @intFromFloat(@floor(coord[2])),
    };
}

fn isCandidateValidInGrid(
    grid: *const std.AutoHashMapUnmanaged([3]i32, PointCloud.Point),
    sample_position: *const PointCloud.PointData(Vec3f),
    candidate_pos: Vec3f,
    candidate_grid_idx: [3]i32,
    poisson_radius: f32,
) bool {
    if (grid.get(candidate_grid_idx) != null) {
        return false;
    }
    var dx: i32 = -2;
    while (dx <= 2) : (dx += 1) {
        var dy: i32 = -2;
        while (dy <= 2) : (dy += 1) {
            var dz: i32 = -2;
            while (dz <= 2) : (dz += 1) {
                const grid_idx: [3]i32 = .{
                    candidate_grid_idx[0] + dx,
                    candidate_grid_idx[1] + dy,
                    candidate_grid_idx[2] + dz,
                };
                if (grid.get(grid_idx)) |p| {
                    if (vec.norm(vec.sub(candidate_pos, sample_position.value(p))) < poisson_radius) {
                        return false;
                    }
                }
            }
        }
    }
    return true;
}

fn faceTangentBasis(
    sm: *const SurfaceMesh,
    vertex_position: SurfaceMesh.VertexData(Vec3f),
    face_normal: SurfaceMesh.FaceData(Vec3f),
    f_dart: SurfaceMesh.Dart,
) struct { Vec3f, Vec3f } {
    const f = sm.face(f_dart);
    const f_basis_X: Vec3f = vec.normalized(vec.sub(
        vertex_position.value(sm.vertex(f_dart)),
        vertex_position.value(sm.vertex(sm.phi1(f_dart))),
    ));
    const f_basis_Y: Vec3f = vec.normalized(vec.cross(face_normal.value(f), f_basis_X));
    return .{ f_basis_X, f_basis_Y };
}

fn proposeAnnulusCandidate(
    random: std.Random,
    sm_bvh: *const bvh.TrianglesBVH,
    pos: Vec3f,
    f_basis_X: Vec3f,
    f_basis_Y: Vec3f,
    poisson_radius: f32,
) struct { Vec3f, SurfacePoint } {
    const angle = random.float(f32) * std.math.tau;
    const dist = random.float(f32) * poisson_radius + poisson_radius; // TODO: benchmark the effect of different (smallest ?) annulus radius
    const candidate_pos_tangent = vec.add(pos, vec.add(
        vec.mulScalar(f_basis_X, dist * @cos(angle)),
        vec.mulScalar(f_basis_Y, dist * @sin(angle)),
    ));
    return sm_bvh.closestPointWithSurfacePoint(candidate_pos_tangent);
}

fn transformRawValue(raw: f32, transform: AvoidanceTransform) f32 {
    return switch (transform) {
        .abs => @abs(raw),
        .identity, .inverted => raw,
    };
}

fn normalizeVertexValue(raw: f32, transform: AvoidanceTransform, min_val: f32, inv_range: f32) f32 {
    if (!std.math.isFinite(raw)) {
        return std.math.nan(f32);
    }
    if (inv_range == 0.0) {
        return 0.0;
    }
    const v = transformRawValue(raw, transform);
    const t = std.math.clamp((v - min_val) * inv_range, 0.0, 1.0);
    return if (transform == .inverted) 1.0 - t else t;
}

fn evaluateSurfacePointAvoidance(
    sp: SurfacePoint,
    avoidance: SurfaceMesh.VertexData(f32),
    transform: AvoidanceTransform,
    min_val: f32,
    inv_range: f32,
) f32 {
    // Transform and normalize per-vertex before barycentric interpolation so
    // sign-changing fields (e.g., .abs) cannot cancel to zero across a face.
    return switch (sp.type) {
        .vertex => |d| normalizeVertexValue(avoidance.value(sp.surface_mesh.vertex(d)), transform, min_val, inv_range),
        .edge => |e| blk: {
            const a0 = normalizeVertexValue(avoidance.value(sp.surface_mesh.vertex(e.dart)), transform, min_val, inv_range);
            const a1 = normalizeVertexValue(avoidance.value(sp.surface_mesh.vertex(sp.surface_mesh.phi1(e.dart))), transform, min_val, inv_range);
            break :blk a0 * (1.0 - e.t) + a1 * e.t;
        },
        .face => |f| blk: {
            const a0 = normalizeVertexValue(avoidance.value(sp.surface_mesh.vertex(f.dart)), transform, min_val, inv_range);
            const a1 = normalizeVertexValue(avoidance.value(sp.surface_mesh.vertex(sp.surface_mesh.phi1(f.dart))), transform, min_val, inv_range);
            const a2 = normalizeVertexValue(avoidance.value(sp.surface_mesh.vertex(sp.surface_mesh.phi_1(f.dart))), transform, min_val, inv_range);
            break :blk a0 * f.bcoords[0] + a1 * f.bcoords[1] + a2 * f.bcoords[2];
        },
    };
}

fn bucketIndex(thresholds: []const f32, avoidance: f32) usize {
    for (thresholds, 0..) |t, i| {
        if (avoidance <= t) {
            return i;
        }
    }
    return thresholds.len;
}

fn surfacePointDart(sp: SurfacePoint) SurfaceMesh.Dart {
    return switch (sp.type) {
        .vertex => |d| d,
        .edge => |e| e.dart,
        .face => |f| f.dart,
    };
}

/// Sample every open boundary loop of `sm` into `pc` as vertex-snapped `SurfacePoint`s.
/// Sharp corners (turning angle > 30 deg) are always pinned, and boundary arcs between corners
/// are subdivided at spacing <= `1.2 * poisson_radius`. Smooth closed loops receive at least 3 samples.
pub fn sampleBoundaryLoops(
    allocator: std.mem.Allocator,
    sm: *SurfaceMesh,
    vertex_position: SurfaceMesh.VertexData(Vec3f),
    pc: *PointCloud,
    sample_position: *PointCloud.PointData(Vec3f),
    sample_surface_point: *PointCloud.PointData(SurfacePoint),
    poisson_radius: f32,
) !void {
    if (sm.nb_boundary_darts == 0 or poisson_radius <= 0.0) return;

    const addBoundaryVertex = struct {
        fn call(
            alloc: std.mem.Allocator,
            surf: *const SurfaceMesh,
            v_pos: SurfaceMesh.VertexData(Vec3f),
            cloud: *PointCloud,
            s_pos: *PointCloud.PointData(Vec3f),
            s_sp: *PointCloud.PointData(SurfacePoint),
            sampled: *std.AutoHashMapUnmanaged(SurfaceMesh.Vertex, void),
            v: SurfaceMesh.Vertex,
        ) !void {
            const gop = try sampled.getOrPut(alloc, v);
            if (!gop.found_existing) {
                const p = try cloud.addPoint();
                s_sp.valuePtr(p).* = .{
                    .surface_mesh = surf,
                    .type = .{ .vertex = surf.dart(v) },
                };
                s_pos.valuePtr(p).* = v_pos.value(v);
            }
        }
    }.call;

    const spacing = 1.2 * poisson_radius;
    const corner_cos_threshold = @cos(std.math.pi / 6.0);

    var visited_bd: SurfaceMesh.DartMarker = try .init(sm);
    defer visited_bd.deinit();

    var sampled_verts: std.AutoHashMapUnmanaged(SurfaceMesh.Vertex, void) = .empty;
    defer sampled_verts.deinit(allocator);

    var loop_verts: std.ArrayList(SurfaceMesh.Vertex) = .empty;
    defer loop_verts.deinit(allocator);
    var loop_lens: std.ArrayList(f32) = .empty;
    defer loop_lens.deinit(allocator);
    var corners: std.ArrayList(usize) = .empty;
    defer corners.deinit(allocator);

    var d_it = sm.dartIterator();
    while (d_it.next()) |bd| {
        if (!sm.isBoundaryDart(bd) or visited_bd.isMarked(bd)) continue;

        loop_verts.clearRetainingCapacity();
        loop_lens.clearRetainingCapacity();
        corners.clearRetainingCapacity();

        var f_it = sm.faceDartIterator(bd);
        while (f_it.next()) |cd| {
            visited_bd.mark(cd);
            try loop_verts.append(allocator, sm.vertex(cd));
        }

        const m = loop_verts.items.len;
        if (m < 3) continue;

        for (0..m) |k| {
            const p0 = vertex_position.value(loop_verts.items[k]);
            const p1 = vertex_position.value(loop_verts.items[(k + 1) % m]);
            try loop_lens.append(allocator, vec.norm(vec.sub(p1, p0)));
        }

        for (0..m) |k| {
            const prev_k = (k + m - 1) % m;
            const next_k = (k + 1) % m;
            const p_prev = vertex_position.value(loop_verts.items[prev_k]);
            const p_cur = vertex_position.value(loop_verts.items[k]);
            const p_next = vertex_position.value(loop_verts.items[next_k]);
            const e_in = vec.sub(p_cur, p_prev);
            const e_out = vec.sub(p_next, p_cur);
            const l_in = vec.norm(e_in);
            const l_out = vec.norm(e_out);
            if (l_in > 1e-12 and l_out > 1e-12) {
                const cos_turn = vec.dot(e_in, e_out) / (l_in * l_out);
                if (cos_turn < corner_cos_threshold) {
                    try corners.append(allocator, k);
                }
            }
        }

        if (corners.items.len > 0) {
            for (corners.items, 0..) |c0, ci| {
                const c1 = corners.items[(ci + 1) % corners.items.len];
                const arc_steps = if (c1 > c0) c1 - c0 else m - c0 + c1;
                var arc_len: f32 = 0.0;
                for (0..arc_steps) |s| {
                    arc_len += loop_lens.items[(c0 + s) % m];
                }

                try addBoundaryVertex(allocator, sm, vertex_position, pc, sample_position, sample_surface_point, &sampled_verts, loop_verts.items[c0]);

                const nb_segs: usize = @max(1, @as(usize, @intFromFloat(@ceil(arc_len / spacing))));
                if (nb_segs <= 1 or arc_steps <= 1) continue;

                var seg_idx: usize = 1;
                var cum_s: f32 = 0.0;
                for (0..arc_steps) |s| {
                    if (seg_idx >= nb_segs) break;
                    const step_len = loop_lens.items[(c0 + s) % m];
                    const next_cum = cum_s + step_len;
                    const target_s = arc_len * (@as(f32, @floatFromInt(seg_idx)) / @as(f32, @floatFromInt(nb_segs)));
                    if (next_cum >= target_s) {
                        const pick_offset = if (@abs(target_s - cum_s) <= @abs(next_cum - target_s)) s else s + 1;
                        if (pick_offset > 0 and pick_offset < arc_steps) {
                            const v = loop_verts.items[(c0 + pick_offset) % m];
                            try addBoundaryVertex(allocator, sm, vertex_position, pc, sample_position, sample_surface_point, &sampled_verts, v);
                        }
                        while (seg_idx < nb_segs and next_cum >= arc_len * (@as(f32, @floatFromInt(seg_idx)) / @as(f32, @floatFromInt(nb_segs)))) {
                            seg_idx += 1;
                        }
                    }
                    cum_s = next_cum;
                }
            }
        } else {
            var perim: f32 = 0.0;
            for (loop_lens.items) |l| perim += l;
            const nb_samples: usize = @max(3, @as(usize, @intFromFloat(@ceil(perim / spacing))));
            var sample_idx: usize = 0;
            var cum_s: f32 = 0.0;
            for (0..m) |k| {
                if (sample_idx >= nb_samples) break;
                const next_cum = cum_s + loop_lens.items[k];
                const target_s = perim * (@as(f32, @floatFromInt(sample_idx)) / @as(f32, @floatFromInt(nb_samples)));
                if (next_cum >= target_s) {
                    const pick_k = if (@abs(target_s - cum_s) <= @abs(next_cum - target_s)) k else (k + 1) % m;
                    try addBoundaryVertex(allocator, sm, vertex_position, pc, sample_position, sample_surface_point, &sampled_verts, loop_verts.items[pick_k]);
                    while (sample_idx < nb_samples and next_cum >= perim * (@as(f32, @floatFromInt(sample_idx)) / @as(f32, @floatFromInt(nb_samples)))) {
                        sample_idx += 1;
                    }
                }
                cum_s = next_cum;
            }
        }
    }
}

/// Bridson-style 3D Poisson-disk sampling on a triangulated SurfaceMesh.
/// Pre-existing points in `pc` (e.g. from `sampleBoundaryLoops`) are registered in the spatial grid
/// and active list before expanding into the interior.
/// Assumes the mesh has a single connected component: only a single initial seed
/// is placed when `pc` is empty, so disconnected components will not be sampled unless reachable
/// within the annulus projection radius.
pub fn poissonDiskSamplePointsOnSurface(
    allocator: std.mem.Allocator,
    random: std.Random,
    sm: *SurfaceMesh,
    sm_bvh: *bvh.TrianglesBVH,
    vertex_position: SurfaceMesh.VertexData(Vec3f),
    face_normal: SurfaceMesh.FaceData(Vec3f),
    pc: *PointCloud,
    sample_position: *PointCloud.PointData(Vec3f),
    sample_surface_point: *PointCloud.PointData(SurfacePoint),
    poisson_radius: f32,
) !void {
    if (sm.nbCells(.face) == 0 or poisson_radius <= 0.0) return;

    const bb_min, const bb_max = geometry_utils.boundingBox(vertex_position.data);
    const center = vec.mulScalar(vec.add(bb_min, bb_max), 0.5);

    const grid_unit_size = poisson_radius / @sqrt(3.0);
    var grid: std.AutoHashMapUnmanaged([3]i32, PointCloud.Point) = .empty;
    defer grid.deinit(allocator);

    var active_points: std.ArrayList(SurfacePoint) = try .initCapacity(allocator, 1024);
    defer active_points.deinit(allocator);

    // Seed grid and active list from any pre-existing points in `pc` (e.g. boundary samples).
    var existing_it = pc.pointIterator();
    while (existing_it.next()) |p| {
        const sp = sample_surface_point.value(p);
        const pos = sample_position.value(p);
        const grid_idx = gridCellIndex(pos, center, grid_unit_size);
        try grid.put(allocator, grid_idx, p);
        try active_points.append(allocator, sp);
    }

    // If `pc` was empty, initialize a single seed point on the first face.
    if (active_points.items.len == 0) {
        var face_it = sm.faceIterator();
        const f = face_it.next().?; // get the first face of the SurfaceMesh
        const sp: SurfacePoint = .{ // and create a SurfacePoint at its center
            .surface_mesh = sm,
            .type = .{
                .face = .{ .dart = sm.dart(f), .bcoords = .{ 1.0 / 3.0, 1.0 / 3.0, 1.0 / 3.0 } },
            },
        };
        const p = try pc.addPoint(); // add the point to the PointCloud
        sample_surface_point.valuePtr(p).* = sp;
        const pos = sp.readData(Vec3f, .vertex, vertex_position);
        sample_position.valuePtr(p).* = pos;
        try active_points.append(allocator, sp); // add the SurfacePoint to the active list
        const grid_idx = gridCellIndex(pos, center, grid_unit_size);
        try grid.put(allocator, grid_idx, p); // add the point in the spatial grid
    }

    while (active_points.items.len > 0) {
        // pick a random active point
        const idx = random.intRangeLessThan(u32, 0, @intCast(active_points.items.len));
        const sp = active_points.items[idx];
        const f_basis_X, const f_basis_Y = faceTangentBasis(sm, vertex_position, face_normal, surfacePointDart(sp));
        const pos = sp.readData(Vec3f, .vertex, vertex_position);
        var new_point_added = false;
        // 20 attempts to find a valid candidate point around the current point
        for (0..20) |_| {
            const candidate_pos, const candidate_sp = proposeAnnulusCandidate(
                random,
                sm_bvh,
                pos,
                f_basis_X,
                f_basis_Y,
                poisson_radius,
            );
            const candidate_grid_idx = gridCellIndex(candidate_pos, center, grid_unit_size);
            if (!isCandidateValidInGrid(&grid, sample_position, candidate_pos, candidate_grid_idx, poisson_radius)) {
                continue;
            }
            const p = try pc.addPoint(); // add the point to the PointCloud
            sample_surface_point.valuePtr(p).* = candidate_sp;
            sample_position.valuePtr(p).* = candidate_pos;
            try active_points.append(allocator, candidate_sp); // add the SurfacePoint to the active list
            try grid.put(allocator, candidate_grid_idx, p); // add the point in the spatial grid
            new_point_added = true;
            break;
        }
        // or remove the point from the active list
        if (!new_point_added) {
            _ = active_points.swapRemove(idx);
        }
    }
}

/// Avoidance-biased Bridson Poisson-disk surface sampling.
/// Guides sample placement away from high-avoidance regions while preserving
/// minimum Euclidean spacing `poisson_radius` via the implicit 3D spatial grid.
/// Assumes the mesh has a single connected component: only a single initial seed
/// is placed, so disconnected components will not be sampled unless reachable
/// within the annulus projection radius.
pub fn biasedPoissonDiskSamplePointsOnSurface(
    allocator: std.mem.Allocator,
    random: std.Random,
    sm: *SurfaceMesh,
    sm_bvh: *bvh.TrianglesBVH,
    vertex_position: SurfaceMesh.VertexData(Vec3f),
    face_normal: SurfaceMesh.FaceData(Vec3f),
    pc: *PointCloud,
    sample_position: *PointCloud.PointData(Vec3f),
    sample_surface_point: *PointCloud.PointData(SurfacePoint),
    poisson_radius: f32,
    config: AvoidanceBiasConfig,
) !void {
    if (sm.nbCells(.face) == 0 or poisson_radius <= 0.0) return;

    const requested_buckets: usize = @max(config.num_buckets, 1);
    const k: u32 = @max(config.max_attempts, 1);
    const max_valid_candidates: u32 = std.math.clamp(config.max_valid_candidates, 1, k);

    // Pass 1: determine min and max of transformed finite vertex avoidance values for dynamic [0, 1] normalization.
    var min_val: f32 = std.math.inf(f32);
    var max_val: f32 = -std.math.inf(f32);
    var has_finite = false;
    {
        var v_it = sm.vertexIterator();
        while (v_it.next()) |v| {
            const raw = config.avoidance.value(v);
            if (!std.math.isFinite(raw)) continue;
            const tv = transformRawValue(raw, config.transform);
            if (!std.math.isFinite(tv)) continue;
            min_val = @min(min_val, tv);
            max_val = @max(max_val, tv);
            has_finite = true;
        }
    }
    const inv_range: f32 = if (has_finite and max_val > min_val) 1.0 / (max_val - min_val) else 0.0;

    // Pass 2: collect normalized avoidance values (and optional dual areas) to compute quantile bucket thresholds.
    const WeightedValue = struct {
        avoidance: f32,
        area: f32,
        fn lessThan(_: void, a: @This(), b: @This()) bool {
            return a.avoidance < b.avoidance;
        }
    };
    var weighted_values: std.ArrayList(WeightedValue) = .empty;
    defer weighted_values.deinit(allocator);
    var total_area: f64 = 0.0;

    if (requested_buckets > 1 and inv_range > 0.0) {
        try weighted_values.ensureTotalCapacity(allocator, sm.nbCells(.vertex));
        var v_it = sm.vertexIterator();
        while (v_it.next()) |v| {
            const a = normalizeVertexValue(config.avoidance.value(v), config.transform, min_val, inv_range);
            if (!std.math.isFinite(a)) continue;
            const area: f32 = if (config.vertex_area) |va| blk: {
                const raw_area = va.value(v);
                break :blk if (std.math.isFinite(raw_area) and raw_area > 0.0) raw_area else 0.0;
            } else 1.0;
            total_area += @as(f64, area);
            weighted_values.appendAssumeCapacity(.{ .avoidance = a, .area = area });
        }
    }

    const degenerate_buckets = weighted_values.items.len == 0 or requested_buckets <= 1 or inv_range == 0.0;
    const effective_buckets: usize = if (degenerate_buckets) 1 else requested_buckets;
    const thresholds: []f32 = if (degenerate_buckets) &.{} else try allocator.alloc(f32, requested_buckets - 1);
    defer if (!degenerate_buckets) allocator.free(thresholds);

    if (!degenerate_buckets) {
        std.mem.sort(WeightedValue, weighted_values.items, {}, WeightedValue.lessThan);
        const len = weighted_values.items.len;
        if (config.vertex_area != null and total_area > 0.0) {
            var idx: usize = 0;
            var cumulative_area: f64 = @as(f64, weighted_values.items[0].area);
            for (1..requested_buckets) |i| {
                const target = total_area * (@as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(requested_buckets)));
                while (idx + 1 < len and cumulative_area < target) {
                    idx += 1;
                    cumulative_area += @as(f64, weighted_values.items[idx].area);
                }
                thresholds[i - 1] = weighted_values.items[idx].avoidance;
            }
        } else {
            for (1..requested_buckets) |i| {
                const idx = (i * (len - 1)) / requested_buckets;
                thresholds[i - 1] = weighted_values.items[idx].avoidance;
            }
        }
    }

    const fast_accept_threshold: f32 = config.fast_accept_threshold orelse
        (if (thresholds.len > 0) thresholds[0] else 0.0);

    const bb_min, const bb_max = geometry_utils.boundingBox(vertex_position.data);
    const center = vec.mulScalar(vec.add(bb_min, bb_max), 0.5);

    const grid_unit_size = poisson_radius / @sqrt(3.0);
    var grid: std.AutoHashMapUnmanaged([3]i32, PointCloud.Point) = .empty;
    defer grid.deinit(allocator);

    const buckets = try allocator.alloc(std.ArrayList(SurfacePoint), effective_buckets);
    defer {
        for (buckets) |*bucket| {
            bucket.deinit(allocator);
        }
        allocator.free(buckets);
    }
    for (buckets) |*bucket| {
        bucket.* = .empty;
    }

    // Seed grid and active buckets from any pre-existing points in `pc` (e.g. boundary samples).
    var has_preseeded = false;
    var existing_it = pc.pointIterator();
    while (existing_it.next()) |p| {
        has_preseeded = true;
        const sp = sample_surface_point.value(p);
        const pos = sample_position.value(p);
        const grid_idx = gridCellIndex(pos, center, grid_unit_size);
        try grid.put(allocator, grid_idx, p);
        const a = evaluateSurfacePointAvoidance(sp, config.avoidance, config.transform, min_val, inv_range);
        const b = if (std.math.isFinite(a)) bucketIndex(thresholds, a) else 0;
        try buckets[b].append(allocator, sp);
    }

    // Biased initial seeding: if `pc` was empty, pick a single initial seed on the mesh, preferring bucket 0.
    if (!has_preseeded) {
        const SeedCandidate = struct {
            sp: SurfacePoint,
            avoidance: f32,
        };

        var bucket0_seed: ?SeedCandidate = null;
        var bucket0_count: usize = 0;
        var fallback_seed: ?SeedCandidate = null;
        var fallback_tie_count: usize = 0;

        var face_it = sm.faceIterator();
        while (face_it.next()) |f| {
            const sp: SurfacePoint = .{
                .surface_mesh = sm,
                .type = .{
                    .face = .{ .dart = sm.dart(f), .bcoords = .{ 1.0 / 3.0, 1.0 / 3.0, 1.0 / 3.0 } },
                },
            };
            const a = evaluateSurfacePointAvoidance(sp, config.avoidance, config.transform, min_val, inv_range);
            if (!std.math.isFinite(a)) continue;
            if (config.hard_reject_threshold) |thr| {
                if (a > thr) continue;
            }

            const cand: SeedCandidate = .{
                .sp = sp,
                .avoidance = a,
            };
            if (bucketIndex(thresholds, a) == 0) {
                bucket0_count += 1;
                if (random.intRangeLessThan(usize, 0, bucket0_count) == 0) {
                    bucket0_seed = cand;
                }
            } else if (bucket0_seed == null) {
                if (fallback_seed == null or a < fallback_seed.?.avoidance) {
                    fallback_seed = cand;
                    fallback_tie_count = 1;
                } else if (a == fallback_seed.?.avoidance) {
                    fallback_tie_count += 1;
                    if (random.intRangeLessThan(usize, 0, fallback_tie_count) == 0) {
                        fallback_seed = cand;
                    }
                }
            }
        }

        if (bucket0_seed orelse fallback_seed) |seed| {
            const pos = seed.sp.readData(Vec3f, .vertex, vertex_position);
            const grid_idx = gridCellIndex(pos, center, grid_unit_size);
            const p = try pc.addPoint();
            sample_surface_point.valuePtr(p).* = seed.sp;
            sample_position.valuePtr(p).* = pos;
            try grid.put(allocator, grid_idx, p);
            try buckets[bucketIndex(thresholds, seed.avoidance)].append(allocator, seed.sp);
        } else {
            return;
        }
    }

    // Main coarse-tiered Bridson loop: always expand from the lowest non-empty avoidance bucket.
    while (true) {
        const active_bucket_idx: usize = for (buckets, 0..) |bucket, b| {
            if (bucket.items.len > 0) break b;
        } else break;

        const idx = random.intRangeLessThan(usize, 0, buckets[active_bucket_idx].items.len);
        const sp = buckets[active_bucket_idx].items[idx];
        const f_basis_X, const f_basis_Y = faceTangentBasis(sm, vertex_position, face_normal, surfacePointDart(sp));
        const pos = sp.readData(Vec3f, .vertex, vertex_position);

        var found = false;
        var best_avoidance: f32 = std.math.inf(f32);
        var best_sp: SurfacePoint = undefined;
        var best_pos: Vec3f = undefined;
        var best_grid_idx: [3]i32 = undefined;
        var valid_seen: u32 = 0;

        for (0..k) |_| {
            const candidate_pos, const candidate_sp = proposeAnnulusCandidate(
                random,
                sm_bvh,
                pos,
                f_basis_X,
                f_basis_Y,
                poisson_radius,
            );
            const a_p = evaluateSurfacePointAvoidance(
                candidate_sp,
                config.avoidance,
                config.transform,
                min_val,
                inv_range,
            );
            if (!std.math.isFinite(a_p)) continue;
            if (config.hard_reject_threshold) |thr| {
                if (a_p > thr) continue;
            }
            const candidate_grid_idx = gridCellIndex(candidate_pos, center, grid_unit_size);
            if (!isCandidateValidInGrid(&grid, sample_position, candidate_pos, candidate_grid_idx, poisson_radius)) {
                continue;
            }

            if (a_p <= fast_accept_threshold) {
                found = true;
                best_avoidance = a_p;
                best_sp = candidate_sp;
                best_pos = candidate_pos;
                best_grid_idx = candidate_grid_idx;
                break;
            }

            if (!found or a_p < best_avoidance) {
                found = true;
                best_avoidance = a_p;
                best_sp = candidate_sp;
                best_pos = candidate_pos;
                best_grid_idx = candidate_grid_idx;
            }

            valid_seen += 1;
            if (valid_seen >= max_valid_candidates) {
                break;
            }
        }

        if (found) {
            const p = try pc.addPoint();
            sample_surface_point.valuePtr(p).* = best_sp;
            sample_position.valuePtr(p).* = best_pos;
            try grid.put(allocator, best_grid_idx, p);
            try buckets[bucketIndex(thresholds, best_avoidance)].append(allocator, best_sp);
        } else {
            _ = buckets[active_bucket_idx].swapRemove(idx);
        }
    }
}

test "sampleBoundaryLoops samples all corners and boundary vertices without duplicates" {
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
    pos.valuePtr(v0).* = .{ 0.0, 0.0, 0.0 };
    pos.valuePtr(v1).* = .{ 1.0, -1.0, 0.0 };
    pos.valuePtr(v2).* = .{ 1.0, 1.0, 0.0 };
    pos.valuePtr(v3).* = .{ -1.0, 1.0, 0.0 };
    pos.valuePtr(v4).* = .{ -1.0, -1.0, 0.0 };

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
    sm.nb_boundary_darts = 4;

    var pc: PointCloud = undefined;
    try pc.init(allocator, std.testing.io);
    defer pc.deinit();
    var pc_pos = try pc.addData(Vec3f, "position");
    var pc_sp = try pc.addData(SurfacePoint, "surface_point");

    try sampleBoundaryLoops(allocator, &sm, pos, &pc, &pc_pos, &pc_sp, 1.0);
    try std.testing.expectEqual(@as(u32, 4), pc.nbPoints());

    var seen: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer seen.deinit(allocator);
    var p_it = pc.pointIterator();
    while (p_it.next()) |p| {
        const sp = pc_sp.value(p);
        const v = sm.vertex(sp.type.vertex);
        try std.testing.expect(sm.isBoundaryVertex(v));
        const gop = try seen.getOrPut(allocator, v.index);
        try std.testing.expect(!gop.found_existing);
    }
}
