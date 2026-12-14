# Overlapping Patch Parameterization

- **Source:** [`src/modules/SurfaceMeshParameterization.zig`](../../../src/modules/SurfaceMeshParameterization.zig)
- **Model:** [`SurfaceMesh`](../surface-mesh.md) → outputs companion samples [`PointCloud`](../point-cloud.md) (`<name>_param_samples`), dual samples [`SurfaceMesh`](../surface-mesh.md) (`<name>_param_ssm`), and per-face `TriangleUVs`
- **Dependencies:** [`sampling.zig`](sampling.md), [`intrinsic_triangulation.zig`](intrinsic-triangulation.md), [`distance.zig`](distance.md), [`SurfacePoint.zig`](surface-point.md)

> **Architectural note:** Unlike most `zgp` modules that delegate algorithms to standalone files under `src/models/surface/`, the parameterization pipeline currently resides directly inside `ParameterizationData` in [`SurfaceMeshParameterization.zig`](../../../src/modules/SurfaceMeshParameterization.zig).

---

## Overview

`SurfaceMeshParameterization` computes a collection of **overlapping geodesic local UV patches** covering a triangulated [`SurfaceMesh`](../surface-mesh.md) $M$. Each patch is centered on a sample vertex and spans the region covered by its 1-ring of triangles in a coarse dual triangulation of the samples, so every triangle of $M$ receives **3 independent local UV charts** (one per vertex of the enclosing coarse triangle) together with normalized boundary distances suitable for blending.

```mermaid
flowchart TD
    M["Input SurfaceMesh M"] --> S1["Stage 1: generateSamples"]
    S1 -->|"Poisson-disk + snap to vertices"| PC["PointCloud: samples"]
    PC --> IT["ITContext.init + flipToDelaunay"]
    M --> IT
    IT -->|"M_IT (intrinsic Delaunay)"| S2["Stage 2: connectSamples"]
    S2 --> Voro["Multi-source Dijkstra + Voronoi strip tracing"]
    Voro --> Check{"Disk & single-adjacency checks"}
    Check -->|"Invalid"| Repair["Region-disjoint batch repair + updateMultiSourceDijkstra"]
    Repair --> Voro
    Check -->|"Valid"| Dual["Dual samples_surface_mesh + midpoint edge paths"]
    Dual --> S3["Stage 3: parameterizeSamplePatches"]
    S3 -->|"1-ring flood fill on M + tangent lifting on M_IT"| UVs["FaceData: triangle_uvs + triangle_dart"]
```

---

## Stage 1 — Samples Generation (`generateSamples`)

