// Canonical vector -> launcher icons + Settings previews. No redrawing/typeface substitution.
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const path = require('node:path');
const sharp = require('sharp');
const { Resvg } = require('@resvg/resvg-js');

const assets = path.resolve(__dirname, '../../sloosh-iOS/sloosh/Resources/Assets.xcassets');
const check = process.argv.includes('--check');
const layouts = [
  { name: 'AppIcon-Winter', background: 'AppIcon', preview: 'Default', width: 780, centerY: 512, clean: [120, 410, 904, 614], winter: true },
  { name: 'AppIcon', preview: 'Classic', width: 780, centerY: 512, clean: [120, 410, 904, 614] },
  { name: 'AppIcon-Cinema', preview: 'Cinema', width: 680, centerY: 378, clean: [169, 291, 854, 467] },
];
const colors = { light: '#000000', dark: '#93f300', tinted: '#ffffff' };

// Four bold ice crystals, instead of a low-contrast scatter of snow dots.
// The two larger shapes stay readable at home-screen and Settings sizes.
// The canonical lettering and its quiet central band remain pixel-identical.
const snowflakes = [
  [194, 240, 76, -10], [766, 208, 112, 14],
  [260, 795, 109, 8], [827, 753, 72, -14],
];

function winterDecoration(mode) {
  const arm = '<path d="M0 0 V-96 M0 -54 L-29 -77 M0 -54 L29 -77"/>';
  const shape = Array.from({ length: 6 }, (_, index) => `<g transform="rotate(${index * 60})">${arm}</g>`).join('');
  const flakes = snowflakes.map(([x, y, radius, rotation]) => {
    const transform = `translate(${x} ${y}) rotate(${rotation}) scale(${radius / 100})`;
    const common = `transform="${transform}" fill="none" stroke-linecap="round" stroke-linejoin="round"`;
    if (mode === 'light') {
      // Deep evergreen ink contrasts with the lime field at 58/60 pt.
      // A single, boldly drawn silhouette keeps the individual branches clear.
      return `<g ${common} stroke="#365500" stroke-width="18">${shape}</g>`;
    }
    const stroke = mode === 'tinted' ? '#a9a9a9' : '#cbdfd7';
    const opacity = mode === 'tinted' ? '.86' : '.84';
    return `<g ${common} stroke="${stroke}" stroke-width="18" opacity="${opacity}">${shape}</g>`;
  }).join('');
  const svg = `<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">${flakes}</svg>`;
  return new Resvg(svg).render().asPng();
}

// Design regression check: compare each crystal with the same clean background
// after downsampling to actual home-screen / Settings dimensions. This is a local
// contrast measure for recognizability, not an accessibility conformance claim.
function relativeLuminance(pixels, offset) {
  const linear = value => {
    const v = value / 255;
    return v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4;
  };
  return 0.2126 * linear(pixels[offset]) + 0.7152 * linear(pixels[offset + 1]) + 0.0722 * linear(pixels[offset + 2]);
}

async function verifySnowAtLauncherSize(winter, classic, mode) {
  for (const size of [58, 60, 174, 180]) {
    const [painted, clean] = await Promise.all([winter, classic].map(input => sharp(input).resize(size, size).raw().toBuffer()));
    for (const [x, y, radius] of snowflakes) {
      const minX = Math.max(0, Math.floor((x - radius * 1.1) * size / 1024));
      const maxX = Math.min(size, Math.ceil((x + radius * 1.1) * size / 1024));
      const minY = Math.max(0, Math.floor((y - radius * 1.1) * size / 1024));
      const maxY = Math.min(size, Math.ceil((y + radius * 1.1) * size / 1024));
      let strong = 0;
      for (let row = minY; row < maxY; row++) {
        for (let col = minX; col < maxX; col++) {
          const offset = (row * size + col) * 3;
          const a = relativeLuminance(painted, offset), b = relativeLuminance(clean, offset);
          if ((Math.max(a, b) + 0.05) / (Math.min(a, b) + 0.05) >= 3) strong++;
        }
      }
      assert(strong >= (maxX - minX) * (maxY - minY) * 0.12,
        `${mode} ${size}px: crystal at ${x},${y} loses contrast at launcher size`);
    }
  }
}

async function output(relative, png) {
  const file = path.join(assets, relative);
  if (check) {
    const stored = await fs.readFile(file);
    const metadata = await sharp(stored).metadata();
    assert.equal(metadata.width, 1024, `${relative}: width`);
    assert.equal(metadata.height, 1024, `${relative}: height`);
    assert.equal(metadata.hasAlpha, false, `${relative}: launcher artwork must be opaque`);
    assert((await sharp(stored).raw().toBuffer()).equals(await sharp(png).raw().toBuffer()),
      `${relative}: out of sync with LogoText; run npm run generate in tools/branding`);
  } else {
    await fs.writeFile(file, png);
  }
  console.log(`${check ? 'PASS' : 'Updated'} ${relative}`);
}

