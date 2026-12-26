const std = @import("std");

const SurfaceMesh = @import("SurfaceMesh.zig");
const TriangleUVs = @import("parameterization.zig").TriangleUVs;
const invalid_index = @import("../../utils/data.zig").invalid_index;

const vec = @import("../../geometry/vec.zig");
const Vec2f = vec.Vec2f;
const Vec3f = vec.Vec3f;
const mat = @import("../../geometry/mat.zig");
const Mat2f = mat.Mat2f;
const Mat3f = mat.Mat3f;
const Mat3d = mat.Mat3d;

const eigen = @import("../../geometry/eigen.zig");
const geometry_utils = @import("../../geometry/utils.zig");

fn faceVertices(sm: *const SurfaceMesh, f: SurfaceMesh.Face) [3]SurfaceMesh.Vertex {
    const d = sm.dart(f);
    return .{
        sm.vertex(d),
        sm.vertex(sm.phi1(d)),
        sm.vertex(sm.phi_1(d)),
    };
}

fn computeF(uv01: Vec2f, uv02: Vec2f, x0: Vec3f, x1: Vec3f, x2: Vec3f) ?Mat3f {
    // We express the two triangle edges in both spaces:
    //   U: edges in the UV plane, with an artificial third direction (z = 1);
    //   X: 3D edges, completed with the triangle normal.
    // Using column vectors, F = X * inverse(U) transforms a UV displacement
    // into a displacement in the face's 3D tangent frame.
    const uv01_extended: Vec3f = .{ uv01[0], uv01[1], 0 };
    const uv02_extended: Vec3f = .{ uv02[0], uv02[1], 0 };

    const x01: Vec3f = vec.sub(x1, x0);
    const x02: Vec3f = vec.sub(x2, x0);

    const n: Vec3f = vec.normalized(vec.cross(x01, x02));
    const X: Mat3d = .{ vec.cast(f64, x01), vec.cast(f64, x02), vec.cast(f64, n) };
    const U: Mat3d = .{ vec.cast(f64, uv01_extended), vec.cast(f64, uv02_extended), .{ 0.0, 0.0, 1.0 } };
    const U_1: Mat3d = eigen.computeInverse3d(U) orelse return null;

    const XUU_1: Mat3d = mat.mul(X, U_1);

    return mat.cast(f32, XUU_1);
}

fn computeFonPatch(uvs: [3]Vec2f, positions: [3]Vec3f, order: [3]usize) ?Mat3f {
    // Corners order depends of the patch, the first corner is the UV origin while the others defines edges used by computeF
    return computeF(
        vec.sub(uvs[order[1]], uvs[order[0]]),
        vec.sub(uvs[order[2]], uvs[order[0]]),
        positions[order[0]],
        positions[order[1]],
        positions[order[2]],
    );
}

fn computePlanarDistortion(F: Mat3d) struct { area: f64, angle: f64 } {
    const tangent_u = F[0];
    const tangent_v = F[1];
    const metric_uu = vec.dot(tangent_u, tangent_u);
    const metric_uv = vec.dot(tangent_u, tangent_v);
    const metric_vv = vec.dot(tangent_v, tangent_v);
    const discriminant = @sqrt((metric_uu - metric_vv) * (metric_uu - metric_vv) + 4 * metric_uv * metric_uv);
    const sigma_max = @sqrt(@max(0.0, (metric_uu + metric_vv + discriminant) / 2));
    const area = vec.norm(vec.cross(tangent_u, tangent_v));
    const sigma_min = if (sigma_max > 0) area / sigma_max else 0;

    return .{
        .area = area,
        .angle = if (sigma_min > 0) sigma_max / sigma_min else std.math.inf(f64),
    };
}

