const std = @import("std");
const assert = std.debug.assert;

const SurfaceMesh = @import("SurfaceMesh.zig");
const selection = @import("selection.zig");

const vec = @import("../../geometry/vec.zig");
const Vec3f = vec.Vec3f;

pub const DecayProfile = enum {
    constant,
    power,
    smooth,
    gaussian,
};

/// Compute the normalized brush falloff weight in [0, 1] at `distance` from a sphere center
/// of given `radius`, using the selected `DecayProfile` and non-negative `decay` parameter.
/// - `constant`: 1
/// - `power`: (1 - t)^d (linear when d = 1, steeper for d > 1, flatter for 0 < d < 1)
/// - `smooth`: (1 - 3t^2 + 2t^3)^d (C1 smoothstep falloff, exponentiated by d)
/// - `gaussian`: exp(-d * t^2)
pub fn falloffWeight(distance: f32, radius: f32, profile: DecayProfile, decay: f32) f32 {
    if (distance <= 0.0) return 1.0;
    if (radius <= 0.0 or distance > radius) return 0.0;

    const t = std.math.clamp(distance / radius, 0.0, 1.0);
    const d = @max(decay, 0.0);

    return switch (profile) {
        .constant => 1.0,
        .power => blk: {
            if (d == 0.0) break :blk 1.0;
            if (t >= 1.0) break :blk 0.0;
            const base = @max(1.0 - t, 0.0);
            break :blk std.math.pow(f32, base, d);
        },
        .smooth => blk: {
            if (d == 0.0) break :blk 1.0;
            if (t >= 1.0) break :blk 0.0;
            const base = @max(1.0 - 3.0 * t * t + 2.0 * t * t * t, 0.0);
            break :blk std.math.pow(f32, base, d);
        },
        .gaussian => @exp(-d * t * t),
    };
}

/// Add `delta * falloffWeight(...)` to every vertex inside the sphere of given `radius`
/// centered at `center_vertex`, reusing the caller's initialized `WithinSphereSelectionContext`.
/// Pass a negative `delta` to decrease scalar values.
pub fn addWithinSphereAroundVertex(
    sel_ctx: *selection.WithinSphereSelectionContext,
    center_vertex: SurfaceMesh.Vertex,
    radius: f32,
    delta: f32,
    profile: DecayProfile,
    decay: f32,
    vertex_scalar_field: *SurfaceMesh.VertexData(f32),
) !void {
    assert(sel_ctx.initialized);

    const clamped_radius = @max(radius, 0.0);
    try sel_ctx.cellsWithinSphereAroundVertex(center_vertex, clamped_radius);

    const center_pos = sel_ctx.vertex_position.value(center_vertex);
    for (sel_ctx.vertex_buffer.items) |v| {
        const dist = vec.norm(vec.sub(sel_ctx.vertex_position.value(v), center_pos));
        vertex_scalar_field.valuePtr(v).* += delta * falloffWeight(dist, radius, profile, decay);
    }
}

test "falloffWeight handles all decay profiles and boundary cases" {
    const eps: f32 = 1e-6;
    const profiles = [_]DecayProfile{ .constant, .power, .smooth, .gaussian };

    for (profiles) |profile| {
        // d = 0 always returns 1.0
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), falloffWeight(0.0, 2.0, profile, 3.0), eps);
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), falloffWeight(0.0, 0.0, profile, 3.0), eps);
        // d > r or r <= 0 (with d > 0) returns 0.0
        try std.testing.expectApproxEqAbs(@as(f32, 0.0), falloffWeight(2.5, 2.0, profile, 2.0), eps);
        try std.testing.expectApproxEqAbs(@as(f32, 0.0), falloffWeight(0.5, 0.0, profile, 2.0), eps);
        // decay = 0 gives flat weight 1.0 inside sphere
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), falloffWeight(1.0, 2.0, profile, 0.0), eps);
        try std.testing.expectApproxEqAbs(@as(f32, 1.0), falloffWeight(2.0, 2.0, profile, 0.0), eps);
    }

    // Half-radius checks (r = 2.0, d = 1.0 => t = 0.5)
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), falloffWeight(1.0, 2.0, .constant, 2.0), eps);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), falloffWeight(1.0, 2.0, .power, 1.0), eps);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), falloffWeight(1.0, 2.0, .power, 2.0), eps);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), falloffWeight(1.0, 2.0, .smooth, 1.0), eps);
    try std.testing.expectApproxEqAbs(@as(f32, 0.25), falloffWeight(1.0, 2.0, .smooth, 2.0), eps);
    try std.testing.expectApproxEqAbs(@exp(@as(f32, -0.5)), falloffWeight(1.0, 2.0, .gaussian, 2.0), eps);

    // At radius boundary (d = r => t = 1.0)
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), falloffWeight(2.0, 2.0, .constant, 2.0), eps);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), falloffWeight(2.0, 2.0, .power, 1.0), eps);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), falloffWeight(2.0, 2.0, .smooth, 1.0), eps);
    try std.testing.expectApproxEqAbs(@exp(@as(f32, -2.0)), falloffWeight(2.0, 2.0, .gaussian, 2.0), eps);
}

