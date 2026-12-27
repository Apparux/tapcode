#version 460 core
// 紗的光照。每一格（一個經緯交點）只存三件事：緯線的顏色、經線的顏色、誰在上面以及這條紗往前往後還浮幾格。
// 圓度、起伏、捻度、絲光、皺褶與陰影都在這裡逐點算出來，所以放大多少都看得到紗，不是貼圖。
#include <flutter/runtime_effect.glsl>
precision highp float;

uniform vec2 uGrid;   // 整塊布的經線數、緯線數
uniform vec2 uSheet;  // 這張格子圖從第幾條緯線開始、共幾條
uniform vec2 uOrigin; // 布的左上角在畫布上的位置
uniform float uThread; // 一條紗在畫布上多寬
uniform float uPixel;  // 一個實際像素在畫布上多寬（取樣用）
uniform float uDark;
uniform vec2 uInsert; // 原處展開時插進來的那一段：結束的緯線、長度（雜訊照插入前的位置取，展開時布不會閃動）
uniform vec3 uTouch;  // 手指的位置（以紗計）與強度
uniform vec4 uKeep;   // 保留原色的範圍（左、上、右、下，以紗計）
uniform float uFade;  // 其餘部分褪色多少
uniform vec3 uLinen;
uniform sampler2D uCells;

out vec4 fragColor;

float h1(vec2 p) {
  p = fract(p * vec2(0.1031, 0.1030));
  p += dot(p, p.yx + 33.33);
  return fract((p.x + p.y) * p.x);
}

float vn(vec2 p) {
  vec2 i = floor(p), f = fract(p);
  f = f * f * (3.0 - 2.0 * f);
  return mix(mix(h1(i), h1(i + vec2(1.0, 0.0)), f.x), mix(h1(i + vec2(0.0, 1.0)), h1(i + vec2(1.0, 1.0)), f.x), f.y);
}

float fbm(vec2 p) { return vn(p) * 0.55 + vn(p * 2.1 + 7.0) * 0.3 + vn(p * 4.3 + 3.0) * 0.15; }

vec3 cell(vec2 c, float band) {
  return texture(uCells, vec2((c.x + 0.5 + band * uGrid.x) / (uGrid.x * 3.0), (c.y - uSheet.x + 0.5) / uSheet.y)).rgb;
}

