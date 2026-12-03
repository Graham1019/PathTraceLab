# Path estimators

All directions are unit vectors pointing away from the shading point. Diffuse RGB reflectance is divided by π. A cosine-weighted sample returns the continuous throughput factor f |n·wi| / p. Geometric normals preserve winding and BSDF frames face the incident medium. Color is linear RGB. Only camera jitter uses dimensions 0 and 1. Bounce b owns dimensions 2+8b through 9+8b for light selection, light coordinates, BSDF coordinates, event selection, roulette, and a reserve.

A rectangle is exactly two emissive triangles. Only its winding front emits. Each explicit light sample picks one rectangle uniformly, then a point uniformly over its area. Its solid-angle density is (1 / lightCount) × distance² / (area × cosLight). The estimator multiplies the BSDF, incident radiance and surface cosine, then divides by that density. Visibility uses offsets on both ends of the segment.

| Mode | At a non-delta scatter | On a subsequent emitter hit |
|---|---|---|
| BSDF | Sample the BSDF | Add full radiance |
| NEE | Sample a point on a light and continue with the BSDF | Suppress emission from registered lights that the previous scatter could sample |
| MIS | Weight the light sample by pLight² / (pLight² + pBsdf²) | Weight registered emitters by pBsdf² / (pBsdf² + pLight²) |

Camera hits and delta chains see full emission. The environment is evaluated on escape and has no explicit sampling technique. A depth of N permits N scattering events; the following segment can still hit emission. Every reflective vertex where the depth limit stops scattering increments depthLimits. This truncates transport. After the fourth scatter, roulette uses maxComponent(beta) times the cumulative eta correction, bounded to [0.05,0.95] and divides surviving throughput by that probability.

## Tests

Run the transport_lambert and transport_mis executables, then `python3 tests/transport_mutations.py`. For two differently powered adjacent lights, the independent area-domain midpoint quadrature equals 2.18605. Each mode uses 4 seeds × 16,384 samples on a fixed receiving point. On macOS arm64 the BSDF, NEE and MIS means were 2.18829, 2.19200 and 2.18768 with standard errors 0.01056, 0.00384 and 0.00343. The reference criterion is 5.5 estimated standard errors plus a 0.1% numerical margin. The test also checks zero-depth scattering, direct visibility and backside emission.

The mutation script compiles three temporary copies of the production integrator and requires the same mean check to reject each one. Omitting the light PMF gave 1.09600, keeping the BSDF emitter hit at full weight gave 3.96473, and using an area PDF as a directional PDF gave 6.10406. Temporary sources and executables are removed automatically.

Independent implementation informed by the light sampling, path throughput, and roulette discussions in [PBRT 4e, A Better Path Tracer](https://pbr-book.org/4ed/Light_Transport_I_Surface_Reflection/A_Better_Path_Tracer) and sample-coordinate discussion in [Independent Sampler](https://pbr-book.org/4ed/Sampling_and_Reconstruction/Independent_Sampler).
