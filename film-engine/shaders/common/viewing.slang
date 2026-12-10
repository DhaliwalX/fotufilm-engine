// Shared Viewing Stage: Per-Component Affine CIE XYZ Black-Point Compensation (BPC)
// Used identically across Fused Print Display, Unfused Print-to-Linear, and DirectView (spatial prints & VC B&W).
//
// Properties:
// - Per-component affine map in CIE XYZ: X'_body = W_body + (X_body - W_body) * S_xyz,
//   where S_c = (W_body_c - K_d_c) / max(W_body_c - K_s_c, 1e-4) and K_d = K_s * (y_target / Y_Ks).
// - Strictly non-negative for all body values >= K_s (no negative Z channel inversion!).
// - Compensates dye-body black ONLY while preserving physical surface glare pedestal G_xyz
//   so Glossy -> Lustre -> Matte paper glare transitions smoothly without a hard cliff.
// - Strictly identity (zero overhead via uniform branch) when white_xyz_and_strength.w <= 1e-5.

struct ViewingBpcParams {
    float4 white_xyz_and_strength; // xyz = dye-body medium white W_body, w = smooth strength [0..1]
    float4 scale_xyz_and_pad;      // xyz = per-component affine BPC scale S_xyz, w = reserved
    float4 glare_xyz_and_pad;      // xyz = physical surface glare pedestal G_xyz (uncompensated), w = reserved
};

float3 applyViewingBpcXYZ(float3 xyz, ViewingBpcParams bpc)
{
    float strength = clamp(bpc.white_xyz_and_strength.w, 0.0f, 1.0f);
    if (strength <= 1e-5f) {
        return xyz;
    }
    float3 glare  = bpc.glare_xyz_and_pad.xyz;
    float3 wBody  = bpc.white_xyz_and_strength.xyz;
    float3 body   = max(xyz - glare, float3(0.0f));
    float3 mapped = max(wBody + (body - wBody) * bpc.scale_xyz_and_pad.xyz, float3(0.0f));
    return lerp(body, mapped, strength) + glare;
}