vec4 shade(vec2 q) {
  vec2 n = q;
  if (q.y >= uInsert.x) n.y -= uInsert.y;
  // 手織的紗不會是直的
  vec2 p = q + vec2(vn(n * vec2(0.35, 0.06)) - 0.5, vn(n * vec2(0.05, 0.35) + 9.0) - 0.5) * 0.30;
  n += p - q;
  vec2 c = floor(p), f = p - c;
  // 布外的點照樣算完、最後才蓋成透明：有的平台不接受從中間結束
  float inside = step(0.0, c.x) * step(0.0, c.y) * step(c.x, uGrid.x - 1.0) * step(c.y, uGrid.y - 1.0);
  c = clamp(c, vec2(0.0), uGrid - 1.0);
  vec2 nc = floor(n);

  vec3 meta = cell(c, 2.0);
  float up = step(0.5, meta.r);
  float back = floor(meta.g * 4.25 + 0.5), fore = floor(meta.b * 4.25 + 0.5);
  vec2 dir = up > 0.5 ? vec2(1.0, 0.0) : vec2(0.0, 1.0);
  vec3 col = cell(c, up > 0.5 ? 0.0 : 1.0);

  float along = up > 0.5 ? f.x : f.y, across = up > 0.5 ? f.y : f.x;
  float pos = back + along, len = back + fore + 1.0, e = min(pos, len - pos);
  float id = up > 0.5 ? nc.y : nc.x + 371.0;
  float width = 0.53 * (1.0 - 0.13 * exp(-e * 4.5)) * (0.95 + 0.10 * vn(vec2(pos * 0.4 + c.x * 0.1, id * 3.7)));
  float d = (across - 0.5) / width, ad = min(abs(d), 1.0), z = sqrt(1.0 - ad * ad);
  float slope = exp(-e * 3.4) * (pos < len - pos ? -1.0 : 1.0) * mix(0.46, 0.62, uDark);
  float ab = up > 0.5 ? n.x : n.y;
  float twist = sin(6.2832 * (ab * 1.15 + d * 0.42 + h1(vec2(id, 2.0))));
  vec2 n2 = dir * slope + (up > 0.5 ? vec2(0.0, 1.0) : vec2(1.0, 0.0)) * (d * 0.95 + twist * 0.13);
  vec3 N = normalize(vec3(n2, z + 0.28));

  float lum = 1.0 + (h1(vec2(id, up)) - 0.5) * 0.15 + (vn(vec2(ab * 0.22, id * 1.7)) - 0.5) * 0.16 + twist * 0.055
      + (vn(vec2(ab * 5.0, d * 2.5 + id * 9.0)) - 0.5) * 0.13;
  col *= lum;

  // 平常光從左上來；手指放上去時，附近的光跟著手指
  vec2 dv = uTouch.xy - p;
  float near = exp(-dot(dv, dv) / 900.0) * uTouch.z;
  vec3 key = vec3(-0.45, -0.55, 0.75);
  vec3 L = normalize(mix(key, vec3(dv * 0.05, 0.55), near * 0.85));
  float diffuse = max(dot(N, L), 0.0);
  vec3 T = normalize(vec3(dir, -slope * 0.9));
  vec3 H = normalize(L + vec3(0.0, 0.0, 1.0));
  float th = dot(T, H);
  float sheen = pow(max(1.0 - th * th, 0.0), 46.0) * z * smoothstep(0.0, 0.8, e);

  float ao = mix(0.76, 1.0, smoothstep(0.0, 0.42, e)) * mix(0.66, 1.0, z);
  ao = mix(ao, 1.0, 0.40 * (1.0 - uDark));
  float gap = smoothstep(0.90, 1.02, abs(d));
  vec3 o = col * (0.55 + 0.58 * diffuse) * ao + vec3(1.0, 0.97, 0.90) * sheen * (0.03 + 0.05 * step(1.5, len)) * mix(1.0, 0.8, uDark);
  o = mix(o, col * mix(vec3(0.70, 0.61, 0.50), vec3(0.50, 0.45, 0.40), uDark), gap * 0.62);
  o *= mix(vec3(1.0), vec3(1.03, 0.985, 0.93), (1.0 - ao) * 1.6 * (1.0 - uDark));
  o += vec3(1.0, 0.96, 0.88) * sheen * near * 0.42;
  o *= 1.0 + near * 0.10;

  float keep = step(uKeep.x, c.x) * step(c.x, uKeep.z - 1.0) * step(uKeep.y, c.y) * step(c.y, uKeep.w - 1.0);
  // 橫貫的花邊整條一起褪色
  keep *= 1.0 - step(0.1, meta.r) * step(meta.r, 0.9);
  float lm = dot(o, vec3(0.30, 0.59, 0.11));
  o = mix(o, uLinen * (mix(0.50, 0.40, uDark) + mix(0.44, 0.50, uDark) * lm), uFade * (1.0 - keep) * 0.92);

  // 布不是平的：很淺的皺褶
  float m = fbm(n * vec2(0.020, 0.011));
  float mx = fbm((n + vec2(4.0, 0.0)) * vec2(0.020, 0.011)), my = fbm((n + vec2(0.0, 4.0)) * vec2(0.020, 0.011));
  vec3 K = normalize(key);
  o *= 1.0 + clamp((m - mx) * K.x * 2.6 + (m - my) * K.y * 2.6, -0.11, 0.11) + (m - 0.5) * 0.07;
  return vec4(max(o, vec3(0.0)), 1.0) * inside;
}

void main() {
  vec2 q = FlutterFragCoord().xy - uOrigin;
  vec4 s = shade((q + vec2(-0.25, -0.25) * uPixel) / uThread) + shade((q + vec2(0.25, -0.25) * uPixel) / uThread)
      + shade((q + vec2(-0.25, 0.25) * uPixel) / uThread) + shade((q + vec2(0.25, 0.25) * uPixel) / uThread);
  s *= 0.25;
  vec3 rgb = pow(s.rgb / max(s.a, 0.001) * mix(1.09, 1.10, uDark), vec3(0.96));
  fragColor = vec4(min(rgb, vec3(1.0)) * s.a, s.a);
}
