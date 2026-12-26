import { colorContext, canvasColorSpace } from "./canvas-color.js";
import { frameNoise } from "./frame-texture.js";
import { yieldToBrowser } from "./yield.js";
const encode = (v) =>
  v <= 0.0031308
    ? Math.max(0, v) * 12.92
    : 1.055 * Math.min(1, v) ** (1 / 2.4) - 0.055;
const decode = (v) => (v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4);
// Film Border Positive's inverted scan sets its black point a little below the developed base,
// once for the whole strip (PrintFrameRenderer.liftBlackPoint): each of `levels` encoded levels
// of a channel raised by the encoded `base` in linear light, screened so white stays white.
export function liftedLevels(base, levels) {
  const lift = decode(base),
    table = new Float32Array(levels);
  for (let i = 0; i < levels; i++) {
    const light = decode(i / (levels - 1));
    table[i] = encode(light + lift * Math.max(0, 1 - light));
  }
  return table;
}
export function framePalette(plan, colorSpace) {
  if (colorSpace !== "display-p3") return plan.palette;
  const c = plan.configuration;
  return Object.fromEntries(
    Object.entries({
      base: c.baseRGB,
      edge: c.edgeRGB,
      rebate: c.rebateRGB,
      card: [0.86, 0.86, 0.86],
      cutout: c.cutoutRGB ?? [0.96, 0.96, 0.96],
      ...(c.edgeTransmission ? { edgeTransmission: c.edgeTransmission } : {}),
      barcode: c.barcodeRGB ?? [0, 0, 0],
      ...(c.barcodeTransmission
        ? { barcodeTransmission: c.barcodeTransmission }
        : {}),
    }).map(([key, rgb]) => [key, rgb.map(encode)]),
  );
}
const fill = (ctx, rect) =>
  ctx.fillRect(rect.x, rect.y, rect.width, rect.height);
const inset = (r, d) => ({
  x: r.x + d,
  y: r.y + d,
  width: r.width - 2 * d,
  height: r.height - 2 * d,
});
const ellipse = (ctx, x, y, width, height) => {
  ctx.beginPath();
  ctx.ellipse(
    x + width / 2,
    y + height / 2,
    width / 2,
    height / 2,
    0,
    0,
    2 * Math.PI,
  );
  ctx.fill();
};

/** Cuts the perforations into a picture laid over a drawn strip, where they reach into it, as on
 * 8 mm film (FilmBorderGeometry.perforationsCutPicture). */
function punchPicture(ctx, plan, fill) {
  const { configuration: c, placement: p, perforation: hole } = plan,
    g = c.geometry;
  if (!["film", "filmPositive"].includes(c.frame) || !g?.perforation || !hole) return;
  if (g.exposesEdges || g.horizontalTransport || hole.edge + hole.width <= g.apertureX) return;
  ctx.save();
  ctx.translate(0, ctx.canvas.height);
  ctx.scale(1, -1);
  ctx.beginPath();
  ctx.rect(p.image.x, p.image.y, p.image.width, p.image.height);
  ctx.clip();
  ctx.scale(p.scale, p.scale);
  if (p.rotated) {
    ctx.translate(plan.materialSize.height, 0);
    ctx.rotate(Math.PI / 2);
  }
  ctx.fillStyle = fill;
  perforations(ctx, g, hole);
  ctx.restore();
}