test "addWithinSphereAroundVertex updates center and interior vertices with falloff" {
    const allocator = std.testing.allocator;
    const eps: f32 = 1e-6;

    var sm: SurfaceMesh = undefined;
    try sm.init(allocator, std.testing.io);
    defer sm.deinit();

    var pos = try sm.addData(.vertex, Vec3f, "position");
    var field = try sm.addData(.vertex, f32, "scalar");

    // 4-triangle fan around v0 (at origin), with an extra outer triangle containing v5 outside the sphere.
    const v0 = try sm.addCell(.vertex);
    const v1 = try sm.addCell(.vertex);
    const v2 = try sm.addCell(.vertex);
    const v3 = try sm.addCell(.vertex);
    const v4 = try sm.addCell(.vertex);
    const v5 = try sm.addCell(.vertex);

    pos.valuePtr(v0).* = .{ 0.0, 0.0, 0.0 };
    pos.valuePtr(v1).* = .{ 0.5, 0.0, 0.0 }; // dist = 0.5 (inside r=1.0)
    pos.valuePtr(v2).* = .{ 0.0, 0.5, 0.0 }; // dist = 0.5 (inside r=1.0)
    pos.valuePtr(v3).* = .{ -0.5, 0.0, 0.0 }; // dist = 0.5 (inside r=1.0)
    pos.valuePtr(v4).* = .{ 0.0, -0.5, 0.0 }; // dist = 0.5 (inside r=1.0)
    pos.valuePtr(v5).* = .{ 2.0, 0.0, 0.0 }; // dist = 2.0 (outside r=1.0)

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

    // Attach outer triangle (v1, v5, v2) along edge (v1, v2)
    const d4 = try sm.addUnboundedFace(3);
    sm.setDartCell(d4, v2);
    sm.setDartCell(sm.phi1(d4), v1);
    sm.setDartCell(sm.phi_1(d4), v5);

    sm.phi2Sew(sm.phi_1(d0), d1);
    sm.phi2Sew(sm.phi_1(d1), d2);
    sm.phi2Sew(sm.phi_1(d2), d3);
    sm.phi2Sew(sm.phi_1(d3), d0);
    sm.phi2Sew(sm.phi1(d0), d4);

    _ = try sm.close();
    try sm.initCells(.vertex);
    try sm.initCells(.edge);
    try sm.initCells(.face);

    field.data.fill(1.0);

    var sel_ctx: selection.WithinSphereSelectionContext = .{};
    try sel_ctx.init(&sm, pos);
    defer sel_ctx.deinit();

    const radius: f32 = 1.0;
    const delta: f32 = 2.0;
    const decay: f32 = 2.0;
    try addWithinSphereAroundVertex(&sel_ctx, v0, radius, delta, .power, decay, &field);

    const expected_ring = 1.0 + delta * falloffWeight(0.5, radius, .power, decay);
    try std.testing.expectApproxEqAbs(@as(f32, 3.0), field.value(v0), eps);
    try std.testing.expectApproxEqAbs(expected_ring, field.value(v1), eps);
    try std.testing.expectApproxEqAbs(expected_ring, field.value(v2), eps);
    try std.testing.expectApproxEqAbs(expected_ring, field.value(v3), eps);
    try std.testing.expectApproxEqAbs(expected_ring, field.value(v4), eps);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), field.value(v5), eps);

    // Negative delta decreases values back toward baseline
    try addWithinSphereAroundVertex(&sel_ctx, v0, radius, -delta, .power, decay, &field);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), field.value(v0), eps);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), field.value(v1), eps);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), field.value(v5), eps);
}
