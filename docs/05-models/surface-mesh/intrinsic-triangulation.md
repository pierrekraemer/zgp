# Intrinsic Triangulation

- **Source:** [`src/models/surface/intrinsic_triangulation.zig`](../../../src/models/surface/intrinsic_triangulation.zig)
- **Model:** [`SurfaceMesh`](../surface-mesh.md)
- **Used by:** [`arap.zig`](arap.md), [`direction_field.zig`](direction-field.md), [`SurfaceMeshDeformation`](../../../src/modules/SurfaceMeshDeformation.zig), [`SurfaceMeshDirectionField`](../../../src/modules/SurfaceMeshDirectionField.zig), [`SurfaceMeshParameterization`](../../../src/modules/SurfaceMeshParameterization.zig)

---

## Overview

Implements a **signpost intrinsic triangulation** engine (`ITContext`) that maintains a cloned combinatorial triangulation (`intrinsic_surface_mesh`) alongside a read-only `extrinsic_surface_mesh`, decoupling connectivity optimization from the 3D embedding. Supports intrinsic Delaunay flipping, Delaunay circumcenter refinement, and Sharp & Crane's FlipOut geodesic shortening.

## Key Types & Entry Points

- `ITContext`:
  - `init` / `deinit` — Clones topology without cell data (`cloneWithoutCellData`) so original vertex indices match the extrinsic mesh, and initializes intrinsic edge lengths, corner angles, face areas, cotan weights, and signpost angles (`intrinsic_halfedge_extrinsic_sp_angle`). Relies on `SurfaceMesh` guaranteeing that `dart(v)` is already the CW-most interior dart on boundary vertices, and skips boundary darts when accumulating `extrinsic_vertex_angle_sum`.
  - `flipEdge` — Performs an intrinsic edge flip updating edge lengths (law of cosines in unfolded diamond), corner angles, areas, cotan weights, and signpost angles (wrapped modulo the vertex's `angle_sum` into `[0, angle_sum)`).
  - `flipToDelaunay` / `flipEdgesToDelaunay` — Flips non-Delaunay intrinsic edges until the intrinsic Delaunay condition holds (with optional callbacks).
  - `normalizedHalfedgeAngle` — Converts a stored intrinsic halfedge signpost angle into a 2D tangent-plane angle in $[0, 2\pi)$: rescales interior vertices $[0, \Theta(v)) \to [0, 2\pi)$ while preserving unscaled intrinsic angles on boundary vertices (when $\Theta(v) \le 2\pi$) so borders and sharp corners match the unscaled 3D Euclidean `vertexTangentBasis`. Used by both [`direction_field.zig`](direction-field.md) and [`SurfaceMeshParameterization`](../../../src/modules/SurfaceMeshParameterization.zig).
  - `refineDelaunay` / `insertIntrinsicTriangleCircumcenter` / `triangleCircumradiusToShortestEdgeRatioSquared` — Intrinsic Delaunay refinement by inserting Steiner vertices at triangle circumcenters.
  - Internal `FlipOutShortestGeodesicContext` (`flipOutShortestGeodesic`) — Shortens a polyline into a geodesic using edge flips.
  - Internal `traceIntrinsicEdgesInIncidenceGraph` — Traces intrinsic edges over the extrinsic mesh into an [`IncidenceGraph`](../incidence-graph.md).

## Notes & Assumptions

- Original extrinsic vertices are never removed and share identical indices between `extrinsic_surface_mesh` and `intrinsic_surface_mesh`; Steiner vertices added during refinement get new vertex indices mapped back via extrinsic [`SurfacePoint`](surface-point.md)s.
- Creates a unique-named `angle_sum` attribute on the extrinsic mesh so multiple `ITContext` instances can coexist.
- Known TODOs in code: boundary path handling in `flipOutShortestGeodesic`, trace trimming/snapping, and replacing `isFinite` guards with exact predicates.