function perforations(ctx, g, dimensions) {
  if (!g.perforation || !dimensions) return;
  const { width, height, radius, edge } = dimensions;
  ctx.save();
  if (g.horizontalTransport) {
    ctx.translate(0, g.heightMM);
    ctx.rotate(-Math.PI / 2);
  }
  const across = g.horizontalTransport ? g.heightMM : g.widthMM,
    along = g.horizontalTransport ? g.widthMM : g.heightMM;
  ctx.beginPath();
  ctx.rect(0, 0, across, along);
  ctx.clip();
  const rows = g.rows === 2 ? [edge, across - edge - width] : [edge];
  rows.forEach((x) => {
    for (
      let centre = g.perforation === "sixteen" ? 0 : g.pitchMM / 2;
      centre <= along;
      centre += g.pitchMM
    ) {
      const outline = perforationOutline(
        x,
        centre,
        width,
        height,
        radius,
        g.perforation === "bellHowell",
      );
      ctx.beginPath();
      outline.forEach(([px, py], i) => (i ? ctx.lineTo(px, py) : ctx.moveTo(px, py)));
      ctx.closePath();
      ctx.fill();
    }
  });
  ctx.restore();
}
// One punched hole's edge, as PrintFrameRenderer.perforationOutline traces it: the die's clean
// shape every 0.04 mm.
export function perforationOutline(x, centre, width, height, radius, bellHowell) {
  const line = (a, b) => ({
    length: Math.hypot(b[0] - a[0], b[1] - a[1]),
    point: (t) => [a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t],
  });
  const arc = (c, r, a0, a1) => ({
    length: r * Math.abs(a1 - a0),
    point: (t) => {
      const angle = a0 + (a1 - a0) * t;
      return [c[0] + Math.cos(angle) * r, c[1] + Math.sin(angle) * r];
    },
  });
  const y = centre - height / 2;
  let pieces;
  if (bellHowell) {
    const r = width / 2,
      half = height / 2,
      c = [x + r, centre];
    const flat = Math.asin(Math.min(1, half / r)),
      run = r * Math.cos(flat);
    pieces = [
      line([c[0] - run, c[1] - half], [c[0] + run, c[1] - half]),
      arc(c, r, -flat, flat),
      line([c[0] + run, c[1] + half], [c[0] - run, c[1] + half]),
      arc(c, r, Math.PI - flat, Math.PI + flat),
    ];
  } else {
    const r = Math.min(radius, width / 2, height / 2);
    pieces = [
      line([x + r, y], [x + width - r, y]),
      arc([x + width - r, y + r], r, -Math.PI / 2, 0),
      line([x + width, y + r], [x + width, y + height - r]),
      arc([x + width - r, y + height - r], r, 0, Math.PI / 2),
      line([x + width - r, y + height], [x + r, y + height]),
      arc([x + r, y + height - r], r, Math.PI / 2, Math.PI),
      line([x, y + height - r], [x, y + r]),
      arc([x + r, y + r], r, Math.PI, (3 * Math.PI) / 2),
    ];
  }
  const outline = [];
  for (const piece of pieces) {
    if (!(piece.length > 0)) continue;
    const steps = Math.max(1, Math.ceil(piece.length / 0.04));
    for (let step = 0; step < steps; step++) outline.push(piece.point(step / steps));
  }
  return outline;
}
function edgePrinting(ctx, g, printing) {
  if (!printing) return;
  ctx.save();
  if (!g.horizontalTransport) {
    ctx.translate(g.widthMM, 0);
    ctx.rotate(Math.PI / 2);
  }
  ctx.beginPath();
  ctx.rect(
    0,
    0,
    g.horizontalTransport ? g.widthMM : g.heightMM,
    g.horizontalTransport ? g.heightMM : g.widthMM,
  );
  ctx.clip();
  // Like the native renderer, use system vector lettering; no scanned logos or invented roll codes.
  ctx.textBaseline = "alphabetic";
  for (const mark of printing.marks) edgeMark(ctx, mark);
  ctx.restore();
}
const edgeFaces = {
  medium: '500 100px "Helvetica Neue", Helvetica, Arial, sans-serif',
  bold: '700 100px "Helvetica Neue", Helvetica, Arial, sans-serif',
  geometric: '700 100px "Avenir Next", Montserrat, "Helvetica Neue", Arial, sans-serif',
  light: '300 100px "Helvetica Neue", Helvetica, Arial, sans-serif',
  futura: '500 100px Futura, "Century Gothic", "Avenir Next", Arial, sans-serif',
  typewriter: '400 100px Menlo, Consolas, "DejaVu Sans Mono", monospace',
};
// One mark filling its millimetre box, as PrintFrameRenderer.markPath draws it: a frame number's
// box is cut for zeros and its digits stand at its right edge.
function edgeMark(ctx, mark) {
  const { xMM: x, yMM: y, widthMM: w, heightMM: h } = mark;
  if (mark.text === "→") {
    const head = x + w - h * 3,
      middle = y + h / 2,
      shaft = h * 0.21;
    ctx.beginPath();
    ctx.moveTo(x, middle - shaft);
    ctx.lineTo(head, middle - shaft);
    ctx.lineTo(head, y);
    ctx.lineTo(x + w, middle);
    ctx.lineTo(head, y + h);
    ctx.lineTo(head, middle + shaft);
    ctx.lineTo(x, middle + shaft);
    ctx.closePath();
    ctx.fill();
    return;
  }
  if (mark.dots) {
    // FilmEdgePrinting.dotRadiusMM: neighbouring dots touch.
    const radius = (1.1 * h) / 7.1 / 2;
    ctx.beginPath();
    for (let i = 0; i + 1 < mark.dots.length; i += 2) {
      ctx.moveTo(mark.dots[i] + radius, mark.dots[i + 1]);
      ctx.arc(mark.dots[i], mark.dots[i + 1], radius, 0, 2 * Math.PI);
    }
    ctx.fill();
    return;
  }
  const wedge = {
    "►": [[x, y], [x + w, y + h / 2], [x, y + h]],
    "◄": [[x + w, y], [x, y + h / 2], [x + w, y + h]],
    "➤": [[x, y], [x + w, y + h / 2], [x, y + h], [x + w * 0.25, y + h / 2]],
  }[mark.text];
  if (wedge) {
    ctx.beginPath();
    for (const point of wedge) ctx.lineTo(...point);
    ctx.closePath();
    ctx.fill();
    return;
  }
  ctx.font = edgeFaces[mark.face] || "100px Helvetica, Arial, sans-serif";
  const ink = (text) => {
    const m = ctx.measureText(text);
    return {
      left: m.actualBoundingBoxLeft,
      ascent: m.actualBoundingBoxAscent,
      width: m.actualBoundingBoxLeft + m.actualBoundingBoxRight,
      height: m.actualBoundingBoxAscent + m.actualBoundingBoxDescent,
    };
  };
  const m = ink(mark.text);
  if (mark.spaced && mark.text.length > 1 && m.height) {
    // FilmEdgePrinting.spacedLetterWidth: a little wider than the typeface, spread to fill the box.
    const scale = h / m.height,
      across = scale * 1.12,
      gap = (w / across - m.width) / (mark.text.length - 1);
    ctx.save();
    ctx.translate(x, y + h);
    ctx.scale(across, -scale);
    for (let i = 0; i < mark.text.length; i++)
      ctx.fillText(
        mark.text[i],
        m.left +
          ctx.measureText(mark.text.slice(0, i + 1)).width -
          ctx.measureText(mark.text[i]).width +
          i * gap,
        m.ascent,
      );
    ctx.restore();
    return;
  }
  const full = /^[0-9]{1,2}A?$/.test(mark.text)
    ? ink(mark.text.replace(/[0-9]/g, "0")).width
    : m.width;
  if (!m.width || !m.height || !full) return;
  const scale = w / full;
  ctx.save();
  ctx.translate(x + w - m.width * scale, y + h);
  ctx.scale(scale, -h / m.height);
  ctx.fillText(mark.text, m.left, m.ascent);
  ctx.restore();
}
// The DX barcode's bars, in the edge printing's coordinates (FilmEdgePrinting.barcode).
function edgeBars(ctx, g, bars) {
  if (!bars?.length) return;
  ctx.save();
  if (!g.horizontalTransport) {
    ctx.translate(g.widthMM, 0);
    ctx.rotate(Math.PI / 2);
  }
  ctx.beginPath();
  ctx.rect(
    0,
    0,
    g.horizontalTransport ? g.widthMM : g.heightMM,
    g.horizontalTransport ? g.heightMM : g.widthMM,
  );
  ctx.clip();
  // One path: the tracks touch, and separate fills would leave a seam between them.
  ctx.beginPath();
  for (const bar of bars) ctx.rect(bar.xMM, bar.yMM, bar.widthMM, bar.heightMM);
  ctx.fill();
  ctx.restore();
}
function carrier(ctx, photo, width) {
  const outer = inset(photo, -width);
  const corners = [
    [outer.x, outer.y],
    [outer.x + outer.width, outer.y],
    [outer.x + outer.width, outer.y + outer.height],
    [outer.x, outer.y + outer.height],
  ];
  const normals = [
    [0, -1],
    [1, 0],
    [0, 1],
    [-1, 0],
  ];
  ctx.beginPath();
  for (let side = 0; side < 4; side++) {
    const from = corners[side],
      to = corners[(side + 1) % 4],
      length = Math.hypot(to[0] - from[0], to[1] - from[1]);
    const count = Math.max(2, Math.ceil(length / 0.5));
    for (let i = 0; i <= count; i++) {
      const t = i / count,
        along = length * t;
      const wobble =
        frameNoise(along * 0.35, side * 7.3, 409) +
        0.4 * frameNoise(along * 1.6, side * 3.1, 613);
      const amount = Math.max(
        -width * 0.25,
        Math.min(width * 0.25, wobble * 0.22),
      );
      const x = from[0] + (to[0] - from[0]) * t + normals[side][0] * amount;
      const y = from[1] + (to[1] - from[1]) * t + normals[side][1] * amount;
      if (side === 0 && i === 0) ctx.moveTo(x, y);
      else ctx.lineTo(x, y);
    }
  }
  ctx.closePath();
  ctx.fill();
}
async function lustre(ctx, size, photo, stale) {
  let state = 0x5052494e54534854n;
  const random = () => {
    state = BigInt.asUintN(
      64,
      state * 6364136223846793005n + 1442695040888963407n,
    );
    return Number(state >> 40n) / 16777216;
  };
  ctx.fillStyle = "rgb(31 31 31 / 0.035)";
  const pitch = 0.17;
  for (let row = 0, y = 0; y < size.height; row++, y += pitch) {
    if (row % 64 === 0) {
      await yieldToBrowser();
      if (stale()) return;
    }
    for (let x = 0; x < size.width; x += pitch) {
      const px = x + random() * pitch,
        py = y + random() * pitch;
      if (
        px < photo.x ||
        px > photo.x + photo.width ||
        py < photo.y ||
        py > photo.y + photo.height
      )
        ellipse(ctx, px, py, 0.065, 0.065);
    }
  }
}

