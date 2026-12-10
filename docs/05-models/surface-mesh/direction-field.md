# Direction Field

- **Source:** [`src/models/surface/direction_field.zig`](../../../src/models/surface/direction_field.zig)
- **Model:** [`SurfaceMesh`](../surface-mesh.md)
- **Exposed by:** [`SurfaceMeshDirectionField`](../../../src/modules/SurfaceMeshDirectionField.zig)

---

## Overview

Implements an interactive **intrinsic smooth 1-direction tangent field** solver (`SmoothDirectionFieldContext`) on an intrinsic Delaunay triangulation ([`ITContext`](intrinsic-triangulation.md)), plus face-based singularity detection for 3D vertex vector fields.

By encoding tangent vectors in each vertex's intrinsic tangent space as 2D vectors `(cos θ, sin θ)` via the complex-to-real isomorphism $a + ib \leftrightarrow \begin{pmatrix} a & -b \\ b & a \end{pmatrix}$, the solver builds a real symmetric positive-definite $2|V| \times 2|V|$ system for either the regularized connection Laplacian ($L + \frac{\varepsilon}{\bar{A}} M$) or connection bi-Laplacian ($L M^{-1} L + \frac{\varepsilon}{\bar{A}^2} M$). The system is sparse-Cholesky prefactored once; each anchor vertex computes a single Green's function column via one sparse back-solve, and a small $2k \times 2k$ dense Schur complement is solved on anchor angle changes.

## Key Types & Entry Points

- `SmoothDirectionFieldContext`:
  - `Operator` (`enum { laplacian, bilaplacian }`) — Selects between 1-ring connection Laplacian and 2-ring connection bi-Laplacian regularization.
  - `Anchor` (`vertex`, `dense_idx`, `angle`, `green_fn`) — Constrained vertex target angle in radians $[0, 2\pi)$ and its cached Green's function slice.
  - `init(allocator, it_ctx, operator)` / `deinit()` — Indexes active vertices (`__sdf_vertex_index`), computes intrinsic barycentric vertex areas, queries `isBoundaryVertex` in $O(1)$ to normalize vertex fans ($[0, \pi]$ on boundary vs. $[0, 2\pi)$ on interior), assembles complex $2\times 2$ blocks (`std.math.Complex(f64)`) over intrinsic edges using [`laplacian.edgeCotanWeight`](laplacian.md), and prefactors the $2|V| \times 2|V|$ sparse SPD matrix with `eigen.FactorizedSparseMatrix` (`SimplicialLDLT`).
  - `hasAnchor(vertex)` / `setAnchor(vertex, angle_rad)` / `removeAnchor(vertex)` / `clearAnchors()` — Upserts or removes constrained vertices in radians $[0, 2\pi)$. Adding a new anchor performs 1 sparse back-solve; rotating or removing an anchor performs 0 sparse solves.
  - `solveRaw(out_angles)` / `solve(out_angles)` — Builds and dense-LDLT factorizes (`eigen.FactorizedDenseMatrix`) the $2k \times 2k$ Schur matrix only when anchors are added/removed, back-solves $S \mu = b$ when anchor angles change, and reconstructs per-vertex angles in $[0, 2\pi)$ (zeroing angles where magnitude $\le 10^{-12}$).
  - `convertToVectorField(vertex_tangent_basis, angle_field, out_vectors)` — Maps intrinsic angles directly into unit-length 3D tangent vectors using `vertex_tangent_basis` (since both `ITContext` and `vertex_tangent_basis` align with `sm.dart(v)` on all interior and boundary vertices).
- `wrapAngleRad(rad)` — Wraps an angle in radians into $[0, 2\pi)$.
- `detectVectorFieldSingularFaces(sm, face_normal, vertex_vector_field, singular_faces)` — Projects 3D vertex vectors into each face's orthonormal tangent plane and populates `singular_faces` (`SurfaceMesh.FaceSet`) with faces whose wrapped discrete Poincaré–Hopf winding index is non-zero.

## Notes & Assumptions

- Requires a valid [`ITContext`](intrinsic-triangulation.md) without Steiner vertices (Delaunay edge flips only, so vertex indices match `extrinsic_surface_mesh`).
- Block accumulation (`+=`) over intrinsic edges handles multi-edges and self-edges automatically; boundary vertices map their interior fan to $[0, \pi]$ under natural boundary conditions.
- Stores a temporary `__sdf_vertex_index` vertex attribute while `SmoothDirectionFieldContext` is alive.
- [`SurfaceMeshDirectionField`](../../../src/modules/SurfaceMeshDirectionField.zig) also computes scalar-field gradients using [`gradient.zig`](gradient.md) and [`filtering.zig`](filtering.md).
