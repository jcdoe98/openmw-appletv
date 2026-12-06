#ifndef OPENMW_FRAGMENT_H_GLSL
#define OPENMW_FRAGMENT_H_GLSL

// GL ES links only one shader object per stage, so the shared functions are written here instead of being linked in
// from lib/core/fragment.glsl and the lighting files (the OpenMW Android port does the same, in base-changes.patch).
// Multiview (VR) isn't available on GL ES.

#include "lib/material/struct.glsl"

uniform sampler2D reflectionMap;
uniform Material material;

vec4 sampleReflectionMap(vec2 uv)
{
    return texture2D(reflectionMap, uv);
}

uniform sampler2D lastShader;

vec4 samplerLastShader(vec2 uv)
{
    return texture2D(lastShader, uv);
}

#if @skyBlending
uniform sampler2D sky;

vec3 sampleSkyColor(vec2 uv)
{
    return texture2D(sky, uv).xyz;
}
#endif

uniform highp sampler2D opaqueDepthTex; // highp: GL ES samplers default to lowp (16-bit on Apple), too coarse for depth (as the OpenMW Android port does)
uniform sampler2D opaqueColorTex;

vec4 sampleOpaqueDepthTex(vec2 uv)
{
    return texture2D(opaqueDepthTex, uv);
}

vec4 sampleOpaqueColorTex(vec2 uv)
{
    return texture2D(opaqueColorTex, uv);
}

Material getMaterial()
{
    return material;
}

#include "lib/core/lighting_fragment_impl.glsl"

#endif // OPENMW_FRAGMENT_H_GLSL
