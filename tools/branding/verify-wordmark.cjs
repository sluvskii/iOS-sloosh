// Render the production source against the owner's original SVG, not an image
// regenerated from the production path (which would repeat a damaged S).
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const path = require('node:path');
const { render } = require('./raster.cjs');

async function mask(svg, width) {
  const image = await render(svg, {fitTo: {mode: 'width', value: width}});
  const data = Buffer.alloc(image.width * image.height);
  for (let i = 0; i < data.length; i++) data[i] = image.data[i * 4 + 3];
  return {data, info: {width: image.width, height: image.height}};
}
async function main() {
  const canonical = await fs.readFile(path.join(__dirname, '../../sloosh-iOS/sloosh/Resources/Assets.xcassets/LogoText.imageset/sloosh.svg'), 'utf8');
  const designer = await fs.readFile(path.join(__dirname, 'fixtures/sloosh-wordmark-designer.svg'), 'utf8');
  // Same optical center and aspect as the design, with an isotropic 0.5%
  // transparent guard on every side. This preserves the capsule/layout metrics.
  const reference = designer.replace(/(<svg\b[^>]*>)/, '$1<g transform="translate(3.125 .865) scale(.99)">')
    .replace('</svg>', '</g></svg>');
  assert(canonical.includes('viewBox="0 0 625 173"'));
  for (const width of [40, 43, 80, 87, 108, 119, 130, 231, 324, 625, 1250, 2500]) {
    const [expected, actual] = await Promise.all([mask(reference, width), mask(canonical, width)]);
    assert.deepEqual(actual.info, expected.info);
    let absoluteError = 0, notable = 0;
    for (let i = 0; i < actual.data.length; i++) {
      const delta = Math.abs(expected.data[i] - actual.data[i]);
      absoluteError += delta;
      if (delta > 8) notable++;
    }
    // Harmless subpixel/tessellation variance, not a crop or redrawn contour.
    assert(absoluteError / actual.data.length <= 0.12 && notable <= Math.max(1, actual.data.length * 0.00006),
      `LogoText at ${width}px must retain the designer's S, counters and full silhouette`);
    if (width === 1250) {
      // The unpadded 2857 source touched the image edges.
      const {height} = actual.info;
      for (let x = 0; x < width; x++) assert(actual.data[x] === 0 && actual.data[(height-1)*width+x] === 0);
      for (let y = 0; y < height; y++) assert(actual.data[y*width] === 0 && actual.data[(y+1)*width-1] === 0);
    }
  }
  console.log('PASS LogoText matches designer reference at 12 sizes, with an unclipped antialias guard');
}
main().catch(error => {console.error(error);process.exitCode=1;});