// SwiftUI glass needs a Shape. Convert the canonical absolute M/L/C contours
// at build-tool time, reversing the five holes for nonzero winding.
async function launchShape(svg, [, width, height]) {
  const paths = [...svg.matchAll(/<path\b[^>]*\bd="([^"]+)"/g)];
  assert.equal(paths.length, 1);
  const contours = paths[0][1].trim().split(/(?=M)/);
  assert.equal(contours.length, 6, 'Review winding if the wordmark changes');
  const code = [];
  const point = ([x, y]) => `.init(x: ${x}, y: ${y})`;
  for (const [index, contour] of contours.entries()) {
    const tokens = contour.trim().split(/[\s,]+/);
    const readPoint = () => {
      const pair = [Number(tokens.shift()), Number(tokens.shift())];
      assert(pair.every(Number.isFinite), 'Expected absolute SVG coordinates');
      return pair;
    };
    assert.equal(tokens.shift(), 'M');
    const start = readPoint();
    let from = start, command = 'L';
    const edges = [];
    while (tokens.length) {
      if (['L', 'C'].includes(tokens[0])) command = tokens.shift();
      const controls = command === 'C' ? [readPoint(), readPoint()] : [];
      const to = readPoint();
      edges.push({from, to, controls});
      from = to;
    }
    assert.deepEqual(from, start);
    code.push(`        path.move(to: ${point(start)})`);
    for (const edge of index ? edges.reverse() : edges) {
      const end = point(index ? edge.from : edge.to);
      const [a, b] = index ? edge.controls.reverse() : edge.controls;
      code.push(a
        ? `        path.addCurve(to: ${end}, control1: ${point(a)}, control2: ${point(b)})`
        : `        path.addLine(to: ${end})`);
    }
    code.push('        path.closeSubpath()');
  }
  const file = path.resolve(assets, '../../Sources/UI/Shared/LaunchWordmark.swift');
  const source = `// Generated from LogoText by tools/branding/generate.cjs.
import SwiftUI

struct LaunchWordmark: Shape {
    static let aspect: CGFloat = ${width} / ${height}

    func path(in rect: CGRect) -> Path {
        Self.outline.applying(CGAffineTransform(translationX: rect.minX, y: rect.minY)
            .scaledBy(x: rect.width / ${width}, y: rect.height / ${height}))
    }

    private static let outline: Path = {
        var path = Path()
${code.join('\n')}
        return path
    }()
}
`;
  if (check) assert.equal(await fs.readFile(file, 'utf8'), source, 'Regenerate LaunchWordmark from LogoText');
  else await fs.writeFile(file, source);
  console.log(`${check ? 'PASS' : 'Updated'} LaunchWordmark.swift`);
}

async function main() {
  const svg = await fs.readFile(path.join(assets, 'LogoText.imageset/sloosh.svg'), 'utf8');
  const viewBox = svg.match(/viewBox="0 0 ([\d.]+) ([\d.]+)"/);
  assert(viewBox, 'Canonical SVG must declare its aspect ratio');
  await launchShape(svg, viewBox);
  for (const layout of layouts) {
    const contents = JSON.parse((await fs.readFile(path.join(assets, `${layout.name}.appiconset/Contents.json`), 'utf8')).replace(/^\uFEFF/, ''));
    assert.deepEqual(contents.images.map(x => x.filename).sort(), ['dark.png', 'light.png', 'tinted.png']);
    for (const [mode, color] of Object.entries(colors)) {
      const background = await fs.readFile(path.join(__dirname, 'backgrounds', `${layout.background ?? layout.name}-${mode}.png`));
      const [x0, y0, x1, y1] = layout.clean;
      const patch = await sharp(background).extract({ left: x0, top: y0, width: x1 - x0, height: y1 - y0 }).raw().toBuffer();
      for (let i = 0; i < patch.length; i += 3) {
        assert(mode === 'light' ? patch[i + 1] >= 253 : mode === 'tinted' ? patch[i] + patch[i + 1] + patch[i + 2] === 0 : patch[i] === patch[i + 1] && patch[i] === patch[i + 2],
          `${layout.name}-${mode}: background layer must not contain old lettering`);
      }
      const height = Math.round(layout.width * Number(viewBox[2]) / Number(viewBox[1]));
      const colored = svg.replace(/fill="#[0-9a-f]+"/gi, `fill="${color}"`);
      const raster = new Resvg(colored, { fitTo: { mode: 'width', value: layout.width * 4 } }).render().asPng();
      const lettering = await sharp(raster).resize(layout.width, height).png().toBuffer();
      const letterLayer = {
        input: lettering, left: Math.round((1024 - layout.width) / 2), top: Math.round(layout.centerY - height / 2),
      };
      const layers = layout.winter ? [{ input: winterDecoration(mode), left: 0, top: 0 }, letterLayer] : [letterLayer];
      const png = await sharp(background).composite(layers).removeAlpha().png().toBuffer();
      if (layout.winter) {
        const original = await sharp(background).composite([letterLayer]).removeAlpha().png().toBuffer();
        const band = { left: 0, top: 390, width: 1024, height: 250 };
        const pixels = await sharp(png).extract(band).raw().toBuffer();
        const originalPixels = await sharp(original).extract(band).raw().toBuffer();
        assert(pixels.equals(originalPixels), `${mode}: snow must not change the original wordmark band`);
        await verifySnowAtLauncherSize(png, original, mode);
      }
      await output(`${layout.name}.appiconset/${mode}.png`, png);
      if (mode === 'light') await output(`AppIconPreview-${layout.preview}.imageset/icon.png`, png);
    }
  }
}
main().catch(error => { console.error(error); process.exitCode = 1; });
