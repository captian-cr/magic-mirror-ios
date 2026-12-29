/**
 * 人脸美颜渲染层 v3（纯本地、WebGL1 多 pass + MediaPipe FaceLandmarker/ImageSegmenter；Android WebView 与 iOS WKWebView 共用）：
 *
 * 在 v2（FCP-BeautyGirl 频率分离思路）之上的 v3 升级（借鉴 Bebebus Live Beauty SDK 的公开公式与素材，MITNC 许可）：
 *   1. 皮肤遮罩：MediaPipe selfie_multiclass 6 类分割模型（face-skin 类别）优先，失败自动回退到 landmark 多边形 + YCbCr 肤色似然
 *   2. 磨皮：四分之一分辨率自引导导向滤波（guided filter: meanI / meanII → a,b → 平滑 a,b）在主 pass 重建 q=a*I+b，
 *      按「纹理脊 / 暗部 / 亮部」门控混合，边缘不糊、背景不碰；再叠微细锐化（回加高频细节）
 *   3. 美妆层：口红（唇外轮廓 − 唇内）、腮红、眼影、眉妆（landmark 遮罩 + 着色），白牙、亮眼保持
 *   4. LUT 调色：64³ LUT PNG（8×8 瓦片）独立末级 pass（三线性采样），强度可调
 *   5. 美白/均匀/红润/清晰 与 瘦脸/大眼/瘦鼻（20×36 网格位移）沿用
 * 所有强度参数 0~1；保护量 featureProtect / skinProtect 默认 1；lut 为 LUT 名（"none" 关闭）。
 */
