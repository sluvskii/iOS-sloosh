// Fixed cross-platform icon renderer. Native SIMD compositing/resampling can
// round translucent gradient pixels differently on x64 and arm64. Use the same
// pinned WebAssembly SVG renderer and integer area sampling/source-over on both.
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const { PNG } = require('pngjs');
const { initWasm, Resvg } = require('@resvg/resvg-wasm');
let initialization;

function init() {
  return initialization ??= fs.readFile(require.resolve('@resvg/resvg-wasm/index_bg.wasm')).then(initWasm);
}
function decode(png) {
  const img = PNG.sync.read(Buffer.from(png));
  assert.equal(img.depth, 8, 'Brand asset must use 8-bit channels');
  return img;
}
async function render(svg, options = {}) {
  await init();
  const view = new Resvg(svg, options);
  try {
    const rendered = view.render();
    try { return decode(rendered.asPng()); }
    finally { rendered.free(); }
  } finally { view.free(); }
}
function rgb(image) {
  const data = Buffer.alloc(image.width * image.height * 3);
  for (let i = 0, j = 0; i < image.data.length; i += 4, j += 3) {
    assert.equal(image.data[i + 3], 255, 'Brand background and final icon must be entirely opaque');
    data[j] = image.data[i];
    data[j + 1] = image.data[i + 1];
    data[j + 2] = image.data[i + 2];
  }
  return data;
}
function encodeRGB(image) {
  return PNG.sync.write({width: image.width, height: image.height, data: rgb(image)}, {colorType: 2, inputColorType: 2, filterType: 1, deflateStrategy: 0});
}
function roundedDivide(n, d) { return Math.floor((n + Math.floor(d / 2)) / d); }

// Exact premultiplied-alpha area integration; all weights are integer overlap
// lengths in the common source/destination pixel lattice. No host SIMD/Lanczos or OS graphics frameworks participate in shipping pixels.
function areaResize(source, width, height) {
  assert(source.width >= width && source.height >= height);
  const data = Buffer.alloc(width * height * 4);
  const denominator = source.width * source.height;
  assert(denominator * 255 * 255 < Number.MAX_SAFE_INTEGER);
  for (let y = 0; y < height; y++) {
    const top = y * source.height, bottom = top + source.height;
    const minY = Math.floor(top / height), maxY = Math.ceil(bottom / height);
    for (let x = 0; x < width; x++) {
      const left = x * source.width, right = left + source.width;
      const minX = Math.floor(left / width), maxX = Math.ceil(right / width);
      let a = 0, r = 0, g = 0, b = 0;
      for (let sy = minY; sy < maxY; sy++) {
        const wy = Math.min(bottom, (sy + 1) * height) - Math.max(top, sy * height);
        for (let sx = minX; sx < maxX; sx++) {
          const wx = Math.min(right, (sx + 1) * width) - Math.max(left, sx * width);
          const i = (sy * source.width + sx) * 4;
          const weight = wx * wy * source.data[i + 3];
          a += weight;
          r += weight * source.data[i];
          g += weight * source.data[i + 1];
          b += weight * source.data[i + 2];
        }
      }
      const i = (y * width + x) * 4;
      data[i + 3] = roundedDivide(a, denominator);
      if (a !== 0) {
        data[i] = roundedDivide(r, a);
        data[i + 1] = roundedDivide(g, a);
        data[i + 2] = roundedDivide(b, a);
      }
    }
  }
  return {width, height, data};
}
function region(image, {left, top, width, height}) {
  assert(left >= 0 && top >= 0 && left + width <= image.width && top + height <= image.height);
  const data = Buffer.alloc(width * height * 4);
  for (let y = 0; y < height; y++) {
    const start = ((top + y) * image.width + left) * 4;
    image.data.copy(data, y * width * 4, start, start + width * 4);
  }
  return {width, height, data};
}
function composeOpaque(background, layers) {
  const data = Buffer.from(background.data);
  const width = background.width, height = background.height;
  for (const {input, left, top} of layers) {
    assert(left >= 0 && top >= 0 && left + input.width <= width && top + input.height <= height);
    for (let y = 0; y < input.height; y++) {
      for (let x = 0; x < input.width; x++) {
        const src = (y * input.width + x) * 4;
        const alpha = input.data[src + 3];
        if (!alpha) continue;
        const dst = ((y + top) * width + x + left) * 4;
        assert.equal(data[dst + 3], 255);
        for (let c = 0; c < 3; c++) {
          data[dst + c] = roundedDivide(input.data[src + c] * alpha + data[dst + c] * (255 - alpha), 255);
        }
      }
    }
  }
  return {width, height, data};
}
module.exports = {decode, render, rgb, encodeRGB, areaResize, region, composeOpaque};