[`ParameterizationData.generateSamples`](../../../src/modules/SurfaceMeshParameterization.zig#L113-L216) creates or clears the companion `PointCloud` (`<name>_param_samples`) and generates sample points on $M$:

1. **Poisson-disk surface sampling**:
   - **Standard mode** (`sampling.poissonDiskSamplePointsOnSurface`): Bridson-style 3D annulus sampling with minimum radius `poisson_radius`, accelerated by the mesh `TrianglesBVH` (`sm_bvh`) and `face_normal`.
   - **Curvature-biased mode** (`sampling.biasedPoissonDiskSamplePointsOnSurface`): uses `|K_gaussian|` (`AvoidanceTransform.abs`) weighted by `vertex_area` across `num_buckets` quantile buckets, `max_valid_candidates`, and optional `hard_reject_threshold` to avoid high-curvature regions when placing samples.
2. **Vertex snapping & deduplication**:
   - Every generated `SurfacePoint` is snapped to a mesh vertex of $M$:
     - `.vertex`: kept as-is.
     - `.edge`: snapped to `vertex(d)` if $t < 0.5$, else `vertex(phi1(d))`.
     - `.face`: snapped to the triangle vertex with largest barycentric coordinate (`bcoords[0..2]`).
   - A `vertices_with_sample` hash set removes any duplicate sample snapping to an already-occupied vertex, guaranteeing a **1-to-1 injection** from `pd.samples` to distinct vertices of $M$.
3. **Inspection attributes**: assigns random RGB colors (`sample_color` in $[0.3, 1.0]^3$) and notifies `PointCloudStore`.

---

## Stage 2 — Samples Triangulation (`connectSamples`)

[`ParameterizationData.connectSamples`](../../../src/modules/SurfaceMeshParameterization.zig#L218-L1423) builds `samples_surface_mesh` ($D$, stored as `<name>_param_ssm`) as the dual of a discrete geodesic Voronoi diagram of the snapped samples, augmented with automatic topological repair and midpoint-routed dual edge paths on $M$.

### 2.1 Intrinsic Delaunay Triangulation (`ITContext` + `flipToDelaunay`)

When `Connect samples` is pressed in [`rightPanel`](../../../src/modules/SurfaceMeshParameterization.zig#L1972-L2013), if `pd.it_ctx == null`, the module constructs [`ITContext`](intrinsic-triangulation.md) from $M$ and runs `it_ctx.flipToDelaunay()`, converting $M$ into an **intrinsic Delaunay triangulation** $M_{IT}$ via edge flips (cached until `surfaceMeshConnectivityUpdated` invalidates `pd.it_ctx`).

**Why use $M_{IT}$ instead of the extrinsic mesh $M$?**
- **No Steiner vertices / identical vertex set**: `flipToDelaunay()` only flips existing edges; it never inserts or removes vertices. Every vertex index in $M_{IT}$ coincides with $M$ ($V(M_{IT}) = V(M)$), and $M_{IT} \cong M$ topologically.
- **Isotropic, better-conditioned shortest paths**: On poorly shaped or anisotropic triangles (long skinny slivers), Dijkstra restricted to extrinsic edges suffers severe metric anisotropy (grid/bias artifacts along skewed edge directions). Intrinsic Delaunay flips eliminate skinny obtuse-opposite-edge configurations, producing graph-geodesic distances that approximate true surface geodesics much more faithfully.
- **Cleaner Voronoi partitions**: More isotropic distances reduce jagged or artificially pinched Voronoi boundaries, preventing spurious topological defects (disconnected cells, multiple adjacencies) before repair is even needed.
- **Non-destructive**: $M$'s extrinsic geometry, vertex coordinates, and rendering connectivity remain untouched.

### 2.2 Discrete Geodesic Voronoi Partition & Strip Tracing

1. **Multi-source Dijkstra** ([`distance.multiSourceDijkstraDistancesAndSources`](distance.md)): computes `closest_source_distance` and `closest_source_vertex` on $M_{IT}$ using `intrinsic_edge_length` as edge weights, seeded with all snapped sample vertices.
2. **Dense region mapping & classification (Step A)**:
   - Assigns each vertex $v \in V(M_{IT})$ a dense region ID $r \in \{0, \dots, N-1\}$ in `__voronoi_region` and tracks each region's primal counts $|V_r|$, monochromatic edges $|E_{rr}|$, 1-label faces $|F_{rrr}|$, and farthest non-sample vertex.
   - Classifies every interior triangle of $M_{IT}$ by its distinct vertex region labels:
     - **1-label** $(r, r, r)$: strictly inside Voronoi region $R_r$.
     - **3-label** $(r_0, r_1, r_2)$: a **Voronoi vertex** (dual triangle of $D$); vertices added to `"voronoi_vertices"`.
     - **2-label** $(2 + 1)$: part of a **Voronoi boundary strip** separating two regions; vertices added to `"voronoi_boundaries"`.
3. **Bichromatic strip tracing (Step B)**:
   - Starts from each of the 3 bichromatic darts `start_d` ($r_0 \to r_1$) of every 3-label face not yet marked in `visited_3label_dart`.
   - Enters across `cur_enter = phi2(start_d)` ($r_1 \to r_0$) and walks across consecutive 2-label faces:
     - In a 2-label face $(r_1, r_0, r_{\text{opp}})$, `r_opp` equals either $r_0$ or $r_1$, leaving one monochromatic edge of length $\ell_{\text{mono}}$ and one opposite bichromatic exit dart `exit_d` ($r_0 \to r_1$).
     - Accumulates the dual Voronoi segment length $\sum \frac{1}{2}\ell_{\text{mono}}$ (the midsegment joining the two bichromatic edge midpoints).
     - Handles $k = 0$ Voronoi edges (two 3-label faces directly sharing a bichromatic edge) uniformly by terminating on the first step.
   - Stops at the opposite 3-label face (`end_dart`, marked in `visited_3label_dart`) or at an open-mesh boundary dart (`end_dart = null`).
   - On open meshes (`nb_boundary_darts > 0`), walks each virtual boundary loop to count connected boundary arcs $R_r \cap \partial M$ (`nb_boundary_arcs`) and trace any boundary-to-boundary 2-label strips (those with zero 3-label endpoints).

### 2.3 Topological Checks (Step C)

Consider the dual/barycentric realization of each region $R_r$ on $M_{IT}$ (cutting bichromatic edges at midpoints, 2-label faces across midsegments, and 3-label faces at barycenters). Because triangles have 3 vertices, each $R_r$ is unconditionally a compact orientable 2-manifold with boundary that deformation-retracts onto its induced primal subcomplex $K_r = (V_r, E_{rr}, F_{rrr})$.

The validation phase enforces:
1. **All vertices reached**: no vertex has `closest_source_vertex == null`.
2. **No closed 2-label loops**: `nb_visited_2label_faces == nb_total_2label_faces` (rules out closed boundary rings or islands without 3-label Voronoi vertices).
3. **Connected regions ($c_r = 1$)**: monochromatic BFS on $M_{IT}$ from each sample vertex must reach all $|V_r|$ vertices of $R_r$.
4. **Disk Euler characteristic**:
   $$\chi(R_r) = |V_r| - |E_{rr}| + |F_{rrr}| = 1$$
   By the classification of compact orientable surfaces with boundary ($\chi = 2c_r - 2g_r - b_r$), $c_r = 1$ and $\chi = 1$ uniquely imply $2g_r + b_r = 1 \implies g_r = 0, b_r = 1$: every $R_r$ is **homeomorphic to a disk**.
5. **Single adjacency (`adjacent_pairs`)**: no unordered pair $\{r_0, r_1\}$ appears on more than one Voronoi edge (forbids multi-edges in $D$).
6. **Valid open-mesh boundary & non-degenerate degree**:
   - `nb_boundary_arcs <= 1` (prevents a region touching $\partial M$ in multiple arcs and creating a non-manifold pinch vertex in $D$).
   - `nb_voronoi_vertices >= 1` (prevents isolated vertices in $D$).
   - `nb_voronoi_edges >= 3` for interior regions (`nb_boundary_arcs == 0`), rejecting degenerate 2-face pillows (3 samples on a sphere).

Together, these satisfy the **Closed Ball Property / Nerve Theorem**: as an abstract 2-manifold, $D$ (`samples_surface_mesh`) is guaranteed to be a valid, manifold **simplicial triangulation homeomorphic to $M$** (matching connected components, orientability, boundary loop count, Euler characteristic, and genus). Note that this guarantees *topological* equivalence of $D$ and $M$, not non-self-intersection of the 3D straight-triangle embedding or strict disjointness of the extrinsic edge paths computed in 2.6.

### 2.4 Automatic Incremental Refinement (Repair Loop)

Whenever validation fails, `connectSamples` iteratively inserts new samples up to `max_added_samples = max(256, initial_nb_samples)` while leaving existing valid Poisson regions intact:

1. **Unreached connected components**: if `has_unreached` occurs in Step A, one vertex per unreached component is seeded immediately (capped by `max_added_samples`) and propagated before proceeding.
2. **Targeted defect candidates** sorted by `(priority, -distance)`:
   - **Priority 1 (Non-disk)**:
     - Unvisited 2-label closed loops: farthest non-sample vertex on each colliding loop.
     - Disconnected regions (`!bfs_visited`): farthest non-sample vertex in the detached component(s) of $R_r$.
     - Multiple boundary arcs (`nb_boundary_arcs > 1`): farthest non-sample boundary vertex of $R_r$ (`farthest_boundary_vertex`).
     - Non-unit Euler characteristic ($\chi \ne 1$): farthest non-sample vertex in $R_r$ (lies on the cut locus, cutting handles/necks cleanly).
   - **Priority 2 (Duplicate adjacency)**: for each pair $\{r_a, r_b\}$ sharing $\ge 2$ strips, selects the strip whose `repair_vertex` (preferring the arc-length `middle_vertex`, falling back to the farthest non-sample vertex on that strip or $R_a \cup R_b$) has maximum `closest_source_distance`.
   - **Priority 3 (Low degree)**: farthest non-sample vertex in regions with `nb_voronoi_vertices == 0` or interior `nb_voronoi_edges < 3`.
3. **Neighbor-excluding region-disjoint batching**:
   - Builds a CSR adjacency graph over Voronoi regions from `adjacent_pairs` and `closed_loop_best`.
   - Iterates sorted candidates and accepts a candidate only if neither `r0` nor `r1` is marked in `region_touched`.
   - Accepting a candidate marks `r0`, `r1`, **all Voronoi-neighboring regions** in the CSR graph, and the regions of all **extrinsic 1-ring neighbors** of `cand.vertex` on $M$ — ensuring a batch never inserts two samples in neighboring regions or on adjacent mesh vertices.
4. **Incremental local Dijkstra** (`distance.updateMultiSourceDijkstraDistancesAndSources`):
   - Seeds the priority queue with only the newly added vertices at distance `0.0`, preserving existing distances/sources and relaxing edges only when `new_distance < vertex_distance[nv]`.
   - By the triangle inequality, updates terminate at the new Voronoi cell boundaries without touching unaffected Poisson cells or orphaning downstream vertices.
5. **Diagnostics**: newly inserted vertices are recorded in `"voronoi_added_samples"`, appended to `pd.samples` with random colors, and flushed via `defer`. If `selected_new_vertices` is empty (e.g., cap reached or mesh too coarse), failing regions are marked in `"voronoi_invalid_regions"` and an error is returned (`VoronoiRegionNotDisk`, `VoronoiRegionMultipleAdjacency`, or `InvalidSamplesSurfaceMesh`).

### 2.5 Dual Connectivity Reconstruction (Step D)

Once Steps A–C succeed:
1. Creates one vertex in `samples_surface_mesh` per sample/region (`ssm_vertex_position`, `ssm_vertex_sample`).
2. Creates one triangular face per 3-label face of $M_{IT}$ via `addUnboundedFace(3)`, recording a 1-to-1 dart map `it_dart_to_ssm_dart`.
3. Sews neighboring dual triangles directly via `ssm.phi2Sew(ssm_d0, ssm_d1)` using each `VoronoiEdge`'s `(start_dart, end_dart)` pair (guaranteed opposite orientations $r_0 \to r_1$ and $r_1 \to r_0$ by Step B). Calls `ssm.close()` if any open boundary edges (`end_dart == null`) exist.
4. Calls `initCells(.vertex)`, `initCells(.edge)`, `initCells(.face)` (preserving the CW-most interior representative dart invariant on boundary vertices) and runs `ssm.checkIntegrity()` in debug builds.

### 2.6 Dual Edge Paths via Region Boundaries (Step E)

For each edge `ssm_edge` of $D$ (oriented along `ssm.dart(ssm_edge)` from `start_v` in region $r_{\text{start}}$ to `end_v` in region $r_{\text{end}}$), its path on the **extrinsic** mesh $M$ (`pd.ssm_edge_path`) is routed through the Voronoi edge's `middle_vertex` $m$:

1. **`middle_vertex` selection** (from Step B): picks the bichromatic edge along the Voronoi strip whose cumulative midsegment length is closest to $\frac{1}{2}\sum \frac{1}{2}\ell_{\text{mono}}$, preferring an endpoint strictly interior to the strip (not on a 3-label face and not a sample vertex), breaking ties by smaller `closest_source_distance`. Routing through $m$ forces the path across the Voronoi interface instead of collapsing onto adjacent dual edges in degenerate collinear/narrow configurations.
2. **3-tier soft region penalty** (`ShortestEdgePathContext.shortestEdgePathBetweenVerticesWeighted` with `RegionBiasWeight`):
   - Computes `path1` ($start\_v \leadsto m$) preferring $r_{\text{start}}$ (`1.0x`), then $r_{\text{end}}$ (`10.0x`), then other regions (`1000.0x`), and `path2` ($m \leadsto end\_v$) preferring $r_{\text{end}}$ (`1.0x`), then $r_{\text{start}}$ (`10.0x`), then other regions (`1000.0x`), with endpoints always penalized at `1.0x`.
   - Soft penalties keep paths within $R_{r_{\text{start}}} \cup R_{r_{\text{end}}}$ whenever possible without ever failing if intrinsic edge flips caused a region to be disconnected on the extrinsic 1-skeleton.
3. **Loop-erased splice**: locates the first vertex of `path1` that appears in `path2` (`path2_vertex_offset`) and splices `path1[0..i] ++ path2[j..]`, removing any hairpin/backtrack around $m$ so the final edge path is strictly simple. All path edges are added to the `"shortest_paths"` `EdgeSet`.

---

## Stage 3 — 1-Ring Patch Parameterization (`parameterizeSamplePatches`)

[`ParameterizationData.parameterizeSamplePatches`](../../../src/modules/SurfaceMeshParameterization.zig#L1425-L1732) assigns 3 local UV coordinates and boundary distances to every triangle of $M$ (`triangle_uvs: FaceData(TriangleUVs)`), indexed consistently via a canonical dart `triangle_dart` per face.

### 3.1 Overlapping 1-Ring Patch Extraction

For each sample vertex `ssm_v` in `samples_surface_mesh` (mapping to `origin_v` on $M$):
1. **Boundary edges**: iterates `ssm.vertexDartIterator(ssm.dart(ssm_v))` and collects the extrinsic edges of `ssm_edge_path` for every opposite edge `phi1(d)` in `ssm_v`'s 1-ring triangles into `patch_boundary_edge_indices` and `patch_boundary_segments`.
2. **Face flood fill on $M$**: starts from all faces incident to `origin_v` and flood-fills across $M$ without crossing edges in `patch_boundary_edge_indices`.
   - Collects all patch faces (`patch_faces`) and patch vertices (`patch_vertex_indices_set`, later removing `origin_v`).
   - Calls `tri_uvs.registerSample(sample)` on each visited face (a face belonging to $> 3$ patches or visited twice in the same patch is flagged in `"problematic_faces"` / `"problematic_vertices"`).

### 3.2 Local 2D Tangent-Frame Lifting on $M_{IT}$

Starting from `origin_v` at $\text{uv}(origin\_v) = (0, 0)$, a Dijkstra shortest-path tree (`DartQueue` ordered by cumulative `intrinsic_edge_length`) expands across $M_{IT}$:

1. **Cone-angle normalization**: at any vertex $v$ with extrinsic cone angle sum $\Theta(v) = \sum_{c \ni v} \alpha_c$ (`extrinsic_vertex_angle_sum`), signpost angles $\alpha(d)$ stored in `intrinsic_halfedge_extrinsic_sp_angle` are scaled to $[0, 2\pi)$:
   $$\theta_{\text{scaled}}(d) = \frac{\alpha(d)}{\Theta(v)} \cdot 2\pi$$
   For `origin_v`, $\theta_{\text{scaled}}(d) = 0$ aligns the patch $+X$ axis with `sm.dart(origin_v)`.
2. **2D coordinate lifting**: when dart `d_info` reaches a new vertex `pointed_v` from $v$ along intrinsic edge length $\ell$ at global patch angle $\phi$:
   $$\text{uv}(\text{pointed\_v}) = \text{uv}(v) + \ell \begin{pmatrix} \cos\phi \\ \sin\phi \end{pmatrix}$$
   If `pointed_v` belongs to `patch_vertex_indices_set`, its UV is stored in `current_patch_uv` and it is removed from the set; expansion terminates as soon as `patch_vertex_indices_set` becomes empty.
3. **Discrete parallel transport across intrinsic edges**: when expanding from `pointed_v` along outgoing dart `out_d` with incoming opposite dart `phi2(d_info.dart)`:
   $$\Delta a = \theta_{\text{scaled}}(\text{out\_d}) - \theta_{\text{scaled}}(\phi_2(\text{d\_info.dart})), \qquad \phi_{\text{out}} = (\phi + \Delta a + \pi) \bmod 2\pi$$

### 3.3 Why Lift on the Intrinsic Delaunay Triangulation?

- **Closer to true logarithmic map / lower UV distortion**: Extrinsic mesh edges can zig-zag heavily across skewed triangles, causing Dijkstra paths to overestimate geodesic distances and bend artificially. Paths on $M_{IT}$ follow straighter trajectories, keeping radial lengths and angular placement in 2D closer to the exponential/logarithmic map.
- **Fewer hops, less parallel-transport drift**: On meshes with discrete Gaussian curvature, every intermediate vertex along a path applies cone-angle scaling $\frac{2\pi}{\Theta(v)}$. Intrinsic Delaunay edges shortcut across flat/anisotropic regions in fewer hops, reducing accumulated angular drift across the 1-ring patch.
- **Ready-made signpost frame**: `ITContext` maintains `intrinsic_edge_length`, `intrinsic_halfedge_extrinsic_sp_angle`, and `extrinsic_vertex_angle_sum` incrementally during Delaunay flips while keeping vertex indices identical to $M$, so 2D lifting works directly on $M$'s patch vertices with zero coordinate re-indexing.

### 3.4 Boundary Distance, Re-Centering & Interactive Inspection

1. **Boundary distance in UV space**: for each vertex $v \in \text{patch\_vertices}$, computes its Euclidean distance in 2D UV space to all `patch_boundary_segments` via `geometry_utils.squaredDistanceSegmentPoint`.
2. **Re-centering & normalization**: finds the patch vertex `farthest_v` with maximum boundary distance $d_{\max}$, shifts all patch UVs by $-\text{uv}(\text{farthest\_v})$ so the patch origin lies at the interior-most vertex, and normalizes `distance_to_boundary` by $1 / d_{\max}$ (so $1$ at the center and $0$ on the patch boundary).
3. **Write-back**: stores each face's 3 corner UVs and boundary distances into the matching slot of `triangle_uvs` in `triangle_dart` order (`v0`, `v1`, `v2`).
4. **Display UVs UI**: in [`rightPanel`](../../../src/modules/SurfaceMeshParameterization.zig#L2036-L2097), selecting a `VertexSet` on `samples_surface_mesh` copies the corresponding patch's `uvs` and `distance_to_boundary` into `pd.surface_mesh` vertex attributes `"vertex_uv"` (`Vec2f`) and `"vertex_boundary_dist"` (`f32`) for rendering.

---

## Models, Attributes & CellSets Created

| Target | Kind | Name | Type | Populated In |
|---|---|---|---|---|
| Companion `PointCloud` | Model | `<name>_param_samples` | `PointCloud` | `generateSamples` (+ `connectSamples` repair) |
| `pd.samples` | `PointData` | `surface_point` | `SurfacePoint` | `generateSamples`, `connectSamples` |
| `pd.samples` | `PointData` | `color` | `Vec3f` | `generateSamples`, `connectSamples` |
| Companion `SurfaceMesh` | Model | `<name>_param_ssm` | `SurfaceMesh` | `connectSamples` |
| `samples_surface_mesh` | `VertexData` | `sample` | `PointCloud.Point` | `connectSamples` |
| `samples_surface_mesh` | `EdgeData` | `edge_path` | `ArrayList(Dart)` | `connectSamples` |
| `pd.surface_mesh` | `VertexData` | `closest_source_distance` | `f32` | `connectSamples` |
| `pd.surface_mesh` | `VertexData` | `closest_source_vertex` | `?Vertex` | `connectSamples` |
| `pd.surface_mesh` | `VertexData` | `closest_source_color` | `Vec3f` | `connectSamples` |
| `pd.surface_mesh` | `VertexSet` | `voronoi_vertices`, `voronoi_boundaries`, `voronoi_invalid_regions`, `voronoi_added_samples` | `VertexSet` | `connectSamples` |
| `pd.surface_mesh` | `EdgeSet` | `shortest_paths` | `EdgeSet` | `connectSamples` |
| `pd.surface_mesh` | `FaceData` | `triangle_dart` | `Dart` | `parameterizeSamplePatches` |
| `pd.surface_mesh` | `FaceData` | `triangle_uvs` | `TriangleUVs` | `parameterizeSamplePatches` |
| `pd.surface_mesh` | `FaceSet` / `VertexSet` | `problematic_faces`, `problematic_vertices` | `CellSet` | `parameterizeSamplePatches` |
| `pd.surface_mesh` | `VertexData` | `vertex_uv`, `vertex_boundary_dist` | `Vec2f` / `f32` | `rightPanel` ("Display UVs") |

---

## Notes & Assumptions

- Requires a **triangulated** input `SurfaceMesh` with `std` `vertex_position`, `face_normal`, `edge_length`, `corner_angle`, and initialized `TrianglesBVH`.
- `pd.it_ctx` is lazily built once on `Connect samples` and automatically destroyed on `surfaceMeshConnectivityUpdated`.
- While `connectSamples` supports open-mesh boundaries (counting `nb_boundary_arcs`, closing `samples_surface_mesh`, and checking `nb_boundary_arcs <= 1`), the face flood fill in `parameterizeSamplePatches` currently accesses `face(phi2(d))` without an `isBoundaryDart` guard and assumes a closed mesh.