(() => {
  const S = {
    inited: false,
    getSource: null,
    log: null,
    ready: false,
    loading: null,
    err: "",
    lm: null,          // MediaPipe FaceLandmarker
    seg: null,         // MediaPipe ImageSegmenter
    segErr: "",
    segOn: 0,
    segCanvas: null,
    segCtx: null,
    segImg: null,
    segDirty: false,
    smoothLm: null,
    lastSeenAt: 0,
    params: {
      smoothness: 0, micro: 0, featureProtect: 1, skinProtect: 1,
      lightening: 0, even: 0, redness: 0, teeth: 0, eyeBright: 0, sharpness: 0,
      lipstick: 0, blush: 0, eyeshadow: 0, eyebrow: 0, lens: 0,
      aegyo: 0, eyeliner: 0, contour: 0, highlight: 0,
      slim: 0, eyes: 0, nose: 0, vface: 0, small: 0, cheekbone: 0, chin: 0, forehead: 0, eyeDist: 0, mouthSize: 0, smile: 0,
      lut: "none", lutInt: 0,
    },
    shown: false,
    canvas: null,
    gl: null,
    progMain: null, progBlur: null, progDown: null, progSq: null, progAb: null, progLut: null,
    uMain: {}, uBlur: {}, uDown: {}, uSq: {}, uAb: {}, uLut: {},
    aMainPos: -1, aMainUv: -1, aBlur: -1, aDown: -1, aSq: -1, aAb: -1, aLut: -1,
    vboPos: null, vboUv: null, ibo: null, vboQuad: null,
    meshCols: 20, meshRows: 36, meshN: 0,
    posArr: null, uvArr: null, idxArr: null,
    videoTex: null, maskTex: null, eyeTex: null, makeupTex: null, segTex: null, dummyTex: null,
    mk2Tex: null, mk3Tex: null, hasMk23: false,
    mk2Canvas: null, mk2Ctx: null, mk3Canvas: null, mk3Ctx: null,
    maskCanvas: null, maskCtx: null,
    eyeCanvas: null, eyeCtx: null,
    makeupCanvas: null, makeupCtx: null,
    detCanvas: null, detCtx: null,
    rt: null,
    lutName: "none",
    lutTex: null,
    lutReady: false,
    lutLoading: null,
    lastVideoTime: -1,
    lastDetectAt: 0,
    lastSegAt: 0,
    detectMs: 0,
    segMs: 0,
    faces: 0,
    frames: 0,
    fps: 0, fpsAt: 0,
    renderMs: 0,
    _faceW: 0,
  };

  const FACE_OVAL = [10, 338, 297, 332, 284, 251, 389, 356, 454, 323, 361, 288, 397, 365, 379, 378, 400, 377, 152, 148, 176, 149, 150, 136, 172, 58, 132, 93, 234, 127, 162, 21, 54, 103, 67, 109];
  const EYE_L = [33, 7, 163, 144, 145, 153, 154, 155, 133, 173, 157, 158, 159, 160, 161, 246];
  const EYE_R = [263, 249, 390, 373, 374, 380, 381, 382, 362, 398, 384, 385, 386, 387, 388, 466];
  const BROW_L = [70, 63, 105, 66, 107, 55, 65, 52, 53, 46];
  const BROW_R = [300, 293, 334, 296, 336, 285, 295, 282, 283, 276];
  const LIP_OUT = [61, 185, 40, 39, 37, 0, 267, 269, 270, 409, 291, 375, 321, 405, 314, 17, 84, 181, 91, 146];
  const LIP_IN = [78, 191, 80, 81, 82, 13, 312, 311, 310, 415, 308, 324, 318, 402, 317, 14, 87, 178, 88, 95];
  const IDX_CHEEK_L = 234, IDX_CHEEK_R = 454;
  const IDX_EYE_L_OUT = 33, IDX_EYE_L_IN = 133, IDX_EYE_R_IN = 362, IDX_EYE_R_OUT = 263;
  const IDX_EYE_L_TOP = 159, IDX_EYE_L_BOT = 145, IDX_EYE_R_TOP = 386, IDX_EYE_R_BOT = 374;
  const IDX_NOSE_L = 48, IDX_NOSE_R = 278, IDX_NOSE_TIP = 1;

  const clamp01 = (v) => Math.max(0, Math.min(1, Number(v) || 0));
  const EFFECT_KEYS = ["smoothness", "micro", "lightening", "even", "redness", "teeth", "eyeBright", "sharpness", "lipstick", "blush", "eyeshadow", "eyebrow", "lens", "aegyo", "eyeliner", "contour", "highlight", "slim", "eyes", "nose", "vface", "small", "cheekbone", "chin", "forehead", "eyeDist", "mouthSize", "smile", "lutInt"];

  function anyOn(p) {
    const q = p || S.params;
    let s = 0;
    for (let i = 0; i < EFFECT_KEYS.length; i++) s += q[EFFECT_KEYS[i]] || 0;
    return s > 0.0005;
  }

  // ───────────── GLSL ─────────────
  const MAIN_VS = `
    attribute vec2 aQuad;
    varying vec2 vUv;
    void main() {
      vUv = aQuad;
      gl_Position = vec4(aQuad * 2.0 - 1.0, 0.0, 1.0);
    }`;

  const QUAD_VS = `
    attribute vec2 aQuad;
    varying vec2 vUv;
    void main() {
      vUv = aQuad;
      gl_Position = vec4(aQuad * 2.0 - 1.0, 0.0, 1.0);
    }`;

  const BLUR_FS = `
    precision mediump float;
    varying vec2 vUv;
    uniform sampler2D uTex;
    uniform vec2 uStep;
    void main() {
      vec3 c = texture2D(uTex, vUv).rgb * 0.2042;
      c += (texture2D(uTex, vUv + uStep).rgb + texture2D(uTex, vUv - uStep).rgb) * 0.1802;
      c += (texture2D(uTex, vUv + uStep * 2.0).rgb + texture2D(uTex, vUv - uStep * 2.0).rgb) * 0.1238;
      c += (texture2D(uTex, vUv + uStep * 3.0).rgb + texture2D(uTex, vUv - uStep * 3.0).rgb) * 0.0663;
      c += (texture2D(uTex, vUv + uStep * 4.0).rgb + texture2D(uTex, vUv - uStep * 4.0).rgb) * 0.0276;
      gl_FragColor = vec4(c, 1.0);
    }`;

  const DOWN_FS = `
    precision mediump float;
    varying vec2 vUv;
    uniform sampler2D uTex;
    uniform vec2 uTexel;
    void main() {
      vec3 c = texture2D(uTex, vUv + uTexel * vec2(-0.5, -0.5)).rgb;
      c += texture2D(uTex, vUv + uTexel * vec2(0.5, -0.5)).rgb;
      c += texture2D(uTex, vUv + uTexel * vec2(-0.5, 0.5)).rgb;
      c += texture2D(uTex, vUv + uTexel * vec2(0.5, 0.5)).rgb;
      gl_FragColor = vec4(c * 0.25, 1.0);
    }`;

  const SQ_FS = `
    precision mediump float;
    varying vec2 vUv;
    uniform sampler2D uTex;
    void main() {
      float g = texture2D(uTex, vUv).g;
      gl_FragColor = vec4(g * g, g * g, g * g, 1.0);
    }`;

  const AB_FS = `
    precision mediump float;
    varying vec2 vUv;
    uniform sampler2D uM;
    uniform sampler2D uM2;
    uniform float uEps;
    void main() {
      float m = texture2D(uM, vUv).r;
      float m2 = texture2D(uM2, vUv).r;
      float v = max(m2 - m * m, 0.0);
      float a = v / (v + uEps);
      float b = m * (1.0 - a);
      gl_FragColor = vec4(a, b, 0.0, 1.0);
    }`;

  const LUT_FS = `
    precision mediump float;
    varying vec2 vUv;
    uniform sampler2D uTex;
    uniform sampler2D uLut;
    uniform float uInt;
    vec3 lut3(vec3 c) {
      c = clamp(c, 0.0, 1.0);
      float b = c.b * 63.0;
      float b0 = floor(b);
      float b1 = min(b0 + 1.0, 63.0);
      float f = b - b0;
      vec2 r = c.rg * 63.0;
      vec2 uv0 = (vec2(mod(b0, 8.0), floor(b0 / 8.0)) * 64.0 + r + 0.5) / 512.0;
      vec2 uv1 = (vec2(mod(b1, 8.0), floor(b1 / 8.0)) * 64.0 + r + 0.5) / 512.0;
      vec3 s0 = texture2D(uLut, uv0).rgb;
      vec3 s1 = texture2D(uLut, uv1).rgb;
      return mix(s0, s1, f);
    }
    void main() {
      vec3 c = texture2D(uTex, vUv).rgb;
      if (uInt > 0.001) {
        vec3 l = lut3(c);
        c = mix(c, l, uInt);
      }
      gl_FragColor = vec4(c, 1.0);
    }`;

  const MAIN_FS = `
    #ifdef GL_FRAGMENT_PRECISION_HIGH
    precision highp float;
    #else
    precision mediump float;
    #endif
    varying vec2 vUv;
    uniform vec2 uRes;
    uniform vec4 uCtrl[12];
    uniform vec2 uCtrlR[12];
    uniform float uMirror;
    uniform float uLens;
    uniform vec3 uLensColor;
    uniform sampler2D uVideo;
    uniform sampler2D uFine;
    uniform sampler2D uBroad;
    uniform sampler2D uMask;     // R=脸轮廓  G=五官保护(眼/眉/唇/鼻翼)  B=唇内
    uniform sampler2D uEyeBrow;  // R=眼白区域  G=眉毛区域
    uniform sampler2D uMakeup;   // R=唇外轮廓  G=腮红  B=眼影
    #ifdef HAS_MK23
    uniform sampler2D uMakeup2;  // R=卧蚕  G=眼线  B=修容
    uniform sampler2D uMakeup3;  // R=高光
    uniform vec4 uExtraMk;       // x=卧蚕 y=眼线 z=修容 w=高光
    #endif
    uniform sampler2D uQAB;      // 导向滤波平滑后的 (a, b)
    uniform sampler2D uSeg;      // R=6 类分割 face-skin
    uniform float uSmooth, uMicro, uSharp;
    uniform float uProtectF, uProtectS;
    uniform float uLight, uEven, uRosy, uTeeth, uEyeB, uLip, uBlush, uShadow, uBrow;
    uniform float uSegOn;
    uniform vec3 uLipColor;
    const vec3 LUM = vec3(0.299, 0.587, 0.114);

    void main() {
      // ── 逐像素位移场（最多 12 个控制点：平移 + 径向缩放，平滑衰减）──
      vec2 sp = vec2(vUv.x, 1.0 - vUv.y);   // 四边形的 v=1 在屏幕顶，源纹理 v=0 才是图像顶
      if (uMirror > 0.5) sp.x = 1.0 - sp.x;
      vec2 p = sp * uRes;
      for (int i = 0; i < 12; i++) {
        vec4 cc = uCtrl[i];
        vec2 dv = p - cc.xy;
        float r2 = uCtrlR[i].x;
        float d2 = dot(dv, dv);
        if (d2 < r2) {
          float w = 1.0 - d2 / r2;
          float w2 = w * w;
          float zm = uCtrlR[i].y;
          p = cc.xy + (p - cc.xy) * (1.0 - zm * w2);
          p += cc.zw * w2;
        }
      }
      vec2 uv = p / uRes;

      vec3 src = texture2D(uVideo, uv).rgb;
      vec3 fine = texture2D(uFine, uv).rgb;
      vec3 broad = texture2D(uBroad, uv).rgb;
      vec4 ma = texture2D(uMask, uv);
      vec3 eb = texture2D(uEyeBrow, uv).rgb;
      vec3 mk = texture2D(uMakeup, uv).rgb;
      #ifdef HAS_MK23
      vec3 m2 = texture2D(uMakeup2, uv).rgb;
      float mh = texture2D(uMakeup3, uv).r;
      #endif
      float seg = texture2D(uSeg, uv).r;
      vec2 ab = texture2D(uQAB, uv).rg;

      // ── 肤色似然（YCbCr 色度高斯）+ 亮度门控 ──
      float luma = dot(src, LUM);
      float cb = -0.168736 * src.r - 0.331264 * src.g + 0.5 * src.b + 0.5;
      float cr = 0.5 * src.r - 0.418688 * src.g - 0.081312 * src.b + 0.5;
      float dcb = cb - 0.415;
      float dcr = cr - 0.565;
      float like = exp(-(dcb * dcb) / 0.013225 - (dcr * dcr) / 0.018225);
      float tone = smoothstep(0.10, 0.30, luma) * (1.0 - smoothstep(0.90, 1.0, luma));
      float poly = smoothstep(0.12, 0.80, ma.r);
      float faceM = seg * uSegOn + poly * (1.0 - uSegOn);
      float feat = smoothstep(0.08, 0.60, ma.g);
      float gate = tone * mix(1.0, smoothstep(0.10, 0.70, like), uProtectS);
      float skinM = faceM * (1.0 - feat * uProtectF) * gate;
      float skinSoft = faceM * (1.0 - feat * uProtectF * 0.65) * tone;

      vec3 c = src;

      // ── 1. 导向滤波磨皮：q = a*G + b，按比值缩放保色；纹理脊/暗部/亮部门控 ──
      if (uSmooth > 0.001) {
        float I = src.g;
        float q = ab.x * I + ab.y;
        float ratio = clamp(q / max(I, 0.06), 0.0, 2.5);
        vec3 guided = src * ratio;
        float detail = abs(dot(src - guided, LUM));
        float ridge = smoothstep(0.035, 0.11, detail);
        float lumG = smoothstep(0.06, 0.26, q) * (1.0 - smoothstep(0.86, 1.0, q));
        float k = uSmooth * skinM * (1.0 - 0.40 * ridge) * lumG * 0.96;
        c = mix(c, guided, k);
      }

      // ── 2. 微细锐化：回加被磨掉的细纹理（带纹理门控）──
      if (uMicro > 0.001) {
        vec3 d = src - fine;
        float dl = abs(dot(d, LUM));
        float g = smoothstep(0.004, 0.028, dl) * (1.0 - smoothstep(0.10, 0.22, dl));
        c += d * (uMicro * 0.60 * g * skinM);
      }

      // ── 3. 曝光式美白（gamma 提亮，端点不动）──
      if (uLight > 0.001) {
        float g = 1.0 / (1.0 + 0.42 * uLight);
        vec3 lit = pow(max(c, vec3(0.0)), vec3(g));
        float ly = dot(lit, LUM);
        lit = mix(vec3(ly), lit, 1.0 + 0.10 * uLight);
        c = mix(c, clamp(lit, 0.0, 1.0), skinSoft * 0.92);
      }

      // ── 4. 均匀肤色：色度向粗模糊对齐 ──
      if (uEven > 0.001) {
        float y = dot(c, LUM);
        vec3 bc = broad - vec3(dot(broad, LUM));
        vec3 cc = c - vec3(y);
        vec3 ec = cc + (bc - cc) * (uEven * skinM * 0.55);
        c = max(vec3(y) + ec, vec3(0.0));
      }

      // ── 5. 红润 ──
      if (uRosy > 0.001) {
        c += vec3(0.085, 0.020, -0.012) * (uRosy * faceM * (1.0 - feat * uProtectF * 0.80) * tone * (0.55 + 0.45 * (1.0 - c.g)));
      }

      // ── 6. 白牙 ──
      if (uTeeth > 0.001) {
        float lip = smoothstep(0.20, 0.70, ma.b);
        float mx = max(c.r, max(c.g, c.b));
        float mn = min(c.r, min(c.g, c.b));
        float t = lip * (1.0 - smoothstep(0.16, 0.40, mx - mn)) * smoothstep(0.26, 0.60, dot(c, LUM)) * uTeeth;
        vec3 tw = c;
        float ty = dot(tw, LUM);
        tw = mix(tw, vec3(ty), 0.40 * t);
        tw *= 1.0 + 0.20 * t;
        tw.b += 0.035 * t;
        c = mix(c, clamp(tw, 0.0, 1.0), t * 0.85);
      }

      // ── 7. 亮眼（眼白）──
      if (uEyeB > 0.001) {
        float em = smoothstep(0.22, 0.72, eb.r);
        float mx = max(c.r, max(c.g, c.b));
        float mn = min(c.r, min(c.g, c.b));
        float sat = mx > 0.001 ? (mx - mn) / mx : 0.0;
        float wh = (1.0 - smoothstep(0.12, 0.34, sat)) * smoothstep(0.34, 0.66, dot(c, LUM));
        c = mix(c, clamp(c * 1.08 + 0.04, 0.0, 1.0), uEyeB * em * wh * 0.85);
      }

      // ── 8. 清晰：中频对比 ──
      if (uSharp > 0.001) {
        vec3 hi = c - broad;
        float hl = abs(dot(hi, LUM));
        float g = smoothstep(0.010, 0.040, hl) * (1.0 - smoothstep(0.12, 0.26, hl));
        c += hi * (uSharp * 0.80 * g * skinM);
      }

      // ── 9. 美妆：修容 → 眼影 → 腮红 → 高光 → 眼线 → 卧蚕 → 眉 → 唇（唇最后，盖住唇内白牙后的底色）──
      #ifdef HAS_MK23
      if (uExtraMk.z > 0.001) {
        float cm = smoothstep(0.05, 0.80, m2.b) * skinM;
        c = mix(c, c * vec3(0.68, 0.57, 0.50), cm * uExtraMk.z * 0.85);
      }
      #endif
      if (uShadow > 0.001) {
        float es = smoothstep(0.10, 0.70, mk.b) * (1.0 - 0.5 * feat) * smoothstep(0.08, 0.30, luma);
        c = mix(c, c * vec3(0.88, 0.78, 0.74) + vec3(0.018, 0.008, 0.006), es * uShadow * 0.55);
      }
      if (uBlush > 0.001) {
        float bl = smoothstep(0.06, 0.85, mk.g) * skinM;
        c = mix(c, c * vec3(1.05, 0.92, 0.93) + vec3(0.030, 0.004, 0.012), bl * uBlush * 0.75);
      }
      #ifdef HAS_MK23
      if (uExtraMk.w > 0.001) {
        float hm = smoothstep(0.05, 0.78, mh) * skinM;
        vec3 hl = c + (1.0 - c) * vec3(0.44, 0.41, 0.36);
        c = mix(c, hl, hm * uExtraMk.w * 0.68);
      }
      if (uExtraMk.y > 0.001) {
        float el = smoothstep(0.22, 0.85, m2.g) * (1.0 - smoothstep(0.35, 0.85, eb.r) * 0.85);
        c = mix(c, c * vec3(0.22, 0.17, 0.16) + vec3(0.035, 0.026, 0.026), el * uExtraMk.y * 0.90);
      }
      if (uExtraMk.x > 0.001) {
        float ag = smoothstep(0.06, 0.72, m2.r);
        float agLow = smoothstep(0.08, 0.72, texture2D(uMakeup2, uv + vec2(0.0, 0.0045)).r);
        float sh = clamp(agLow - ag * 0.85, 0.0, 1.0) * skinM * uExtraMk.x;
        c *= 1.0 - sh * 0.30;
        float pk = ag * skinM * (1.0 - smoothstep(0.35, 0.85, eb.r) * 0.9);
        c = mix(c, c + (vec3(1.0, 0.94, 0.88) - c) * 0.38, pk * uExtraMk.x * 0.85);
      }
      #endif
      if (uBrow > 0.001) {
        float br = smoothstep(0.18, 0.65, eb.g) * smoothstep(0.05, 0.25, luma);
        c = mix(c, c * vec3(0.58, 0.50, 0.44) + vec3(0.020, 0.012, 0.008), br * uBrow * 0.60);
      }
      if (uLens > 0.001) {
        float iris = smoothstep(0.25, 0.70, eb.b);
        float il = dot(c, LUM);
        c = mix(c, mix(c, uLensColor * (0.55 + 0.90 * il), 0.60), iris * uLens * 0.85);
      }
      if (uLip > 0.001) {
        float lipM = smoothstep(0.22, 0.72, mk.r) * (1.0 - smoothstep(0.25, 0.75, ma.b) * 0.94);
        float ly = dot(c, LUM);
        vec3 tinted = uLipColor * (0.45 + 0.95 * smoothstep(0.04, 0.85, ly));
        c = mix(c, tinted, lipM * uLip * 0.85);
      }

      gl_FragColor = vec4(clamp(c, 0.0, 1.0), 1.0);
    }`;

  function compile(gl, type, src) {
    const sh = gl.createShader(type);
    gl.shaderSource(sh, src);
    gl.compileShader(sh);
    if (!gl.getShaderParameter(sh, gl.COMPILE_STATUS)) {
      const info = gl.getShaderInfoLog(sh);
      gl.deleteShader(sh);
      throw new Error("shader: " + info);
    }
    return sh;
  }

  function link(gl, vs, fs, attribs, uniforms) {
    const prog = gl.createProgram();
    gl.attachShader(prog, compile(gl, gl.VERTEX_SHADER, vs));
    gl.attachShader(prog, compile(gl, gl.FRAGMENT_SHADER, fs));
    gl.linkProgram(prog);
    if (!gl.getProgramParameter(prog, gl.LINK_STATUS)) {
      const info = gl.getProgramInfoLog(prog);
      gl.deleteProgram(prog);
      throw new Error("link: " + info);
    }
    const loc = { prog, a: {}, u: {} };
    attribs.forEach((n) => { loc.a[n] = gl.getAttribLocation(prog, n); });
    uniforms.forEach((n) => { loc.u[n] = gl.getUniformLocation(prog, n); });
    return loc;
  }

  function makeTex(gl, linear) {
    const t = gl.createTexture();
    gl.bindTexture(gl.TEXTURE_2D, t);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, linear === false ? gl.NEAREST : gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAG_FILTER, linear === false ? gl.NEAREST : gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE);
    return t;
  }

  function makeTarget(gl, w, h) {
    const tex = makeTex(gl);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, w, h, 0, gl.RGBA, gl.UNSIGNED_BYTE, null);
    const fbo = gl.createFramebuffer();
    gl.bindFramebuffer(gl.FRAMEBUFFER, fbo);
    gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, tex, 0);
    const st = gl.checkFramebufferStatus(gl.FRAMEBUFFER);
    gl.bindFramebuffer(gl.FRAMEBUFFER, null);
    if (st !== gl.FRAMEBUFFER_COMPLETE) throw new Error("fbo incomplete 0x" + st.toString(16));
    return { tex, fbo, w, h };
  }

  function freeTarget(gl, t) {
    if (!t) return;
    try { gl.deleteFramebuffer(t.fbo); } catch (_) {}
    try { gl.deleteTexture(t.tex); } catch (_) {}
  }

  function ensureTargets(gl, fw, fh, bw, bh, W, H) {
    const r = S.rt;
    if (r && r.fw === fw && r.fh === fh && r.bw === bw && r.bh === bh && r.W === W && r.H === H) return r;
    if (r) {
      ["halfRaw", "fineA", "fineB", "qRaw", "qI2", "qMean", "qMean2", "qTmp", "qAB", "qABs", "broadA", "broadB", "out"].forEach((k) => freeTarget(gl, r[k]));
    }
    S.rt = {
      fw, fh, bw, bh, W, H,
      halfRaw: makeTarget(gl, fw, fh), fineA: makeTarget(gl, fw, fh), fineB: makeTarget(gl, fw, fh),
      qRaw: makeTarget(gl, bw, bh), qI2: makeTarget(gl, bw, bh), qMean: makeTarget(gl, bw, bh),
      qMean2: makeTarget(gl, bw, bh), qTmp: makeTarget(gl, bw, bh), qAB: makeTarget(gl, bw, bh),
      qABs: makeTarget(gl, bw, bh),
      broadA: makeTarget(gl, bw, bh), broadB: makeTarget(gl, bw, bh),
      out: makeTarget(gl, W, H),
    };
    return S.rt;
  }

  function initGl() {
    if (S.gl) return true;
    if (!document.getElementById("beautyStyle")) {
      const st = document.createElement("style");
      st.id = "beautyStyle";
      st.textContent =
        "#beauty{position:fixed;inset:0;width:100%;height:100%;object-fit:cover;z-index:3;pointer-events:none;display:none;background:#08090d}" +
        "body.beauty-on #local video,body.beauty-on #gen video{opacity:0!important}" +
        "body.beauty-on #gen{opacity:0!important}";
      document.head.appendChild(st);
    }
    const c = document.createElement("canvas");
    c.id = "beauty";
    document.body.appendChild(c);
    S.canvas = c;
    const gl = c.getContext("webgl", { alpha: false, antialias: false, preserveDrawingBuffer: false })
      || c.getContext("experimental-webgl");
    if (!gl) throw new Error("WebGL 不可用");
    S.gl = gl;
    S.hasMk23 = gl.getParameter(gl.MAX_TEXTURE_IMAGE_UNITS) >= 10;

    const main = link(gl, MAIN_VS, (S.hasMk23 ? "#define HAS_MK23 1\n" : "") + MAIN_FS, ["aQuad"],
      ["uRes", "uCtrl", "uCtrlR", "uMirror", "uLens", "uLensColor",
        "uVideo", "uFine", "uBroad", "uMask", "uEyeBrow", "uMakeup", "uMakeup2", "uMakeup3", "uExtraMk", "uQAB", "uSeg",
        "uSmooth", "uMicro", "uSharp", "uProtectF", "uProtectS",
        "uLight", "uEven", "uRosy", "uTeeth", "uEyeB", "uLip", "uBlush", "uShadow", "uBrow", "uSegOn", "uLipColor"]);
    const blur = link(gl, QUAD_VS, BLUR_FS, ["aQuad"], ["uTex", "uStep"]);
    const down = link(gl, QUAD_VS, DOWN_FS, ["aQuad"], ["uTex", "uTexel"]);
    const sq = link(gl, QUAD_VS, SQ_FS, ["aQuad"], ["uTex"]);
    const ab = link(gl, QUAD_VS, AB_FS, ["aQuad"], ["uM", "uM2", "uEps"]);
    const lut = link(gl, QUAD_VS, LUT_FS, ["aQuad"], ["uTex", "uLut", "uInt"]);
    S.progMain = main.prog; S.progBlur = blur.prog; S.progDown = down.prog; S.progSq = sq.prog; S.progAb = ab.prog; S.progLut = lut.prog;
    S.uMain = main.u; S.uBlur = blur.u; S.uDown = down.u; S.uSq = sq.u; S.uAb = ab.u; S.uLut = lut.u;
    S.aMain = main.a.aQuad;
    S.aBlur = blur.a.aQuad; S.aDown = down.a.aQuad; S.aSq = sq.a.aQuad; S.aAb = ab.a.aQuad; S.aLut = lut.a.aQuad;

    S.vboQuad = gl.createBuffer();
    gl.bindBuffer(gl.ARRAY_BUFFER, S.vboQuad);
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([0, 0, 1, 0, 0, 1, 1, 1]), gl.STATIC_DRAW);

    S.videoTex = makeTex(gl);
    S.maskTex = makeTex(gl);
    S.eyeTex = makeTex(gl);
    S.makeupTex = makeTex(gl);
    S.segTex = makeTex(gl);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, 1, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, new Uint8Array([0, 0, 0, 255]));
    S.mk2Tex = makeTex(gl);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, 1, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, new Uint8Array([0, 0, 0, 255]));
    S.mk3Tex = makeTex(gl);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, 1, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, new Uint8Array([0, 0, 0, 255]));
    S.dummyTex = makeTex(gl);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, 1, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, new Uint8Array([255, 255, 255, 255]));
    return true;
  }

  // ───────────── LUT ─────────────
  function loadLut(name) {
    const nm = String(name || "none");
    if (nm === "none" || !nm) {
      S.lutName = "none";
      S.lutTex = null;
      S.lutReady = false;
      return;
    }
    if (S.lutName === nm && S.lutTex) return;
    S.lutName = nm;
    S.lutTex = null;
    S.lutReady = false;
    const img = new Image();
    S.lutLoading = nm;
    img.onload = () => {
      try {
        if (S.lutName !== nm || !S.gl) return;
        const gl = S.gl;
        const t = makeTex(gl);
        gl.bindTexture(gl.TEXTURE_2D, t);
        gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, false);
        gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, img);
        S.lutTex = t;
        S.lutReady = true;
        if (S.log) S.log("beauty lut ready " + nm);
      } catch (e) {
        S.err = String((e && e.message) || e);
      }
    };
    img.onerror = () => {
      if (S.log) S.log("beauty lut fail " + nm);
      S.lutLoading = null;
    };
    img.src = "/luts/" + nm + ".png";
  }

  // ───────────── MediaPipe ─────────────
  function ensureModel() {
    if (S.ready) return Promise.resolve(true);
    if (S.loading) return S.loading;
    S.loading = (async () => {
      const mod = await import("/mp/vision_bundle.mjs");
      const fileset = await mod.FilesetResolver.forVisionTasks("/mp/wasm");
      const make = (delegate) => mod.FaceLandmarker.createFromOptions(fileset, {
        baseOptions: { modelAssetPath: "/mp/face_landmarker.task", delegate },
        runningMode: "VIDEO",
        numFaces: 1,
        minFaceDetectionConfidence: 0.5,
        minFacePresenceConfidence: 0.5,
        minTrackingConfidence: 0.5,
      });
      let used = "GPU";
      try {
        S.lm = await make("GPU");
      } catch (e0) {
        used = "CPU";
        S.lm = await make("CPU");
      }
      S.ready = true;
      if (S.log) S.log("beauty model ready (" + used + ")");
      // 6 类人像分割（face-skin 皮肤遮罩）；失败不影响美颜主体（自动回退多边形遮罩）
      try {
        if (mod.ImageSegmenter) {
          const segOpts = (delegate) => ({
            baseOptions: { modelAssetPath: "/mp/selfie_multiclass_256x256.tflite", delegate },
            runningMode: "VIDEO",
            outputCategoryMask: true,
            outputConfidenceMasks: false,
          });
          try {
            S.seg = await mod.ImageSegmenter.createFromOptions(fileset, segOpts(used === "GPU" ? "GPU" : "CPU"));
          } catch (e1) {
            S.seg = await mod.ImageSegmenter.createFromOptions(fileset, segOpts("CPU"));
          }
          if (S.log) S.log("beauty seg ready");
        }
      } catch (e2) {
        S.seg = null;
        S.segErr = String((e2 && e2.message) || e2);
        if (S.log) S.log("beauty seg unavailable: " + S.segErr);
      }
      return true;
    })().catch((e) => {
      S.err = String((e && e.message) || e);
      S.loading = null;
      if (S.log) S.log("beauty init fail " + S.err);
      return false;
    });
    return S.loading;
  }

  function detect(video, ts) {
    try {
      const iw = 192;
      const ih = Math.max(16, Math.round((192 * video.videoHeight) / video.videoWidth));
      if (!S.detCanvas) {
        S.detCanvas = document.createElement("canvas");
        S.detCtx = S.detCanvas.getContext("2d", { alpha: false });
      }
      if (S.detCanvas.width !== iw || S.detCanvas.height !== ih) {
        S.detCanvas.width = iw;
        S.detCanvas.height = ih;
      }
      S.detCtx.drawImage(video, 0, 0, iw, ih);
      const t0 = performance.now();
      const res = S.lm.detectForVideo(S.detCanvas, ts);
      S.detectMs = performance.now() - t0;
      const list = res && res.faceLandmarks;
      if (!list || !list.length) {
        if (S.lastSeenAt && ts - S.lastSeenAt > 600) {
          S.smoothLm = null;
          S.faces = 0;
        }
      } else {
        S.faces = list.length;
        S.lastSeenAt = ts;
        const src = list[0];
        const W = video.videoWidth, H = video.videoHeight;
        if (!S.smoothLm) {
          S.smoothLm = new Float32Array(src.length * 2);
          for (let i = 0; i < src.length; i++) {
            S.smoothLm[i * 2] = src[i].x * W;
            S.smoothLm[i * 2 + 1] = src[i].y * H;
          }
        } else {
          const a = 0.55;
          for (let i = 0; i < src.length; i++) {
            S.smoothLm[i * 2] += (src[i].x * W - S.smoothLm[i * 2]) * a;
            S.smoothLm[i * 2 + 1] += (src[i].y * H - S.smoothLm[i * 2 + 1]) * a;
          }
        }
      }
      if (S.seg && ts - S.lastSegAt >= 250) {
        S.lastSegAt = ts;
        detectSeg(ts);
      }
    } catch (e) {
      S.err = String((e && e.message) || e);
      if (S.log) S.log("beauty detect fail " + S.err);
      S.lm = null;
      S.ready = false;
      S.loading = null;
    }
  }

  function detectSeg(ts) {
    try {
      const t0 = performance.now();
      const res = S.seg.segmentForVideo(S.detCanvas, ts);
      const cm = res && (typeof res.categoryMask === "function" ? res.categoryMask() : res.categoryMask);
      if (cm) {
        const arr = cm.getAsUint8Array();
        const sw = cm.width || 256, sh = cm.height || 256;
        if (!S.segCanvas || S.segCanvas.width !== sw || S.segCanvas.height !== sh) {
          S.segCanvas = document.createElement("canvas");
          S.segCanvas.width = sw;
          S.segCanvas.height = sh;
          S.segCtx = S.segCanvas.getContext("2d");
          S.segImg = S.segCtx.createImageData(sw, sh);
          const dd = S.segImg.data;
          for (let i = 3; i < dd.length; i += 4) dd[i] = 255;
        }
        const dd = S.segImg.data;
        // selfie_multiclass 标签：0 背景 1 头发 2 身体皮肤 3 脸部皮肤 4 衣服 5 其他
        for (let i = 0, j = 0; i < arr.length; i++, j += 4) {
          const v = arr[i] === 3 ? 255 : 0;
          dd[j] = v; dd[j + 1] = v; dd[j + 2] = v;
        }
        S.segCtx.putImageData(S.segImg, 0, 0);
        S.segDirty = true;
        S.segOn = 1;
      }
      S.segMs = performance.now() - t0;
      try { res.close(); } catch (_) {}
    } catch (e) {
      S.segErr = String((e && e.message) || e);
      S.segOn = 0;
      S.seg = null;
      if (S.log) S.log("beauty seg fail " + S.segErr);
    }
  }

  // ───────────── 遮罩（160px 宽小画布，逐通道绘制） ─────────────
  function drawMasks(W, H) {
    const mw = 160;
    const mh = Math.max(16, Math.round((160 * H) / W));
    if (!S.maskCanvas) {
      const mk = (ctxKey, cvsKey) => {
        const c = document.createElement("canvas");
        S[cvsKey] = c;
        S[ctxKey] = c.getContext("2d");
      };
      mk("maskCtx", "maskCanvas");
      mk("eyeCtx", "eyeCanvas");
      mk("makeupCtx", "makeupCanvas");
      mk("mk2Ctx", "mk2Canvas");
      mk("mk3Ctx", "mk3Canvas");
    }
    for (const k of ["maskCanvas", "eyeCanvas", "makeupCanvas", "mk2Canvas", "mk3Canvas"]) {
      if (S[k].width !== mw || S[k].height !== mh) { S[k].width = mw; S[k].height = mh; }
    }
    const ctxA = S.maskCtx, ctxB = S.eyeCtx, ctxC = S.makeupCtx;
    const ctxD = S.mk2Ctx, ctxE = S.mk3Ctx;
    for (const ctx of [ctxA, ctxB, ctxC, ctxD, ctxE]) {
      ctx.globalCompositeOperation = "source-over";
      ctx.clearRect(0, 0, mw, mh);
    }
    const lm = S.smoothLm;
    if (!lm) return;
    const sx = mw / W, sy = mh / H;
    const P = (i) => [lm[i * 2] * sx, lm[i * 2 + 1] * sy];
    const poly = (ctx, ids) => {
      ctx.beginPath();
      for (let i = 0; i < ids.length; i++) {
        const p = P(ids[i]);
        if (i === 0) ctx.moveTo(p[0], p[1]); else ctx.lineTo(p[0], p[1]);
      }
      ctx.closePath();
      ctx.fill();
    };
    const ell = (ctx, cx, cy, rx, ry, rot) => {
      ctx.beginPath();
      ctx.ellipse(cx, cy, Math.max(0.6, rx), Math.max(0.6, ry), rot || 0, 0, Math.PI * 2);
      ctx.fill();
    };
    const eyeShape = (o, i, t, b) => {
      const A = P(o), B = P(i), T = P(t), Bt = P(b);
      const w = Math.hypot(B[0] - A[0], B[1] - A[1]);
      const h = Math.hypot(Bt[0] - T[0], Bt[1] - T[1]);
      return { cx: (A[0] + B[0]) / 2, cy: (A[1] + B[1]) / 2, w, h, rot: Math.atan2(B[1] - A[1], B[0] - A[0]) };
    };
    const browShape = (ids) => {
      let cx = 0, cy = 0;
      for (let i = 0; i < ids.length; i++) { const p = P(ids[i]); cx += p[0]; cy += p[1]; }
      cx /= ids.length; cy /= ids.length;
      const A = P(ids[0]), B = P(ids[ids.length - 1]);
      const w = Math.hypot(B[0] - A[0], B[1] - A[1]);
      return { cx, cy, w, rot: Math.atan2(B[1] - A[1], B[0] - A[0]) };
    };
    const left = eyeShape(IDX_EYE_L_OUT, IDX_EYE_L_IN, IDX_EYE_L_TOP, IDX_EYE_L_BOT);
    const right = eyeShape(IDX_EYE_R_OUT, IDX_EYE_R_IN, IDX_EYE_R_TOP, IDX_EYE_R_BOT);
    const browL = browShape(BROW_L), browR = browShape(BROW_R);
    const nl = P(IDX_NOSE_L), nr = P(IDX_NOSE_R);
    const noseW = Math.hypot(nr[0] - nl[0], nr[1] - nl[1]);
    const fw = Math.hypot(P(IDX_CHEEK_R)[0] - P(IDX_CHEEK_L)[0], P(IDX_CHEEK_R)[1] - P(IDX_CHEEK_L)[1]);

    // ── maskA：R=脸轮廓，G=五官保护，B=唇内 ──
    ctxA.fillStyle = "rgb(255,0,0)";
    poly(ctxA, FACE_OVAL);
    ctxA.globalCompositeOperation = "lighter";
    ctxA.fillStyle = "rgb(0,255,0)";
    [left, right].forEach((e) => ell(ctxA, e.cx, e.cy, e.w * 0.62, Math.max(e.h * 1.0, e.w * 0.30), e.rot));
    [browL, browR].forEach((b) => ell(ctxA, b.cx, b.cy, b.w * 0.58, b.w * 0.27, b.rot));
    poly(ctxA, LIP_OUT);
    ell(ctxA, nl[0], nl[1], noseW * 0.16, noseW * 0.11, 0);
    ell(ctxA, nr[0], nr[1], noseW * 0.16, noseW * 0.11, 0);
    ctxA.fillStyle = "rgb(0,0,255)";
    poly(ctxA, LIP_IN);

    // ── eyeBrow：R=眼白区域（眼裂略收紧），G=眉毛 ──
    ctxB.fillStyle = "rgb(255,0,0)";
    [left, right].forEach((e) => ell(ctxB, e.cx, e.cy, e.w * 0.50, Math.max(e.h * 0.66, e.w * 0.22), e.rot));
    ctxB.globalCompositeOperation = "lighter";
    ctxB.fillStyle = "rgb(0,255,0)";
    [browL, browR].forEach((b) => ell(ctxB, b.cx, b.cy, b.w * 0.62, b.w * 0.23, b.rot));
    ctxB.fillStyle = "rgb(0,0,255)";
    {
      const hasIris = lm.length >= 474 * 2;
      const c1 = hasIris ? P(468) : [left.cx, left.cy];
      const c2 = hasIris ? P(473) : [right.cx, right.cy];
      ell(ctxB, c1[0], c1[1], left.w * 0.21, left.w * 0.21, 0);
      ell(ctxB, c2[0], c2[1], right.w * 0.21, right.w * 0.21, 0);
    }

    // ── makeup：R=唇外轮廓，G=腮红，B=眼影 ──
    ctxC.fillStyle = "rgb(255,0,0)";
    poly(ctxC, LIP_OUT);
    ctxC.globalCompositeOperation = "lighter";
    ctxC.fillStyle = "rgb(0,255,0)";
    // 腮红：鼻翼与颧骨中点两侧
    const cl = [(nl[0] + P(IDX_CHEEK_L)[0]) / 2, (nl[1] + P(IDX_CHEEK_L)[1]) / 2 + fw * 0.03];
    const cr = [(nr[0] + P(IDX_CHEEK_R)[0]) / 2, (nr[1] + P(IDX_CHEEK_R)[1]) / 2 + fw * 0.03];
    ell(ctxC, cl[0], cl[1], fw * 0.135, fw * 0.105, -0.25);
    ell(ctxC, cr[0], cr[1], fw * 0.135, fw * 0.105, 0.25);
    ctxC.fillStyle = "rgb(0,0,255)";
    // 眼影：眼裂中心上方
    [left, right].forEach((e) => ell(ctxC, e.cx - Math.sin(e.rot) * e.h * 0.70, e.cy - Math.cos(e.rot) * e.h * 0.70, e.w * 0.62, Math.max(e.h * 0.55, e.w * 0.17), e.rot));

    // ── mk2：R=卧蚕（提亮区），G=眼线（上睫毛根弧线），B=修容（面颊凹陷 + 下颌缘 + 鼻侧）──
    const softEll = (ctx, cx, cy, rx, ry, rot, rgb, amp) => {
      const sc = [1.0, 0.78, 0.56, 0.34];
      for (let i = 0; i < sc.length; i++) {
        ctx.fillStyle = `rgba(${rgb},${(amp * 0.34).toFixed(3)})`;
        ell(ctx, cx, cy, rx * sc[i], ry * sc[i], rot);
      }
    };
    // 卧蚕 R：下眼睑正下方一条柔和鼓起带（提亮 + 下方微阴影在着色器里偏移采样）
    [[145, left], [374, right]].forEach(([li, e]) => {
      const lb = P(li);
      softEll(ctxD, lb[0], lb[1] + e.h * 0.42 + e.w * 0.045, e.w * 0.38, Math.max(1.4, e.w * 0.082), e.rot, "255,0,0", 0.92);
    });
    // 眼线 G：沿上眼睑关键点折线（向皮肤上侧偏移少许），眼尾轻微拉长上扬
    ctxD.globalCompositeOperation = "lighter";
    ctxD.strokeStyle = "rgb(0,255,0)";
    ctxD.lineCap = "round";
    ctxD.lineJoin = "round";
    ctxD.lineWidth = Math.max(1.1, Math.min(3.2, fw * 0.022));
    [[left, [33, 246, 161, 160, 159, 158, 157, 173, 133]], [right, [263, 466, 388, 387, 386, 385, 384, 398, 362]]].forEach(([e, ids]) => {
      const o = P(ids[0]), inn = P(ids[ids.length - 1]);
      const dx = o[0] - inn[0], dy = o[1] - inn[1], len = Math.hypot(dx, dy) || 1;
      const offY = -e.w * 0.02;
      ctxD.beginPath();
      ctxD.moveTo(o[0] + (dx / len) * e.w * 0.11, o[1] - e.w * 0.032 + offY);
      for (let i = 0; i < ids.length; i++) { const q = P(ids[i]); ctxD.lineTo(q[0], q[1] + offY); }
      ctxD.stroke();
    });
    // 修容 B
    const noseT = P(6), noseTip = P(1);
    const noseLen = Math.max(6, Math.hypot(noseTip[0] - noseT[0], noseTip[1] - noseT[1]));
    [[234, 61, -1], [454, 291, 1]].forEach(([ci, mi]) => {
      const ck = P(ci), mo = P(mi);
      const hx = ck[0] + (mo[0] - ck[0]) * 0.24, hy = ck[1] + (mo[1] - ck[1]) * 0.24 + fw * 0.035;
      softEll(ctxD, hx, hy, fw * 0.105, fw * 0.048, Math.atan2(mo[1] - ck[1], mo[0] - ck[0]), "0,0,255", 0.85);
    });
    [[172, -1], [397, 1]].forEach(([ji]) => {
      const j = P(ji);
      softEll(ctxD, j[0], j[1], fw * 0.095, fw * 0.045, ji === 172 ? 0.75 : -0.75, "0,0,255", 0.48);
    });
    [[nl, -1], [nr, 1]].forEach(([np]) => {
      const mx = (noseT[0] + np[0]) / 2, my = (noseT[1] + np[1]) / 2;
      softEll(ctxD, mx, my, noseLen * 0.36, noseW * 0.13, Math.atan2(np[1] - noseT[1], np[0] - noseT[0]), "0,0,255", 0.55);
    });

    // ── mk3：R=高光（颧骨上方 + 鼻梁 + 唇峰 + 下巴尖柔光）──
    [[234, IDX_CHEEK_L], [454, IDX_CHEEK_R]].forEach(([ci]) => {
      const ck = P(ci);
      const cx = ck[0] + (noseT[0] - ck[0]) * 0.16, cy = ck[1] - fw * 0.028;
      softEll(ctxE, cx, cy, fw * 0.082, fw * 0.040, ci === 234 ? -0.45 : 0.45, "255,0,0", 0.95);
    });
    softEll(ctxE, (noseT[0] + noseTip[0]) / 2, noseT[1] + (noseTip[1] - noseT[1]) * 0.44, noseLen * 0.34, noseW * 0.11, Math.atan2(noseTip[1] - noseT[1], noseTip[0] - noseT[0]), "255,0,0", 0.88);
    const cup = P(0);
    softEll(ctxE, cup[0], cup[1] - noseW * 0.34, noseW * 0.24, noseW * 0.11, 0, "255,0,0", 0.72);
    const chT = P(17), chB = P(152);
    softEll(ctxE, (chT[0] + chB[0]) / 2, chT[1] + (chB[1] - chT[1]) * 0.42, noseW * 0.24, noseW * 0.14, 0, "255,0,0", 0.6);
  }

  // ───────────── 位移场（逐像素，最多 12 控制点） ─────────────
  const MAX_CTRL = 12;
  function buildWarp(W, H) {
    const ctrl = new Float32Array(MAX_CTRL * 4);
    const rs = new Float32Array(MAX_CTRL * 2);
    const p = S.params;
    const lm = S.smoothLm;
    if (!lm) return { ctrl, rs };
    let n = 0;
    const P = (i) => [lm[i * 2], lm[i * 2 + 1]];
    const D = (a, b) => Math.hypot(lm[b * 2] - lm[a * 2], lm[b * 2 + 1] - lm[a * 2 + 1]);
    const add = (cx, cy, dx, dy, r, zoom) => {
      if (n >= MAX_CTRL) return;
      ctrl[n * 4] = cx; ctrl[n * 4 + 1] = cy; ctrl[n * 4 + 2] = dx; ctrl[n * 4 + 3] = dy;
      rs[n * 2] = r > 0 ? r * r : 0; rs[n * 2 + 1] = zoom || 0;
      n++;
    };
    const faceW = Math.max(20, D(IDX_CHEEK_L, IDX_CHEEK_R));
    // 1-2 脸颊（瘦脸 + 颧骨）
    if (p.slim > 0.001 || p.cheekbone > 0.001) {
      const amp = (p.slim * 0.075 + p.cheekbone * 0.045) * faceW;
      const r = faceW * 0.38;
      [[IDX_CHEEK_L, -1], [IDX_CHEEK_R, 1]].forEach(([idx, sgn]) => {
        const q = P(idx);
        add(q[0], q[1], sgn * amp, -p.cheekbone * faceW * 0.02, r, 0);
      });
    }
    // 3-4 下颌（瘦脸 + V脸）
    if (p.slim > 0.001 || p.vface > 0.001) {
      const amp = (p.slim * 0.06 + p.vface * 0.06) * faceW;
      const dy = -(p.vface * 0.03 + p.slim * 0.012) * faceW;
      const r = faceW * 0.30;
      [[172, -1], [397, 1]].forEach(([idx, sgn]) => {
        const q = P(idx);
        add(q[0], q[1], sgn * amp, dy, r, 0);
      });
    }
    // 5 下巴
    if (p.chin > 0.001 || p.vface > 0.001) {
      const q = P(152);
      add(q[0], q[1], 0, (p.chin * 0.04 - p.vface * 0.02) * faceW, faceW * 0.22, 0);
    }
    // 6 额头
    if (p.forehead > 0.001) {
      const q = P(10);
      const fh = Math.max(20, D(10, 152));
      add(q[0], q[1], 0, -p.forehead * fh * 0.08, faceW * 0.32, 0);
    }
    // 7 小脸（整脸缩放）
    if (p.small > 0.001) {
      const cl = P(IDX_CHEEK_L), cr = P(IDX_CHEEK_R);
      add((cl[0] + cr[0]) / 2, (cl[1] + cr[1]) / 2 + faceW * 0.10, 0, 0, faceW * 0.95, -p.small * 0.07);
    }
    // 8-9 眼睛（大眼 + 眼距）
    if (p.eyes > 0.001 || p.eyeDist > 0.001) {
      const mk = (o, i, t, b, sgn) => {
        const ex = (lm[o * 2] + lm[i * 2]) / 2, ey = (lm[o * 2 + 1] + lm[i * 2 + 1]) / 2;
        const ew = Math.max(8, D(o, i));
        const eh = Math.max(2, D(t, b));
        const r = Math.max(ew * 1.15, eh * 2.2, faceW * 0.16);
        add(ex, ey, sgn * p.eyeDist * ew * 0.10, 0, r, p.eyes * 0.30);
      };
      mk(IDX_EYE_L_OUT, IDX_EYE_L_IN, IDX_EYE_L_TOP, IDX_EYE_L_BOT, -1);
      mk(IDX_EYE_R_OUT, IDX_EYE_R_IN, IDX_EYE_R_TOP, IDX_EYE_R_BOT, 1);
    }
    // 10 瘦鼻（鼻翼中心径向收）
    if (p.nose > 0.001) {
      const nl2 = P(IDX_NOSE_L), nr2 = P(IDX_NOSE_R);
      const nw = Math.max(8, D(IDX_NOSE_L, IDX_NOSE_R));
      add((nl2[0] + nr2[0]) / 2, (nl2[1] + nr2[1]) / 2, 0, 0, nw * 1.5, p.nose * 0.075);
    }
    // 11-12 嘴角（嘴型大小 + 微笑）
    if (p.mouthSize > 0.001 || p.smile > 0.001) {
      const r = faceW * 0.18;
      [[61, -1], [291, 1]].forEach(([idx, sgn]) => {
        const q = P(idx);
        add(q[0], q[1], sgn * p.mouthSize * faceW * 0.035, -p.smile * faceW * 0.025, r, 0);
      });
    }
    return { ctrl, rs };
  }

  // ───────────── 渲染管线 ─────────────
  function bindQuad(gl, loc) {
    gl.bindBuffer(gl.ARRAY_BUFFER, S.vboQuad);
    gl.enableVertexAttribArray(loc);
    gl.vertexAttribPointer(loc, 2, gl.FLOAT, false, 0, 0);
    gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
  }

  function blurPass(gl, srcTex, dst, axis, stepTexels) {
    gl.bindFramebuffer(gl.FRAMEBUFFER, dst.fbo);
    gl.viewport(0, 0, dst.w, dst.h);
    gl.useProgram(S.progBlur);
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, srcTex);
    gl.uniform1i(S.uBlur.uTex, 0);
    if (axis === 0) gl.uniform2f(S.uBlur.uStep, stepTexels / dst.w, 0);
    else gl.uniform2f(S.uBlur.uStep, 0, stepTexels / dst.h);
    bindQuad(gl, S.aBlur);
  }

  function downPass(gl, srcTex, dst, srcW, srcH) {
    gl.bindFramebuffer(gl.FRAMEBUFFER, dst.fbo);
    gl.viewport(0, 0, dst.w, dst.h);
    gl.useProgram(S.progDown);
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, srcTex);
    gl.uniform1i(S.uDown.uTex, 0);
    gl.uniform2f(S.uDown.uTexel, 1 / srcW, 1 / srcH);
    bindQuad(gl, S.aDown);
  }

  function sqPass(gl, srcTex, dst) {
    gl.bindFramebuffer(gl.FRAMEBUFFER, dst.fbo);
    gl.viewport(0, 0, dst.w, dst.h);
    gl.useProgram(S.progSq);
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, srcTex);
    gl.uniform1i(S.uSq.uTex, 0);
    bindQuad(gl, S.aSq);
  }

  function abPass(gl, meanTex, mean2Tex, dst, eps) {
    gl.bindFramebuffer(gl.FRAMEBUFFER, dst.fbo);
    gl.viewport(0, 0, dst.w, dst.h);
    gl.useProgram(S.progAb);
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, meanTex);
    gl.uniform1i(S.uAb.uM, 0);
    gl.activeTexture(gl.TEXTURE1);
    gl.bindTexture(gl.TEXTURE_2D, mean2Tex);
    gl.uniform1i(S.uAb.uM2, 1);
    gl.uniform1f(S.uAb.uEps, eps);
    bindQuad(gl, S.aAb);
  }

  const K9_SIGMA = 4.667;

  function blurSteps(W) {
    const p = S.params;
    let fw = S._faceW || W * 0.42;
    const k = Math.max(0.45, Math.min(2.8, fw / (W * 0.42)));
    const fineSigma = (1.1 + 5.2 * p.smoothness) * k;
    const broadSigma = (9.0 + 18.0 * p.smoothness) * k;
    return {
      fine: Math.max(0.35, fineSigma / (K9_SIGMA * 2)),
      broad: Math.max(0.35, broadSigma / (K9_SIGMA * 4)),
    };
  }

  function renderFrame() {
    const src = S.getSource ? S.getSource() : null;
    if (!src || !src.video || src.video.readyState < 2 || !src.video.videoWidth) {
      if (S.shown) {
        S.shown = false;
        if (S.canvas) S.canvas.style.display = "none";
        document.body.classList.remove("beauty-on");
      }
      return;
    }
    const video = src.video;
    const W = video.videoWidth, H = video.videoHeight;
    if (!S.gl) initGl();
    if (S.canvas.width !== W || S.canvas.height !== H) {
      S.canvas.width = W;
      S.canvas.height = H;
    }
    if (!S.shown) {
      S.shown = true;
      S.canvas.style.display = "block";
      document.body.classList.add("beauty-on");
    }
    const gl = S.gl;
    const t0 = performance.now();

    const ts = Math.round(performance.now());
    if (S.ready && S.lm && video.currentTime !== S.lastVideoTime && ts - S.lastDetectAt >= 55) {
      S.lastDetectAt = ts;
      detect(video, ts);
    }
    S.lastVideoTime = video.currentTime;

    const lm = S.smoothLm;
    if (lm) {
      const d = Math.hypot(lm[IDX_CHEEK_R * 2] - lm[IDX_CHEEK_L * 2], lm[IDX_CHEEK_R * 2 + 1] - lm[IDX_CHEEK_L * 2 + 1]);
      S._faceW = d > 4 ? d : W * 0.42;
    } else {
      S._faceW = 0;
    }

    // 上传视频帧
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, S.videoTex);
    gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, false);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, video);

    // 遮罩
    drawMasks(W, H);
    gl.activeTexture(gl.TEXTURE1);
    gl.bindTexture(gl.TEXTURE_2D, S.maskTex);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, S.maskCanvas);
    gl.activeTexture(gl.TEXTURE2);
    gl.bindTexture(gl.TEXTURE_2D, S.eyeTex);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, S.eyeCanvas);
    gl.activeTexture(gl.TEXTURE6);
    gl.bindTexture(gl.TEXTURE_2D, S.makeupTex);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, S.makeupCanvas);
    if (S.hasMk23 && S.mk2Canvas) {
      gl.activeTexture(gl.TEXTURE8);
      gl.bindTexture(gl.TEXTURE_2D, S.mk2Tex);
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, S.mk2Canvas);
      gl.activeTexture(gl.TEXTURE9);
      gl.bindTexture(gl.TEXTURE_2D, S.mk3Tex);
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, S.mk3Canvas);
    }
    if (S.segCanvas) {
      gl.activeTexture(gl.TEXTURE7);
      gl.bindTexture(gl.TEXTURE_2D, S.segTex);
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, S.segCanvas);
    }

    const fw = Math.max(2, W >> 1), fh = Math.max(2, H >> 1);
    const bw = Math.max(2, fw >> 1), bh = Math.max(2, fh >> 1);
    const rt = ensureTargets(gl, fw, fh, bw, bh, W, H);
    const steps = blurSteps(W);

    gl.disable(gl.BLEND);
    gl.disable(gl.DEPTH_TEST);
    gl.disable(gl.CULL_FACE);

    // 1) 半数降采样（保留原始 → halfRaw）+ 细模糊链
    downPass(gl, S.videoTex, rt.halfRaw, W, H);
    blurPass(gl, rt.halfRaw.tex, rt.fineB, 0, steps.fine);
    blurPass(gl, rt.fineB.tex, rt.fineA, 1, steps.fine);

    // 2) 导向滤波（1/4 分辨率）：qRaw → meanG, meanG² → a,b → 平滑 a,b
    downPass(gl, rt.halfRaw.tex, rt.qRaw, fw, fh);
    sqPass(gl, rt.qRaw.tex, rt.qI2);
    blurPass(gl, rt.qRaw.tex, rt.qTmp, 0, 1.0);
    blurPass(gl, rt.qTmp.tex, rt.qMean, 1, 1.0);
    blurPass(gl, rt.qI2.tex, rt.qTmp, 0, 1.0);
    blurPass(gl, rt.qTmp.tex, rt.qMean2, 1, 1.0);
    const sm = S.params.smoothness;
    const eps = Math.max(0.0006, 0.045 * Math.pow(1.0 - 0.92 * sm, 2.0));
    abPass(gl, rt.qMean.tex, rt.qMean2.tex, rt.qAB, eps);
    blurPass(gl, rt.qAB.tex, rt.qTmp, 0, 1.0);
    blurPass(gl, rt.qTmp.tex, rt.qABs, 1, 1.0);

    // 3) 粗模糊链（even / sharp 用）
    downPass(gl, rt.fineA.tex, rt.broadA, fw, fh);
    blurPass(gl, rt.broadA.tex, rt.broadB, 0, steps.broad);
    blurPass(gl, rt.broadB.tex, rt.broadA, 1, steps.broad);

    // 4) 主 pass → rt.out（全屏四边形 + 逐像素位移 + 全部合成）
    gl.bindFramebuffer(gl.FRAMEBUFFER, rt.out.fbo);
    gl.viewport(0, 0, W, H);
    gl.useProgram(S.progMain);
    const p = S.params;
    const u = S.uMain;
    gl.uniform2f(u.uRes, W, H);
    const wp = buildWarp(W, H);
    gl.uniform4fv(u.uCtrl, wp.ctrl);
    gl.uniform2fv(u.uCtrlR, wp.rs);
    gl.uniform1f(u.uMirror, src.mirror ? 1 : 0);
    gl.uniform1f(u.uLens, p.lens);
    gl.uniform3f(u.uLensColor, 0.50, 0.34, 0.20);
    gl.uniform1f(u.uSmooth, p.smoothness);
    gl.uniform1f(u.uMicro, p.micro);
    gl.uniform1f(u.uSharp, p.sharpness);
    gl.uniform1f(u.uProtectF, p.featureProtect);
    gl.uniform1f(u.uProtectS, p.skinProtect);
    gl.uniform1f(u.uLight, p.lightening);
    gl.uniform1f(u.uEven, p.even);
    gl.uniform1f(u.uRosy, p.redness);
    gl.uniform1f(u.uTeeth, p.teeth);
    gl.uniform1f(u.uEyeB, p.eyeBright);
    gl.uniform1f(u.uLip, p.lipstick);
    gl.uniform1f(u.uBlush, p.blush);
    gl.uniform1f(u.uShadow, p.eyeshadow);
    gl.uniform1f(u.uBrow, p.eyebrow);
    gl.uniform1f(u.uSegOn, S.segOn && S.segCanvas ? 1 : 0);
    gl.uniform3f(u.uLipColor, 132 / 255, 52 / 255, 62 / 255);
    if (S.hasMk23) {
      gl.uniform4f(u.uExtraMk, p.aegyo, p.eyeliner, p.contour, p.highlight);
    }

    gl.activeTexture(gl.TEXTURE0); gl.bindTexture(gl.TEXTURE_2D, S.videoTex); gl.uniform1i(u.uVideo, 0);
    gl.activeTexture(gl.TEXTURE1); gl.bindTexture(gl.TEXTURE_2D, S.maskTex); gl.uniform1i(u.uMask, 1);
    gl.activeTexture(gl.TEXTURE2); gl.bindTexture(gl.TEXTURE_2D, S.eyeTex); gl.uniform1i(u.uEyeBrow, 2);
    gl.activeTexture(gl.TEXTURE3); gl.bindTexture(gl.TEXTURE_2D, rt.fineA.tex); gl.uniform1i(u.uFine, 3);
    gl.activeTexture(gl.TEXTURE4); gl.bindTexture(gl.TEXTURE_2D, rt.broadA.tex); gl.uniform1i(u.uBroad, 4);
    gl.activeTexture(gl.TEXTURE5); gl.bindTexture(gl.TEXTURE_2D, rt.qABs.tex); gl.uniform1i(u.uQAB, 5);
    gl.activeTexture(gl.TEXTURE6); gl.bindTexture(gl.TEXTURE_2D, S.makeupTex); gl.uniform1i(u.uMakeup, 6);
    gl.activeTexture(gl.TEXTURE7); gl.bindTexture(gl.TEXTURE_2D, S.segCanvas ? S.segTex : S.dummyTex); gl.uniform1i(u.uSeg, 7);
    if (S.hasMk23) {
      gl.activeTexture(gl.TEXTURE8); gl.bindTexture(gl.TEXTURE_2D, S.mk2Tex); gl.uniform1i(u.uMakeup2, 8);
      gl.activeTexture(gl.TEXTURE9); gl.bindTexture(gl.TEXTURE_2D, S.mk3Tex); gl.uniform1i(u.uMakeup3, 9);
    }

    bindQuad(gl, S.aMain);

    // 5) LUT 末级 pass → 屏幕
    gl.bindFramebuffer(gl.FRAMEBUFFER, null);
    gl.viewport(0, 0, W, H);
    gl.useProgram(S.progLut);
    gl.activeTexture(gl.TEXTURE0);
    gl.bindTexture(gl.TEXTURE_2D, rt.out.tex);
    gl.uniform1i(S.uLut.uTex, 0);
    gl.activeTexture(gl.TEXTURE1);
    gl.bindTexture(gl.TEXTURE_2D, S.lutTex || S.dummyTex);
    gl.uniform1i(S.uLut.uLut, 1);
    const lutOn = S.lutTex && p.lut && p.lut !== "none" ? p.lutInt : 0;
    gl.uniform1f(S.uLut.uInt, lutOn);
    bindQuad(gl, S.aLut);

    S.renderMs = S.renderMs ? S.renderMs * 0.9 + (performance.now() - t0) * 0.1 : (performance.now() - t0);
    S.frames++;
    const now = performance.now();
    if (!S.fpsAt) S.fpsAt = now;
    if (now - S.fpsAt >= 1000) {
      S.fps = Math.round((S.frames * 1000) / (now - S.fpsAt));
      S.frames = 0;
      S.fpsAt = now;
    }
  }

  function loop() {
    try {
      if (S.inited && anyOn()) renderFrame();
      else if (S.shown) {
        S.shown = false;
        if (S.canvas) S.canvas.style.display = "none";
        document.body.classList.remove("beauty-on");
      }
    } catch (e) {
      S.err = String((e && e.message) || e);
      if (S.log) S.log("beauty frame err " + S.err);
    }
    requestAnimationFrame(loop);
  }

  const prot = (v) => (v === undefined || v === null || v === "" ? 1 : clamp01(v));

  window.__mmBeauty = {
    init(opts) {
      if (S.inited) return;
      S.getSource = opts && opts.getSource;
      S.log = opts && opts.log;
      S.inited = true;
      requestAnimationFrame(loop);
    },
    /**
     * params 各 0~1：
     *   肤质：smoothness 磨皮 / micro 微细锐化 / lightening 美白 / even 均匀 / redness 红润 / teeth 白牙 / eyeBright 亮眼 / sharpness 清晰
     *   妆容：lipstick 口红 / blush 腮红 / eyeshadow 眼影 / eyebrow 眉妆
     *   保护：featureProtect 五官保护 / skinProtect 非肤色保护（默认 1）
     *   美型：slim 瘦脸 / eyes 大眼 / nose 瘦鼻
     *   调色：lut LUT 名（如 "natural_studio" / "clear_white" / "korean_glow" / "peach_milk" / "none"）/ lutInt 强度
     */
    setParams(p) {
      const o = p || {};
      const next = {
        smoothness: clamp01(o.smoothness),
        micro: clamp01(o.micro),
        featureProtect: prot(o.featureProtect),
        skinProtect: prot(o.skinProtect),
        lightening: clamp01(o.lightening),
        even: clamp01(o.even),
        redness: clamp01(o.redness),
        teeth: clamp01(o.teeth),
        eyeBright: clamp01(o.eyeBright),
        sharpness: clamp01(o.sharpness),
        lipstick: clamp01(o.lipstick),
        blush: clamp01(o.blush),
        eyeshadow: clamp01(o.eyeshadow),
        eyebrow: clamp01(o.eyebrow),
        lens: clamp01(o.lens),
        aegyo: clamp01(o.aegyo),
        eyeliner: clamp01(o.eyeliner),
        contour: clamp01(o.contour),
        highlight: clamp01(o.highlight),
        slim: clamp01(o.slim),
        eyes: clamp01(o.eyes),
        nose: clamp01(o.nose),
        vface: clamp01(o.vface),
        small: clamp01(o.small),
        cheekbone: clamp01(o.cheekbone),
        chin: clamp01(o.chin),
        forehead: clamp01(o.forehead),
        eyeDist: clamp01(o.eyeDist),
        mouthSize: clamp01(o.mouthSize),
        smile: clamp01(o.smile),
        lut: o.lut === undefined || o.lut === null ? "none" : String(o.lut),
        lutInt: clamp01(o.lutInt),
      };
      const wasOn = anyOn();
      const willOn = anyOn(next);
      S.params = next;
      if (!wasOn && willOn) {
        try { initGl(); } catch (e) { S.err = String((e && e.message) || e); if (S.log) S.log("beauty gl fail " + S.err); }
        ensureModel();
      }
      if (S.gl) loadLut(next.lut);
    },
    /** 调试：返回当前位移场控制点（供测试台核对） */
    warp(W, H) {
      const w = buildWarp(W, H);
      return { ctrl: Array.from(w.ctrl), rs: Array.from(w.rs) };
    },
    /** 调试/自测用：立即重绘一帧并返回当前画布的 PNG dataURL（不改变预览状态） */
    snapshot(type) {
      try {
        if (!S.gl) return null;
        if (anyOn()) renderFrame();
        return S.canvas.toDataURL(type || "image/png");
      } catch (e) {
        S.err = String((e && e.message) || e);
        return null;
      }
    },
    status() {
      return {
        active: anyOn(),
        shown: S.shown,
        ready: S.ready,
        faces: S.faces,
        fps: S.fps,
        detectMs: +S.detectMs.toFixed(1),
        segMs: +S.segMs.toFixed(1),
        segOn: !!S.segOn,
        segErr: S.segErr,
        lut: S.lutName,
        lutReady: !!S.lutReady,
        renderMs: +S.renderMs.toFixed(1),
        err: S.err,
        rt: S.rt ? { fw: S.rt.fw, fh: S.rt.fh, bw: S.rt.bw, bh: S.rt.bh } : null,
        faceW: Math.round(S._faceW),
        params: { ...S.params },
      };
    },
  };
})();
