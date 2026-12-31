const assert = require('node:assert/strict');
const { decode, render, rgb, encodeRGB, areaResize, region, composeOpaque } = require('./raster.cjs');
const image = (width, height, rgba) => ({width, height, data: Buffer.from(rgba)});

async function main() {
  // Transparent RGB cannot contaminate the visible red subpixel.
  const mixed = image(2, 1, [255, 0, 0, 255, 0, 0, 255, 0]);
  assert.deepEqual([...areaResize(mixed, 1, 1).data], [255, 0, 0, 128]);
  // Non-integer target ratio: the center pixel contributes half to each.
  const stripes = image(3, 1, [0, 0, 0, 255, 240, 150, 90, 255, 0, 0, 0, 255]);
  assert.deepEqual([...areaResize(stripes, 2, 1).data], [80, 50, 30, 255, 80, 50, 30, 255]);
  const bg = image(2, 1, [0, 0, 100, 255, 60, 120, 180, 255]);
  const fg = image(1, 1, [255, 1, 0, 128]);
  const frame = composeOpaque(bg, [{input: fg, left: 0, top: 0}]);
  assert.deepEqual([...frame.data], [128, 1, 50, 255, 60, 120, 180, 255]);
  assert.deepEqual([...bg.data], [0, 0, 100, 255, 60, 120, 180, 255]);
  assert.deepEqual([...region(frame, {left: 1, top: 0, width: 1, height: 1}).data], [60, 120, 180, 255]);
  const roundtrip = decode(encodeRGB(frame));
  assert.equal(roundtrip.colorType, 2);
  assert(rgb(roundtrip).equals(rgb(frame)));
  assert.throws(() => rgb(mixed), /opaque/);

  // The actual portable raster path (including translucent gradients).
  const svg = '<svg xmlns="http://www.w3.org/2000/svg" width="32" height="32"><defs><radialGradient id="g"><stop stop-color="#648"/><stop offset="1" stop-color="#2ab" stop-opacity="0"/></radialGradient></defs><rect width="32" height="32" fill="url(#g)"/></svg>';
  const a = await render(svg), b = await render(svg);
  assert(a.data.equals(b.data));
  assert(a.data.some((value, i) => i % 4 === 3 && value > 0 && value < 255));
  console.log('PASS deterministic raster geometry, premultiplied sampling, composite, opaque PNG and SVG gradient');
}
main().catch(error => {console.error(error);process.exitCode=1;});
