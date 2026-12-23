# Scalar Field

- **Source:** [`src/models/surface/scalar_field.zig`](../../../src/models/surface/scalar_field.zig)
- **Model:** [`SurfaceMesh`](../surface-mesh.md)
- **Exposed by:** [`SurfaceMeshScalarField`](../../../src/modules/SurfaceMeshScalarField.zig)

---

## Overview

Provides a reusable within-sphere brush update helper for vertex `f32` scalar fields, supporting configurable radial falloff curves and continuous decay strength. Neighbor traversal reuses a caller-owned `WithinSphereSelectionContext` ([`selection.zig`](selection.md)) to avoid repeated allocations during interactive editing.

## Key Types & Entry Points

- `DecayProfile` (`enum { constant, power, smooth, gaussian }`):
  - `constant`: $1$
  - `power`: $(1 - t)^d$ (linear when $d = 1$, steeper for $d > 1$, flatter for $0 < d < 1$)
  - `smooth`: $(1 - 3t^2 + 2t^3)^d$ ($C^1$ smoothstep falloff, exponentiated by $d$)
  - `gaussian`: $\exp(-d \cdot t^2)$
  where $t = \text{clamp}(\text{distance} / \text{radius}, 0, 1)$ and $d = \max(\text{decay}, 0)$.
- `falloffWeight(distance, radius, profile, decay) f32` — Computes the normalized brush weight in $[0, 1]$. Returns `1.0` when `distance <= 0.0` (or when `decay == 0.0` for points inside the sphere), and `0.0` when `radius <= 0.0` or `distance > radius`.
- `addWithinSphereAroundVertex(sel_ctx, center_vertex, radius, delta, profile, decay, scalar_field)` — Collects vertices inside the Euclidean sphere around `center_vertex` via `sel_ctx.cellsWithinSphereAroundVertex` and adds `delta * falloffWeight(...)` to each vertex (pass a negative `delta` to decrease values).

## Notes & Assumptions

- Requires an initialized `WithinSphereSelectionContext` (`assert(sel_ctx.initialized)`) matching the target `SurfaceMesh` and `vertex_position`; [`SurfaceMeshScalarField`](../../../src/modules/SurfaceMeshScalarField.zig) maintains one lazily initialized context per mesh and resets it on connectivity updates or when `vertex_position` is cleared.
- Pure model-layer helper with no UI or OpenGL dependencies.
- Unit-tested via `zig build test` (imported from [`src/main.zig`](../../../src/main.zig)).