/** The letters and holes of a Film Border as coverage masks over its developed strip, in the
 * frame's pixels: the 16-bit compositor blends them into the strip's own samples. */
export function stripMasks(plan) {
  const c = plan.configuration,
    p = plan.placement,
    m = plan.materialSize;
  const mask = (draw) => {
    const canvas = document.createElement("canvas");
    canvas.width = p.size.width;
    canvas.height = p.size.height;
    const ctx = canvas.getContext("2d");
    ctx.translate(0, canvas.height);
    ctx.scale(p.scale, -p.scale);
    if (p.rotated) {
      ctx.translate(m.height, 0);
      ctx.rotate(Math.PI / 2);
    }
    ctx.fillStyle = "#fff";
    draw(ctx);
    return ctx.getImageData(0, 0, canvas.width, canvas.height).data;
  };
  return {
    letters: mask((ctx) => edgePrinting(ctx, c.geometry, c.edgePrinting)),
    bars: mask((ctx) => edgeBars(ctx, c.geometry, c.edgeBars)),
    holes: mask((ctx) => {
      perforations(ctx, c.geometry, plan.perforation);
      for (const notch of c.sheetNotches?.notches || [])
        ellipse(
          ctx,
          m.width - 30 + notch.position * 20,
          m.height - notch.depth * 20,
          notch.width * 20,
          notch.depth * 40,
        );
    }),
  };
}

