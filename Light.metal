#include <metal_stdlib>
using namespace metal;

struct U {
  float4 bg;
  float glowI;
  float invRx;
  float invRy;
  float halfW;
  float height;
  float pad0;
  float pad1;
  float pad2;
};

struct VO {
  float4 pos [[position]];
  float2 q;
};

vertex VO v(uint i [[vertex_id]], constant U& u [[buffer(0)]]) {
  constexpr float2 p[3] = { float2(-1.0f, -1.0f), float2(3.0f, -1.0f), float2(-1.0f, 3.0f) };
  VO o;
  o.pos = float4(p[i], 0.0f, 1.0f);
  float dx = p[i].x * u.halfW;
  float dy = (0.5f - p[i].y * 0.5f) * u.height;
  o.q = float2(dx * u.invRx, dy * u.invRy);
  return o;
}

fragment half4 f(VO in [[stage_in]], constant U& u [[buffer(0)]]) {
  float r2 = dot(in.q, in.q);
  half g = half(u.glowI * (fast::exp(-r2) + 0.18f * fast::exp(-fast::sqrt(r2) * 0.45454545f)));
  half a = saturate(g * 3.0h);
  half3 bg = half3(u.bg.rgb);
  half3 glow = (1.0h + g) * a * half3(1.0h, 0.985h, 0.95h);
  return half4(bg * (1.0h - a) + glow, 1.0h);
}