pub fn computeFaceDistortions(
    sm: *const SurfaceMesh,
    f: SurfaceMesh.Face,
    vertex_position: SurfaceMesh.VertexData(Vec3f),
    face_triangle_uvs: SurfaceMesh.FaceData(TriangleUVs),
    out_area_distortion: ?*SurfaceMesh.FaceData(Vec3f),
    out_angle_distortion: ?*SurfaceMesh.FaceData(Vec3f),
) [3]Mat2f {
    const verts = faceVertices(sm, f);
    const positions: [3]Vec3f = .{
        vertex_position.value(verts[0]),
        vertex_position.value(verts[1]),
        vertex_position.value(verts[2]),
    };

    const face_uvs = face_triangle_uvs.value(f);
    const orders = [3][3]usize{
        .{ 0, 1, 2 },
        .{ 1, 2, 0 },
        .{ 2, 0, 1 },
    };

    var result: [3]Mat2f = undefined;
    var area_distortion: Vec3f = .{ 0.0, 0.0, 0.0 };
    var angle_distortion: Vec3f = .{ 0.0, 0.0, 0.0 };

    for (0..3) |patch| {
        if (face_uvs.samples[patch] == invalid_index) {
            result[patch] = .{ .{ 1.0, 0.0 }, .{ 0.0, 1.0 } };
            continue;
        }
        const F = computeFonPatch(face_uvs.uvs[patch], positions, orders[patch]) orelse {
            result[patch] = .{ .{ 1.0, 0.0 }, .{ 0.0, 1.0 } };
            continue;
        };

        const Fd = mat.cast(f64, F);
        _, const S_svd, const V = eigen.svd3d(Fd);
        const VS: Mat3d = .{
            vec.mulScalar(V[0], S_svd[0]),
            vec.mulScalar(V[1], S_svd[1]),
            vec.mulScalar(V[2], S_svd[2]),
        };
        const S_mat = mat.mul(VS, mat.transpose(V));
        result[patch] = .{
            .{ @floatCast(S_mat[0][0]), @floatCast(S_mat[0][1]) },
            .{ @floatCast(S_mat[1][0]), @floatCast(S_mat[1][1]) },
        };

        const distortion = computePlanarDistortion(Fd);
        area_distortion[patch] = @floatCast(distortion.area);
        angle_distortion[patch] = @floatCast(distortion.angle);
    }

    if (out_area_distortion) |d| {
        d.valuePtr(f).* = area_distortion;
    }
    if (out_angle_distortion) |d| {
        d.valuePtr(f).* = angle_distortion;
    }

    return result;
}

fn uvVariableKey(sample_id: u32, vertex: SurfaceMesh.Vertex) u64 {
    // Un même sommet du maillage peut avoir une UV différente dans chaque patch.
    // La variable globale est donc indexée par le couple (patch, sommet), pas par le sommet seul.
    return (@as(u64, sample_id) << 32) | vertex.index;
}

fn findRoot(parent: []u32, index: u32) u32 {
    // Recherche la racine qui identifie la composante connexe de cette variable.
    var root = index;
    while (parent[root] != root) root = parent[root];

    // Compression de chemin : les recherches suivantes dans cette composante seront plus rapides.
    var current = index;
    while (parent[current] != current) {
        const next = parent[current];
        parent[current] = root;
        current = next;
    }
    return root;
}

fn unionRoots(parent: []u32, a: u32, b: u32) void {
    // Fusionne les composantes de deux variables UV reliées par une arête de triangle.
    const root_a = findRoot(parent, a);
    const root_b = findRoot(parent, b);
    if (root_a != root_b) parent[root_b] = root_a;
}

