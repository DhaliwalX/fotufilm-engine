// Shared by the three passes that build the RPR3 Tier 1B camera exposure table, the exact Hierarchical
// Multi-Modal Logit-Normal Bayesian inverse in white-balanced camera-linear space (O = C_cam * diag(E_cap)):
//
//   BayesColours.slang   per camera and colour: the passive ceiling and the emission spectrum's fit
//   BayesSolve.slang     per camera, colour, brightness and expert: the posterior spectrum
//   BayesExpose.slang    per film: what its layers get from those spectra
//
// The solve is nearly all of the work and does not depend on the film, so it is kept and another film costs only
// the last pass. The last two run over a range of voxels at a time, for the display to draw in between.
//
//   - Factored covariance: Sigma_m = B^T S_m B + s_m (V^T V + diag(d_tail)) (R <= 16, K = 8), within 0.02 %
//     mean Frobenius error of the full 81x81 one.
//   - Experts run side by side: [numthreads(16, 4, 1)] is 16 expert lanes by 4 voxels.
//   - The modes are read four to a float4 and summed in registers, twelve at a time: phones spill with more.

#include "spectral_math.slang"

struct BayesBuildParams {
    uint   grid_n;          // 33 (or 49)
    uint   albedo_dim;      // 10 (9 passive slices + 1 emission slice)
    uint   expert_count;    // M (14, max 16)
    uint   subspace_rank;   // R (16, max 16)

    uint   off_basis;       // float offset in gPriorBuf: shared_basis [R * 81]
    uint   off_res_cov;     // float offset in gPriorBuf: resV [8 * 81] followed immediately by resDiag [81]
    uint   off_log_pi;      // float offset in gPriorBuf: expert_log_pi [M]
    uint   off_res_scale;   // float offset in gPriorBuf: expert_res_scale [M]

    uint   off_mean;        // float offset in gPriorBuf: coalesced expert_mean [81 * M]
    uint   off_cov_sub;     // float offset in gPriorBuf: coalesced expert_cov_sub [R * R * M]
    float  bma_temp;        // 1.45
    float  jensen_weight;   // 0.5

    float  passive_ceiling; // 0.92
    float  floor_frac;      // 0.004
    float  floor_luminance; // 2.5e-4
    float  emission_span;   // 36.0

    float4 cam_luma_weights; // xyz = luminance weights in white-balanced camera space (sum == 1), w = neutral_gate
    float4 flat_exposure;    // xyz = exact flat neutral (r=1) exposure under film_weights, w = unused
    float4 obs_cam[81];      // xyz = white-balanced camera operator O_cam[c][i] (sum_i O_cam[c][i] == 1), w = O_0+O_1+O_2
    float4 film_weights[81]; // xyz = (scene_illum / sceneY) * film_sens[c] / refDenom[c], w = unused
};

struct BayesRange {
    uint first; // first voxel of this dispatch
    uint count; // voxels in it
    uint pad0;
    uint pad1;
};

static const uint kBands = 81u;
static const uint kMaxR  = 16u;
static const uint kResK  = 8u;
static const uint kMaxM  = 16u;
static const uint kModes = 6u;  // (kMaxR + kResK) / 4
static const uint kIters = 14u;

// A posterior spectrum: 81 logits in +-24 as 16-bit pairs, then its log weight.
static const uint  kPosteriorWords = 42u;
static const float kLogitRange     = 24.0f;

float sigmoidF(float z)
{
    float c = clamp(z, -24.0f, 24.0f);
    return 1.0f / (1.0f + exp(-c));
}

// Analytical 3x3 symmetric positive-definite inverse + log-determinant (Cholesky L*L^T).
bool choleskyInvLogDet3(float a00, float a01, float a02, float a11, float a12, float a22,
                        out float3 invRow0, out float3 invRow1, out float3 invRow2, out float outLogDet)
{
    invRow0 = float3(0.0f);
    invRow1 = float3(0.0f);
    invRow2 = float3(0.0f);
    outLogDet = 50.0f;

    if (a00 <= 1e-24f) return false;
    float l00 = sqrt(a00);
    float invL00 = 1.0f / l00;
    float l10 = a01 * invL00;
    float l20 = a02 * invL00;

    float d11 = a11 - l10 * l10;
    if (d11 <= 1e-24f) return false;
    float l11 = sqrt(d11);
    float invL11 = 1.0f / l11;
    float l21 = (a12 - l20 * l10) * invL11;

    float d22 = a22 - l20 * l20 - l21 * l21;
    if (d22 <= 1e-24f) return false;
    float l22 = sqrt(d22);
    float invL22 = 1.0f / l22;

    outLogDet = 2.0f * (log(l00) + log(l11) + log(l22));

    float m00 = invL00;
    float m10 = -l10 * invL00 * invL11;
    float m11 = invL11;
    float m20 = (l10 * l21 - l20 * l11) * invL00 * invL11 * invL22;
    float m21 = -l21 * invL11 * invL22;
    float m22 = invL22;

    float i00 = m00 * m00 + m10 * m10 + m20 * m20;
    float i01 = m10 * m11 + m20 * m21;
    float i02 = m20 * m22;
    float i11 = m11 * m11 + m21 * m21;
    float i12 = m21 * m22;
    float i22 = m22 * m22;

    invRow0 = float3(i00, i01, i02);
    invRow1 = float3(i01, i11, i12);
    invRow2 = float3(i02, i12, i22);
    return true;
}

// The colour of a table column, with its largest channel 1.
float3 bayesColour(uint face, uint u, uint v, uint gridN)
{
    float a = float(u) / float(gridN - 1u);
    float b = float(v) / float(gridN - 1u);
    if (face == 0u) return float3(1.0f, a, b);
    if (face == 1u) return float3(b, 1.0f, a);
    return float3(a, b, 1.0f);
}

// How far the colour is read as a flat grey: 1 on the neutral axis.
float bayesNeutralGate(float3 qUnit, float gateSigma)
{
    float3 qChroma = qUnit / max(qUnit.x + qUnit.y + qUnit.z, 1e-8f);
    float d = length(qChroma - float3(1.0f / 3.0f)) / max(gateSigma, 1e-4f);
    return exp(-0.5f * d * d);
}

// Whether a voxel below the ceiling needs the experts.
bool bayesNeedsExperts(float yFace, float ceiling, float neutGate)
{
    return yFace > 1e-6f && ceiling > 1e-5f && neutGate <= 1.0f - 1e-6f;
}

// The luminance of a passive slice, which are spaced by the square root of their share of the ceiling.
float bayesSliceLuminance(uint slice, float ceiling, BayesBuildParams p)
{
    float sNorm = float(slice) / float(p.albedo_dim - 2u);
    float frac = max(p.floor_frac, sNorm * sNorm);
    return max(min(frac * ceiling, ceiling), min(p.floor_luminance, 0.5f * ceiling));
}