/** One finishing path for previews, comparisons and exports. Photograph pixels are copied
 * at integer coordinates and never covered. */
export async function renderPrintFrame(
  image,
  plan,
  stale = () => false,
  {
    omitPhoto = false,
    colorSpace = canvasColorSpace(image),
    rawColors = false,
    // `image` is a Film Border's whole developed strip (`plan.strip`), the frame's canvas.
    developed = false,
  } = {},
) {
  if (!plan || plan.configuration.frame === "none") return image;
  const c = plan.configuration,
    p = plan.placement,
    m = plan.materialSize,
    palette = framePalette(plan, colorSpace);
  const color = (rgb) =>
    colorSpace === "display-p3" && !rawColors
      ? `color(display-p3 ${rgb.join(" ")})`
      : `rgb(${rgb.map((v) => v * 255).join(" ")})`;
  const canvas = document.createElement("canvas");
  canvas.width = p.size.width;
  canvas.height = p.size.height;
  const ctx = colorContext(canvas, rawColors ? "srgb" : colorSpace);
  if (!ctx)
    throw new Error(
      "The framed image is too large. Choose a smaller export size.",
    );
  if (developed && image) {
    ctx.drawImage(image, 0, 0);
    if (c.frame === "filmPositive") {
      // The inverted scan's black point sits just past the developed base, so the film stands
      // a little above the open holes, its grain kept. The scan sets it once for the whole
      // strip: film that saw no light reads as the rebate inside the gate too, and the gate's
      // own soft, rounded edge stays the only edge.
      const tables = palette.base.map((base) => liftedLevels(base, 256));
      const rows = Math.max(1, Math.floor(262144 / canvas.width));
      for (let y = 0; y < canvas.height; y += rows) {
        const count = Math.min(rows, canvas.height - y),
          band = ctx.getImageData(0, y, canvas.width, count),
          data = band.data;
        for (let i = 0; i < data.length; i += 4)
          for (let ch = 0; ch < 3; ch++)
            data[i + ch] = Math.round(tables[ch][data[i + ch]] * 255);
        ctx.putImageData(band, 0, y);
      }
    }
  } else {
    ctx.fillStyle = color(c.slideMount ? palette.card : palette.base);
    ctx.fillRect(0, 0, canvas.width, canvas.height);
  }
  // 135 exposed to its edges in a medium-format camera: the picture lies under the edge printing
  // and is punched with the perforations, so it goes down first.
  const exposed = c.geometry?.exposesEdges === true,
    top = canvas.height - p.image.y - p.image.height;
  const placePhoto = () => {
    if (omitPhoto) ctx.clearRect(p.image.x, top, p.image.width, p.image.height);
    else {
      // Integer placement preserves the delivered photograph without resampling.
      const pixels = image
        .getContext("2d")
        .getImageData(0, 0, image.width, image.height);
      ctx.putImageData(pixels, p.image.x, top);
    }
  };
  if (exposed && !developed) placePhoto();
  // Shared native geometry is lower-left. Physical material drawing stays in that space.
  ctx.save();
  ctx.translate(0, canvas.height);
  ctx.scale(p.scale, -p.scale);
  if (p.rotated) {
    ctx.translate(m.height, 0);
    ctx.rotate(Math.PI / 2);
  }
  const r = p.image,
    s = p.scale;
  const photo = p.rotated
    ? {
        x: r.y / s,
        y: m.height - (r.x + r.width) / s,
        width: r.height / s,
        height: r.width / s,
      }
    : { x: r.x / s, y: r.y / s, width: r.width / s, height: r.height / s };
  if (c.slideMount) {
    const mount = c.slideMount,
      x = (mount.mountMM - mount.apertureWidth) / 2,
      y = (mount.mountMM - mount.apertureHeight) / 2;
    ctx.save();
    ctx.beginPath();
    ctx.roundRect(
      x,
      y,
      mount.apertureWidth,
      mount.apertureHeight,
      mount.cornerRadiusMM,
    );
    ctx.clip();
    ctx.fillStyle = color(palette.base);
    ctx.fillRect(x, y, mount.apertureWidth, mount.apertureHeight);
    ctx.fillStyle = "rgb(0 0 0 / .18)";
    ctx.fillRect(x, y + mount.apertureHeight - 0.35, mount.apertureWidth, 0.35);
    ctx.fillRect(x, y, 0.35, mount.apertureHeight);
    ctx.restore();
  } else if (c.sheet) {
    ctx.fillStyle = color(palette.rebate);
    if (c.sheet.rebateMM) carrier(ctx, photo, c.sheet.rebateMM);
    if (c.hasLustre)
      await lustre(ctx, m, inset(photo, -c.sheet.rebateMM), stale);
  } else if (c.geometry) {
    // On a developed strip a negative's letters pass a share of the rebate's light, grain and
    // glow included; lighter letters are laid over the dark rebate. Blending encoded values
    // stands in for blending light, as natively. Over a picture exposed to the edges the denser
    // of the edge printer's exposure and the camera's develops, nearly.
    const marking = (rgb, shared) => {
      if (exposed) return [rgb, shared ? "darken" : "lighten"];
      const used = developed ? shared : null;
      return [used || rgb, !developed ? "source-over" : used ? "multiply" : "screen"];
    };
    const [ink, inkBlend] = marking(palette.edge, palette.edgeTransmission);
    ctx.fillStyle = color(ink);
    ctx.globalCompositeOperation = inkBlend;
    edgePrinting(ctx, c.geometry, c.edgePrinting);
    const [bar, barBlend] = marking(palette.barcode || [0, 0, 0], palette.barcodeTransmission);
    ctx.fillStyle = color(bar);
    ctx.globalCompositeOperation = barBlend;
    edgeBars(ctx, c.geometry, c.edgeBars);
    ctx.globalCompositeOperation = "source-over";
    ctx.fillStyle = color(palette.cutout);
    perforations(ctx, c.geometry, plan.perforation);
    for (const notch of c.sheetNotches?.notches || [])
      ellipse(
        ctx,
        m.width - 30 + notch.position * 20,
        m.height - notch.depth * 20,
        notch.width * 20,
        notch.depth * 40,
      );
  }
  ctx.restore();
  if (stale()) return null;
  ctx.imageSmoothingEnabled = false;
  // A developed strip already holds the photograph in place.
  if (!developed && !exposed) {
    placePhoto();
    punchPicture(ctx, plan, color(palette.cutout));
  }
  return canvas;
}