// Construit un champ UV par patch en projetant les déformations locales des faces
// sur des UV partagées aux sommets. La continuité est ainsi imposée entre faces
// qui partagent le même sommet dans le même patch.
//
// Étapes principales :
// 1. calculer une transformation locale par face et patch ;
// 2. créer une inconnue UV unique pour chaque couple (patch, sommet) ;
// 3. assembler les contraintes de déplacement des arêtes dans un système creux ;
// 4. résoudre séparément U et V, puis recopier les solutions dans les données de face.
pub fn computeCorrectedTextureUVs(
    allocator: std.mem.Allocator,
    sm: *const SurfaceMesh,
    vertex_position: SurfaceMesh.VertexData(Vec3f),
    face_triangle_uvs: SurfaceMesh.FaceData(TriangleUVs),
    out_corrected_uvs: *SurfaceMesh.FaceData([3][3]Vec2f),
    out_area_distortion: ?*SurfaceMesh.FaceData(Vec3f),
    out_angle_distortion: ?*SurfaceMesh.FaceData(Vec3f),
) !void {
    const face_distortions = try allocator.alloc([3]Mat2f, face_triangle_uvs.data.storage.items.len);
    defer allocator.free(face_distortions);
    const face_areas = try allocator.alloc(f32, face_triangle_uvs.data.storage.items.len);
    defer allocator.free(face_areas);

    const ComputeFaceDistortionTask = struct {
        sm: *const SurfaceMesh,
        vertex_position: SurfaceMesh.VertexData(Vec3f),
        face_triangle_uvs: SurfaceMesh.FaceData(TriangleUVs),
        face_distortions: [][3]Mat2f,
        face_areas: []f32,
        out_area_distortion: ?*SurfaceMesh.FaceData(Vec3f),
        out_angle_distortion: ?*SurfaceMesh.FaceData(Vec3f),

        pub fn run(task: *@This(), face: SurfaceMesh.Face) void {
            task.face_distortions[face.index] = computeFaceDistortions(
                task.sm,
                face,
                task.vertex_position,
                task.face_triangle_uvs,
                task.out_area_distortion,
                task.out_angle_distortion,
            );
            const verts = faceVertices(task.sm, face);
            task.face_areas[face.index] = geometry_utils.triangleArea(
                task.vertex_position.value(verts[0]),
                task.vertex_position.value(verts[1]),
                task.vertex_position.value(verts[2]),
            );
        }
    };

    const face_task_runner = try SurfaceMesh.ParallelFaceTaskRunner.init(sm);
    try face_task_runner.run(ComputeFaceDistortionTask{
        .sm = sm,
        .vertex_position = vertex_position,
        .face_triangle_uvs = face_triangle_uvs,
        .face_distortions = face_distortions,
        .face_areas = face_areas,
        .out_area_distortion = out_area_distortion,
        .out_angle_distortion = out_angle_distortion,
    });

    var variable_indices: std.AutoHashMapUnmanaged(u64, u32) = .empty;
    defer variable_indices.deinit(allocator);
    var original_uvs: std.ArrayList(Vec2f) = .empty;
    defer original_uvs.deinit(allocator);
    var face_it = sm.faceIterator();
    while (face_it.next()) |face| {
        const verts = faceVertices(sm, face);
        const face_uvs = face_triangle_uvs.value(face);
        for (0..3) |patch| {
            const sample_id = face_uvs.samples[patch];
            if (sample_id == invalid_index) continue;

            for (0..3) |corner| {
                const key = uvVariableKey(sample_id, verts[corner]);
                const result = try variable_indices.getOrPut(allocator, key);
                if (!result.found_existing) {
                    result.value_ptr.* = @intCast(original_uvs.items.len);
                    try original_uvs.append(allocator, face_uvs.uvs[patch][corner]);
                }
            }
        }
    }

    const variable_count = original_uvs.items.len;
    const parents = try allocator.alloc(u32, variable_count);
    defer allocator.free(parents);
    for (parents, 0..) |*parent, index| parent.* = @intCast(index);

    face_it = sm.faceIterator();
    while (face_it.next()) |face| {
        if (face_areas[face.index] <= 0) continue;
        const verts = faceVertices(sm, face);
        const face_uvs = face_triangle_uvs.value(face);
        for (0..3) |patch| {
            const sample_id = face_uvs.samples[patch];
            if (sample_id == invalid_index) continue;

            const variable_0 = variable_indices.get(uvVariableKey(sample_id, verts[0])).?;
            const variable_1 = variable_indices.get(uvVariableKey(sample_id, verts[1])).?;
            const variable_2 = variable_indices.get(uvVariableKey(sample_id, verts[2])).?;
            unionRoots(parents, variable_0, variable_1);
            unionRoots(parents, variable_0, variable_2);
        }
    }

    const root_has_anchor = try allocator.alloc(bool, variable_count);
    defer allocator.free(root_has_anchor);
    @memset(root_has_anchor, false);
    const variable_is_anchor = try allocator.alloc(bool, variable_count);
    defer allocator.free(variable_is_anchor);
    @memset(variable_is_anchor, false);
    for (0..variable_count) |index| {
        const root = findRoot(parents, @intCast(index));
        if (!root_has_anchor[root]) {
            root_has_anchor[root] = true;
            variable_is_anchor[index] = true;
        }
    }

    const free_indices = try allocator.alloc(i32, variable_count);
    defer allocator.free(free_indices);
    var free_variable_count: usize = 0;
    for (variable_is_anchor, 0..) |is_anchor, index| {
        if (is_anchor) {
            free_indices[index] = -1;
        } else {
            free_indices[index] = @intCast(free_variable_count);
            free_variable_count += 1;
        }
    }

    var rhs_x: []eigen.Scalar = &.{};
    var rhs_y: []eigen.Scalar = &.{};
    var solution_x: []eigen.Scalar = &.{};
    var solution_y: []eigen.Scalar = &.{};
    defer allocator.free(rhs_x);
    defer allocator.free(rhs_y);
    defer allocator.free(solution_x);
    defer allocator.free(solution_y);

    if (free_variable_count > 0) {
        rhs_x = try allocator.alloc(eigen.Scalar, free_variable_count);
        rhs_y = try allocator.alloc(eigen.Scalar, free_variable_count);
        solution_x = try allocator.alloc(eigen.Scalar, free_variable_count);
        solution_y = try allocator.alloc(eigen.Scalar, free_variable_count);
        @memset(rhs_x, 0);
        @memset(rhs_y, 0);

        var triplets: std.ArrayList(eigen.SparseMatrix.Triplet) = .empty;
        defer triplets.deinit(allocator);

        const triplet_capacity = try std.math.mul(usize, sm.nbCells(.face), 36);
        try triplets.ensureTotalCapacity(allocator, triplet_capacity);
        face_it = sm.faceIterator();
        while (face_it.next()) |face| {
            const verts = faceVertices(sm, face);
            const face_uvs = face_triangle_uvs.value(face);
            const area = face_areas[face.index];
            if (area <= 0) continue;

            for (0..3) |patch| {
                const sample_id = face_uvs.samples[patch];
                if (sample_id == invalid_index) continue;

                const distortion = face_distortions[face.index][patch];
                const variables = [3]u32{
                    variable_indices.get(uvVariableKey(sample_id, verts[0])).?,
                    variable_indices.get(uvVariableKey(sample_id, verts[1])).?,
                    variable_indices.get(uvVariableKey(sample_id, verts[2])).?,
                };
                const weight: eigen.Scalar = @floatCast(area);
                for (0..3) |edge| {
                    const next = (edge + 1) % 3;
                    const variable_i = variables[edge];
                    const variable_j = variables[next];
                    const free_i = free_indices[variable_i];
                    const free_j = free_indices[variable_j];
                    const delta = mat.mulVec(
                        distortion,
                        vec.sub(face_uvs.uvs[patch][next], face_uvs.uvs[patch][edge]),
                    );

                    if (free_i >= 0) {
                        const row_i: i32 = free_i;

                        try triplets.append(allocator, .{ .row = row_i, .col = row_i, .value = weight });
                        rhs_x[@intCast(row_i)] -= weight * @as(eigen.Scalar, delta[0]);
                        rhs_y[@intCast(row_i)] -= weight * @as(eigen.Scalar, delta[1]);
                        if (free_j < 0) {
                            // Si j est une ancre, son UV connue passe dans le second membre :
                            // -w*X_j se déplace à droite et devient +w*X_j.
                            const anchor_uv = original_uvs.items[variable_j];
                            rhs_x[@intCast(row_i)] += weight * @as(eigen.Scalar, anchor_uv[0]);
                            rhs_y[@intCast(row_i)] += weight * @as(eigen.Scalar, anchor_uv[1]);
                        }
                    }

                    if (free_j >= 0) {
                        const row_j: i32 = free_j;

                        try triplets.append(allocator, .{ .row = row_j, .col = row_j, .value = weight });
                        rhs_x[@intCast(row_j)] += weight * @as(eigen.Scalar, delta[0]);
                        rhs_y[@intCast(row_j)] += weight * @as(eigen.Scalar, delta[1]);
                        if (free_i < 0) {
                            // Même traitement de la valeur connue lorsqu'i est l'ancre.
                            const anchor_uv = original_uvs.items[variable_i];
                            rhs_x[@intCast(row_j)] += weight * @as(eigen.Scalar, anchor_uv[0]);
                            rhs_y[@intCast(row_j)] += weight * @as(eigen.Scalar, anchor_uv[1]);
                        }
                    }

                    if (free_i >= 0 and free_j >= 0) {
                        const row_i: i32 = free_i;
                        const row_j: i32 = free_j;
                        try triplets.append(allocator, .{ .row = row_i, .col = row_j, .value = -weight });
                        try triplets.append(allocator, .{ .row = row_j, .col = row_i, .value = -weight });
                    }
                }
            }
        }

        var matrix: eigen.SparseMatrix = .initFromTriplets(
            @intCast(free_variable_count),
            @intCast(free_variable_count),
            triplets.items,
        );
        defer matrix.deinit();
        var factorized_matrix: eigen.FactorizedSparseMatrix = .init(matrix, @intCast(free_variable_count));
        defer factorized_matrix.deinit();
        factorized_matrix.solve(rhs_x, solution_x);
        factorized_matrix.solve(rhs_y, solution_y);
    }

    face_it = sm.faceIterator();
    while (face_it.next()) |face| {
        const verts = faceVertices(sm, face);
        const face_uvs = face_triangle_uvs.value(face);
        var corrected_uvs = face_uvs.uvs;
        for (0..3) |patch| {
            const sample_id = face_uvs.samples[patch];
            if (sample_id == invalid_index) continue;
            for (0..3) |corner| {
                const variable_index = variable_indices.get(uvVariableKey(sample_id, verts[corner])).?;
                const free_index = free_indices[variable_index];
                if (free_index >= 0) {
                    corrected_uvs[patch][corner] = .{
                        @floatCast(solution_x[@intCast(free_index)]),
                        @floatCast(solution_y[@intCast(free_index)]),
                    };
                } else {
                    corrected_uvs[patch][corner] = original_uvs.items[variable_index];
                }
            }
        }
        out_corrected_uvs.valuePtr(face).* = corrected_uvs;
    }
}
