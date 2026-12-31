// Winter-only art and checks. The default SVG is directly editable and opens in
// ordinary vector editors; generate alternate appearances from the same shapes.
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const path = require('node:path');
const sharp = require('sharp');
const { Resvg } = require('@resvg/resvg-js');

const sourceColors = ['#177361', '#248876', '#66ad76', '#89c46c', '#bcdedc', '#f3ffff', '#def4ef', '#bfdcd7'];
const palettes = {
  light: sourceColors,
  dark: ['#104039', '#17483e', '#214235', '#273c33', '#6fa6a9', '#e3f9f4', '#b6deda', '#91bfbf'],
  tinted: ['#303030', '#303030', '#292929', '#242424', '#909090', '#ebebeb', '#c4c4c4', '#a9a9a9'],
};

async function winterLayers(mode) {
  const source = await fs.readFile(path.join(__dirname, 'winter-frost.svg'), 'utf8');
  const map = new Map(sourceColors.map((key, index) => [key, palettes[mode][index]]));
  const svg = source.replace(/#[0-9a-f]{6}\b/gi, match => map.get(match) ?? match);
  const fields = svg.replace(/<g id="edge-crystals">[\s\S]*?<\/g>/, '');
  assert.notEqual(svg, fields, 'the winter SVG must have a separate crystal layer');
  const render = markup => new Resvg(markup).render().asPng();
  return { art: render(svg), fields: render(fields) };
}

const linear = value => { const v = value / 255; return v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4; };
function luma(pixels, i) {
  return 0.2126 * linear(pixels[i]) + 0.7152 * linear(pixels[i + 1]) + 0.0722 * linear(pixels[i + 2]);
}

// Evaluate the actual pale crystal against the same colored field without
// its branches. A dark replacement cannot pass by virtue of absolute contrast.
// Use the tangent-safe interior of the iOS squircle; do not score hidden corners.
async function verifySnowAtLauncherSize(winter, fieldsOnly, mode) {
  for (const size of [58, 60, 174, 180]) {
    const [painted, clean] = await Promise.all([winter, fieldsOnly].map(input =>
      sharp(input).resize(size, size).removeAlpha().raw().toBuffer()));
    for (const [label, rect] of [['crown', [.40, .01, .985, .37]], ['sill', [.01, .66, .40, .995]]]) {
      let bright = 0, strong = 0, dark = 0, eligible = 0, peak = 1;
      for (let y = Math.ceil(rect[1] * size); y < rect[3] * size; y++) {
        for (let x = Math.ceil(rect[0] * size); x < rect[2] * size; x++) {
          const nx = Math.abs((x + .5) / size * 2 - 1), ny = Math.abs((y + .5) / size * 2 - 1);
          if (nx ** 4 + ny ** 4 > .94) continue;
          eligible++;
          const off = (y * size + x) * 3, a = luma(painted, off), b = luma(clean, off);
          if (a - b > .06) bright++;
          const contrast = (a + .05) / (b + .05);
          peak = Math.max(peak, contrast);
          if (contrast >= 3) strong++;
          // Lanczos can ring slightly below the field at bright boundaries.
          if (a + .04 < b) dark++;
          if (mode === 'tinted') assert(painted[off] === painted[off + 1] && painted[off] === painted[off + 2], 'tinted art is achromatic');
        }
      }
      assert(bright >= eligible * .15 && strong >= eligible * .035 && peak >= 3.25 && dark <= eligible * .035,
        mode + ' ' + size + 'px ' + label + ': insufficient visible frost (' + bright + '/' + strong + '/' + eligible + ', ' + peak + ')');
    }
  }
}

module.exports = { winterLayers, verifySnowAtLauncherSize };
