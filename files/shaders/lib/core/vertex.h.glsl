#ifndef OPENMW_VERTEX_H_GLSL
#define OPENMW_VERTEX_H_GLSL

// GL ES links only one shader object per stage, so the shared functions are written here instead of being linked in
// from lib/core/vertex.glsl and the lighting files (the OpenMW Android port does the same, in base-changes.patch).
// Multiview (VR) isn't available on GL ES.

#include "lib/material/struct.glsl"

uniform vec2 screenRes;
uniform mat4 projectionMatrix;
uniform Material material;

vec4 modelToView(vec4 pos)
{
    return gl_ModelViewMatrix * pos;
}

vec4 modelToClip(vec4 pos)
{
    return projectionMatrix * modelToView(pos);
}

vec4 viewToClip(vec4 pos)
{
    return projectionMatrix * pos;
}

vec2 clipToScreen(vec4 pos)
{
    return ((pos.xy / pos.w) * 0.5 + 0.5) * screenRes;
}

Material getMaterial()
{
    return material;
}

#include "lib/core/lighting_vertex_impl.glsl"

#endif // OPENMW_VERTEX_H_GLSL
