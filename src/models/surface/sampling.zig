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

/// Bridson-style 3D Poisson-disk sampling on a triangulated SurfaceMesh.
/// Assumes the mesh has a single connected component: only a single initial seed
/// is placed, so disconnected components will not be sampled unless reachable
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

    // initialize a first point
    {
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
        const f_basis_X, const f_basis_Y = faceTangentBasis(sm, vertex_position, face_normal, sp.type.face.dart);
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

    // Biased initial seeding: pick a single initial seed on the mesh, preferring bucket 0.
    {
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
        const f_basis_X, const f_basis_Y = faceTangentBasis(sm, vertex_position, face_normal, sp.type.face.dart);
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
