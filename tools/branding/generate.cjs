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

const { winterLayers, verifySnowAtLauncherSize } = require('./winter-frost.cjs');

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
      const frost = layout.winter ? await winterLayers(mode) : null;
      const layers = frost ? [{ input: frost.art, left: 0, top: 0 }, letterLayer] : [letterLayer];
      const png = await sharp(background).composite(layers).removeAlpha().png().toBuffer();
      if (layout.winter) {
        const original = await sharp(background).composite([letterLayer]).removeAlpha().png().toBuffer();
        const band = { left: 0, top: 390, width: 1024, height: 250 };
        const pixels = await sharp(png).extract(band).raw().toBuffer();
        const originalPixels = await sharp(original).extract(band).raw().toBuffer();
        assert(pixels.equals(originalPixels), `${mode}: snow must not change the original wordmark band`);
        const fieldsOnly = await sharp(background).composite([{ input: frost.fields, left: 0, top: 0 }, letterLayer]).removeAlpha().png().toBuffer();
        await verifySnowAtLauncherSize(png, fieldsOnly, mode);
      }
      await output(`${layout.name}.appiconset/${mode}.png`, png);
      if (mode === 'light') await output(`AppIconPreview-${layout.preview}.imageset/icon.png`, png);
    }
  }
}
main().catch(error => { console.error(error); process.exitCode = 1; });
