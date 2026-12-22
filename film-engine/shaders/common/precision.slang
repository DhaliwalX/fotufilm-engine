// 16-bit floats where the target has them. Apple GPUs run half arithmetic at up to twice the rate of
// float and keep more threads resident; WebGPU's core baseline has no f16, so WGSL builds use float.
// compile_slang_shaders.py defines FILM_HALF for the Metal target only.

#pragma once

#ifdef FILM_HALF
typedef half  hfloat;
typedef half2 hfloat2;
typedef half3 hfloat3;
typedef half4 hfloat4;
#else
typedef float  hfloat;
typedef float2 hfloat2;
typedef float3 hfloat3;
typedef float4 hfloat4;
#endif
