# Surface Sampling

- **Source:** [`src/models/surface/sampling.zig`](../../../src/models/surface/sampling.zig)
- **Model:** [`SurfaceMesh`](../surface-mesh.md) → outputs a [`PointCloud`](../point-cloud.md)
- **Exposed by:** [`SurfaceMeshSampling`](../../../src/modules/SurfaceMeshSampling.zig), [`SurfaceMeshParameterization`](../../../src/modules/SurfaceMeshParameterization.zig)

---

## Overview

Samples points on a triangulated `SurfaceMesh` into a `PointCloud` (recording both 3D positions and intrinsic [`SurfacePoint`](surface-point.md)s) via area-weighted uniform sampling, standard Bridson-style 3D Poisson-disk sampling, or avoidance-biased Bridson Poisson-disk sampling.

## Key Types & Entry Points

- `AvoidanceTransform` (`identity`, `abs`, `inverted`) — Controls how a read-only per-vertex scalar field is mapped prior to dynamic `[0, 1]` min-max normalization.
- `AvoidanceBiasConfig` — Configures `biasedPoissonDiskSamplePointsOnSurface` (`avoidance: SurfaceMesh.VertexData(f32)`, `transform`, optional `vertex_area` for area-weighted quantile buckets, `num_buckets`, `max_valid_candidates`, `max_attempts`, `fast_accept_threshold`, `hard_reject_threshold`).
- `uniformlySamplePointsOnSurface(random, sm, vertex_position, face_area, pc, sample_position, sample_surface_point, nb_points)` — Selects triangles with probability proportional to `face_area` and samples uniform barycentric points.
- `sampleBoundaryLoops(allocator, sm, vertex_position, pc, sample_position, sample_surface_point, poisson_radius)` — Samples every open boundary loop of `sm` into `pc` as vertex-snapped `SurfacePoint`s, always pinning sharp corners (turning angle $> 30^\circ$) and subdividing arcs at spacing $\le 1.2 \cdot \text{poisson\_radius}$ (minimum 3 samples on corner-free closed loops).
- `poissonDiskSamplePointsOnSurface(allocator, random, sm, sm_bvh, vertex_position, face_normal, pc, sample_position, sample_surface_point, poisson_radius)` — Generates well-spaced samples using tangent-plane annulus proposals (`[r, 2r]`, 20 attempts per active point) projected onto `TrianglesBVH` and accelerated by a 3D hash grid (`cell_size = r / sqrt(3)` using `@floor` coordinates with 5×5×5 neighborhood checks). Pre-existing points in `pc` (such as boundary samples from `sampleBoundaryLoops`) are registered in the spatial grid and active list prior to interior expansion.
- `biasedPoissonDiskSamplePointsOnSurface(..., config)` — Extends Bridson sampling with a generic scalar avoidance field (also honoring any pre-seeded points in `pc`):
  - Normalizes the read-only vertex field dynamically to `[0, 1]` (`transform` applied per vertex before normalization and barycentric interpolation).
  - Computes quantile bucket thresholds (optionally weighted by `vertex_area`), collapsing degenerate/constant fields to a single bucket.
  - Places a single initial seed preferring bucket 0 (respecting `hard_reject_threshold`).
  - Expands from the lowest non-empty bucket, evaluating up to `max_valid_candidates` grid-valid annulus proposals (with fast-accept at `<= fast_accept_threshold` and pre-grid rejection above `hard_reject_threshold`).

## Notes & Assumptions

- If `pc` is non-empty when calling `poissonDiskSamplePointsOnSurface` or `biasedPoissonDiskSamplePointsOnSurface`, pre-existing points are used as initial grid/active seeds instead of generating a new random face seed. Assumes triangular faces.
- `poissonDiskSamplePointsOnSurface` and `biasedPoissonDiskSamplePointsOnSurface` assume a single connected component (placing a single initial seed, so disconnected components are not sampled unless reachable within the annulus projection radius).
- `uniformlySamplePointsOnSurface` calls `face_area.data.fillInactive(0.0)` before weighted random indexing so inactive slots in `face_data` are never selected.
- `biasedPoissonDiskSamplePointsOnSurface` iterates vertices via `sm.vertexIterator()` so inactive `DataContainer` slots and non-finite values are ignored.
