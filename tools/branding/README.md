# Brand asset generation

`LogoText.imageset/sloosh.svg` is the single source of truth for the Latin wordmark.
Launch/auth/About already reference this vector directly. Launcher icons are separate
raster assets: regenerate them whenever the SVG changes.

```sh
cd tools/branding
npm ci
npm run generate
npm test
```

The pinned Resvg WebAssembly renderer rasterizes the exact vector at 4×, then
integer premultiplied-alpha area integration downsamples for antialiased 1024px
icons. Integer source-over compositing and a pure-JS PNG codec deliberately avoid
architecture-specific rounding in native graphics libraries. The generator and
check use identical locked dependencies on Linux and macOS, with no pixel-error
allowance for stored icons. The original light/dark/tinted colors, horizontal centering,
wordmark width and cinema seats are preserved. Aspect ratio follows the SVG; no
font approximation or independent redraw. Generated icons are opaque RGB, without
pre-rounded corners (iOS supplies the mask). Settings previews are identical to the
light launcher artwork. Background PNGs are clean source layers restored from the
existing icon art, with the old wordmark removed; do not replace them with rendered
icons or old lettering will come back behind future revisions.

The seasonal `AppIcon-Winter` is the primary icon. The layered `AppIcon-Winter.icon`
package contains two registered, transparent 1024px PNG inputs (small white snow
silhouettes from `winter-frost.svg`, and the exact canonical wordmark). Both have
native Icon Composer glass enabled; the snow additionally has group translucency.
The wordmark remains opaque for legibility. `icon.json` follows the fields used
in Apple's Icon Composer sample projects (AlternateAppIcon and Landmarks). The
system renders its glass, including appearance changes; these effects are not
baked into the source layer PNGs. The conventional `AppIcon-Winter.appiconset`
light/dark/tinted art and Settings preview remain synchronized deterministic
flat renditions for feed artwork/legacy consumers, not screenshots of system glass.
The original `AppIcon` remains the undecorated selectable «Классическая» (and
keeps its existing public-feed URL); changing the canonical wordmark regenerates
its lettering as well. All appearances and registered native inputs are checked.
CI's Mac asset compilation is the compatibility gate for the actual native icon.

«Кириллица» and «Символ» are intentionally distinct alternate icon designs, not
outdated copies of the Latin wordmark. Their artwork, asset identifiers and selection
behavior remain unchanged.

`npm test` also verifies the integer raster arithmetic and compositing, compares
decoded pixels rather than PNG compression bytes, checks size,
opacity, all three appearances, preview synchronization, and lettering-free source
backgrounds. CI runs this check before the iOS build. Dependencies are development
only and are not bundled into the app.