/** Places `original` inside the aperture of a finished `framed` canvas for press-to-compare,
 * keeping the finished border, developed emulsion strip and edge markings steady. */
export async function comparePrintFrame(
  original,
  framed,
  plan,
  stale = () => false,
  { colorSpace = canvasColorSpace(framed), rawColors = false } = {},
) {
  if (!plan || plan.configuration.frame === "none" || !framed) return original;
  const c = plan.configuration,
    p = plan.placement,
    m = plan.materialSize,
    palette = framePalette(plan, colorSpace);
  if (framed.width !== p.size.width || framed.height !== p.size.height) {
    return renderPrintFrame(original, plan, stale, { colorSpace, rawColors });
  }
  const canvas = document.createElement("canvas");
  canvas.width = p.size.width;
  canvas.height = p.size.height;
  const ctx = colorContext(canvas, rawColors ? "srgb" : colorSpace);
  if (!ctx) return renderPrintFrame(original, plan, stale, { colorSpace, rawColors });
  ctx.drawImage(framed, 0, 0);
  const top = canvas.height - p.image.y - p.image.height;
  ctx.drawImage(original, p.image.x, top, p.image.width, p.image.height);
  if (c.geometry?.exposesEdges === true) {
    const color = (rgb) =>
      colorSpace === "display-p3" && !rawColors
        ? `color(display-p3 ${rgb.join(" ")})`
        : `rgb(${rgb.map((v) => v * 255).join(" ")})`;
    ctx.save();
    ctx.translate(0, canvas.height);
    ctx.scale(p.scale, -p.scale);
    if (p.rotated) {
      ctx.translate(m.height, 0);
      ctx.rotate(Math.PI / 2);
    }
    ctx.fillStyle = color(palette.edge);
    ctx.globalCompositeOperation = palette.edgeTransmission ? "darken" : "lighten";
    edgePrinting(ctx, c.geometry, c.edgePrinting);
    ctx.fillStyle = color(palette.barcode || [0, 0, 0]);
    ctx.globalCompositeOperation = palette.barcodeTransmission ? "darken" : "lighten";
    edgeBars(ctx, c.geometry, c.edgeBars);
    ctx.globalCompositeOperation = "source-over";
    ctx.fillStyle = color(palette.cutout);
    perforations(ctx, c.geometry, plan.perforation);
    ctx.restore();
  }
  punchPicture(
    ctx,
    plan,
    colorSpace === "display-p3" && !rawColors
      ? `color(display-p3 ${palette.cutout.join(" ")})`
      : `rgb(${palette.cutout.map((v) => v * 255).join(" ")})`,
  );
  if (stale()) return null;
  return canvas;
}
