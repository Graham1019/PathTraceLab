# Materials and scenes

The conductor uses RGB Schlick F0, GGX isotropic D with alpha = roughness², and the product of Smith G1 for incoming and outgoing directions. It samples all half-vector normals with density D(h) |n·h| and converts to a reflected-direction density by division by 4 |wo·h|. A reflected direction below the geometric surface yields a zero contribution, with no retry. Roughness below 0.02 takes the ideal mirror branch. RGB F0 is an engineering approximation. This single-scattering lobe can lose energy through microfacet masking, particularly at high roughness.

Glass uses unpolarized dielectric Fresnel for event selection, including total internal reflection. IOR is 1 in air and 1.5 in the gallery sphere. Its winding and frontFace select the incident and transmitted indices for each interface. Transmitted radiance throughput includes (etaIncident / etaTransmitted)², and roulette multiplies throughput by the cumulative inverse eta-square when estimating survival. Reflection and refraction are discrete events. The continuous direction PDF and Eval both return zero; the sampled event weight already includes its probability. The model assumes disjoint closed air–glass boundaries.

| Scene | Geometry and parameters |
|---|---|
| Cornell | 2.4-unit room, 0.70 × 0.70 ceiling emitter of radiance (17,17,17), two rotated diffuse blocks, neutral floor with 0.74 reflectance |
| Gallery | Three pedestals, tiled floor and colored backdrop strips. Copper F0 (0.95,0.60,0.37), roughness 0.27; clear glass IOR 1.5; silver-gray F0 (0.80,0.83,0.88), roughness 0.49. Two rectangular studio lights |
| Lab | 11 × 11 spheres (radius 0.11 to 0.23) on a raised square platform, five diffuse colors and two rectangular emitters. Every estimator and accelerator uses the same geometry |

The glass tests check Fresnel 0.04 at both normal interfaces, Snell's law from each side, total internal reflection above the critical angle, discrete emitter weighting and closed-sphere transmission. GGX samples are checked against independent directional integrations of energy and PDF mass over the upper hemisphere. macOS arm64 results for the red channel follow.

| roughness | cos(wo) | sampled energy | integrated energy | accepted fraction | integrated PDF |
|---:|---:|---:|---:|---:|---:|
| 0.30 | 0.70 | 0.81845 | 0.81830 | 0.98435 | 0.98400 |
| 0.55 | 1.00 | 0.72725 | 0.72649 | 0.91652 | 0.91617 |
| 0.85 | 0.24 | 0.51547 | 0.51943 | 0.53765 | 0.53957 |

Independent implementation informed by [PBRT 4e, Dielectric BSDF](https://pbr-book.org/4ed/Reflection_Models/Dielectric_BSDF) and [Conductor BRDF](https://pbr-book.org/4ed/Reflection_Models/Conductor_BRDF).

The boundary tests evaluate roughness 0.02 at normal incidence (direction PDF 497,359.197), the immediately smaller representable roughness as a mirror, and opposing directions at cos(theta) = 1e-190. The half-vector uses a scaled norm and Smith factors cancel the matching cosine denominator algebraically. Invalid primary-ray components, roughness and IOR are reported with pixel, sample and bounce.
