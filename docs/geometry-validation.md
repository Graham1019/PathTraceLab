# CPU geometry and acceleration

## Surface and ray conventions

Source geometry uses binary64 coordinates, a right-handed world and outward winding. Triangle normals follow `cross(b-a,c-a)`. The sphere normal points away from its center, including for rays that hit from inside. `frontFace` means the incoming direction has negative dot product with the outward normal. Geometrically tangent hits have `frontFace == false`. Coordinates are in scene units. Primary directions have length one. Intersections use strict open endpoints in the parameterization `origin + t * direction`. Visibility uses the full displacement vector with endpoint parameter one.

The camera takes vertical field of view in degrees. It looks from eye to target, maps increasing image u to camera right and maps increasing image v downward. A sphere uses distance from its center to the ray line for its discriminant and a product-of-roots calculation for its second root. The sphere hit point is reprojected onto the surface. Triangle membership uses a dominant-axis shear and shared directed edge functions. The accepted depth is solved against the triangle plane. The latter convention corrected a measured false secondary intersection at approximately 8.6e-17 scene units in the analytic Lambert test.

Intersections carry per-axis position-error estimates. The estimate for a triangle uses the sum of the magnitudes of the three weighted vertices. A sphere uses the center and reprojected radial vector. Both use a binary64 allowance of 12 machine epsilons. Spawned rays move along the geometric normal by the projected error and round each moved coordinate outward by one ULP. Sampled light endpoints receive a normal offset toward the shading point. Visibility uses the open segment up to just before its far endpoint, while lighting probabilities use the original positions. The offsets are engineering estimates for this geometry kernel. The tested scales and configurations appear below.

## BVH construction and traversal

A primitive belongs to one leaf. The equal-count builder uses a median on the largest centroid extent. The SAH builder evaluates 12 bins on all three axes, compares child and leaf area-weighted costs, and uses equal-count splitting when the candidate partition is unusable. A depth limit of 60 and a leaf target of four bound recursion. The depth limit always retains every remaining primitive in a leaf. Traversal needs at most 61 pending nodes because each split can leave one deferred sibling per ancestor plus the current node. Its fixed array has 61 slots. Children with smaller entry t are processed first. Exact equal-t hits resolve to the smaller source index. Each BVH leaf allows testing at the previous best t with a one-representable-step upper limit. Primitive endpoint rules still apply.

Node visits count AABB tests including culled nodes. Primitive tests count exact ray/shape calls. Elapsed build time measures the constructor including index allocation, bounds preparation and partitioning. Memory counts the index object and the allocated capacities of its final node and index vectors. Temporary construction arrays and the externally owned primitive vector are excluded.

## Checks

From the repository root, the following standalone commands exercise both implementations.

```sh
c++ -std=c++20 -O2 -Wall -Wextra -Wpedantic -Iinclude src/geometry.cpp tests/geometry.cpp -o /tmp/ptgeom-analytic
/tmp/ptgeom-analytic
c++ -std=c++20 -O2 -Wall -Wextra -Wpedantic -Iinclude src/geometry.cpp src/bvh.cpp tests/geometry_bvh.cpp -o /tmp/ptgeom-bvh
/tmp/ptgeom-bvh
```

On macOS arm64, Apple clang 21, both commands passed. Analytic checks cover sphere and triangle hit/miss, t, front/back orientation, camera center and edge, shared depth and open query endpoints. Slab cases cover zero thickness, parallel signed zero, boundary/inside origins and a negative direction. Traversal tests include empty and singleton input, collinear triangles and 25 identical sphere centroids. The offset probe scales its scene by 1e-7, 1 and 1e7, checks near-tangent rays, and retains a neighboring plane at a gap of 1e-10 times the scale. Visibility checks place another primitive before and behind the sampled light.

A mixed scene with 100 spheres and 100 triangles uses an independent MT19937 stream seeded with 73401. All 6,000 finite-interval rays agree on nearest t, point, material, primitive, outward normal, facing, and any-hit. There were 2,123 hits. The table includes one closest query and one visibility query per ray. These timings are one short correctness run on a development machine.

| Acceleration | Exact primitive tests | Box tests | Index bytes | Build ms |
| --- | ---: | ---: | ---: | ---: |
| Brute force | 2,161,765 | 0 | — | — |
| Equal counts | 67,321 | 239,782 | 9,064 | 0.0515 |
| Binned SAH | 51,832 | 224,532 | 17,256 | 0.1079 |

The implementation is original to this project. Algorithmic background comes from [PBRT 4e, Bounding Volume Hierarchies](https://pbr-book.org/4ed/Primitives_and_Intersection_Acceleration/Bounding_Volume_Hierarchies) and [Managing Rounding Error](https://pbr-book.org/4ed/Shapes/Managing_Rounding_Error).
