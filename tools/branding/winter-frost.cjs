// A flat seasonal SVG drives the native glass layer and conventional previews.
// Real glass comes from Icon Composer, not baked highlights or filtering.
const assert = require('node:assert/strict');
const fs = require('node:fs/promises');
const path = require('node:path');
const { PNG } = require('pngjs');
const { decode, render, rgb, areaResize } = require('./raster.cjs');
const centers = [
  [193,280,38],[399,153,29],[646,262,34],[826,181,44],[885,349,25],
  [138,708,27],[309,839,41],[524,722,33],[706,863,31],[856,697,39],
];
const snowFile=path.join(__dirname,'winter-frost.svg');
const packageDir=path.join(__dirname,'../../sloosh-iOS/sloosh/Resources/AppIcon-Winter.icon');
const size=1024;
async function snowSource(){ return fs.readFile(snowFile,'utf8'); }
async function snowMask(){
  // Pinned WASM oversampling: preserves clean alpha on the small branches.
  const source=await snowSource();
  const art=areaResize(await render(source,{fitTo:{mode:'width',value:2048}}),size,size);
  assertFlatSnow(art);
  return art;
}
function assertFlatSnow(art){
  assert.equal(art.width,size);assert.equal(art.height,size);
  let covered=0,fullyOpaque=0; const hits=Array(centers.length).fill(0);
  for(let y=0;y<size;y++)for(let x=0;x<size;x++){
    const off=(y*size+x)*4,a=art.data[off+3];if(!a)continue;
    assert(art.data[off]===255&&art.data[off+1]===255&&art.data[off+2]===255,'Only white source snow, no baked highlights or shadows');
    const nx=Math.abs((x+.5)/512-1),ny=Math.abs((y+.5)/512-1);
    assert(nx**4+ny**4 < .92,'Every flake stays inside the launcher mask');
    assert(y<390||y>=640,'Snow must not touch the exact original wordmark band');
    const k=centers.findIndex(([cx,cy,r]) => Math.hypot(x+.5-cx,y+.5-cy) <= r*1.14+2);
    assert(k>=0,'No extraneous texture, shadow, or large flake');
    covered++;if(a===255){hits[k]++;fullyOpaque++;}
  }
  assert(covered>0 && fullyOpaque>1000 && covered<size*size*.03,'Small, crisp snow silhouettes, not an overlay');
  assert(hits.every((n,i)=>n>centers[i][2]**2*.43),`All ten flakes are fully opaque in their interiors: ${hits}`);
}
async function winterLayers(mode) {
  const source=await snowSource();
  // Flat settings/legacy/feed artwork: use the same silhouettes. A muted
  // green keyline separates pale shapes from saturated lime without pretending
  // to reproduce system reflections. Actual .icon assets have no keyline.
  const color={light:'#fafff2',dark:'#e3faee',tinted:'#e5e5e5'}[mode];
  const fill=source.replaceAll('#ffffff',color);
  if(mode==='light'){
    const extract=svg=>svg.replace(/^<svg[^>]*>\s*/,'').replace(/<\/svg>\s*$/,'');
    const contour=source.replaceAll('#ffffff','#a8dc6c').replaceAll('stroke-width="0.22"','stroke-width="0.270"');
    return {art:await render(`<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024"><g opacity=".38">${extract(contour)}</g>${extract(fill)}</svg>`)};
  }
  return {art:await render(fill)};
}
const linear = value => { const v = value / 255; return v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4; };
function luma(pixels, i) {return 0.2126*linear(pixels[i])+0.7152*linear(pixels[i+1])+0.0722*linear(pixels[i+2]);}
// Check *each* small flake at all launcher sizes, rather than expecting the
// previous oversized corner crystals to fill a prescribed region.
async function verifySnowAtLauncherSize(winter, original, mode) {
  for (const n of [58,60,174,180]) {
    const [painted,clean]=[winter,original].map(im=>rgb(areaResize(im,n,n)));
    for (const [cx,cy,r] of centers) {
      let bright=0, peak=0, maxColorDelta=0, dark=0;
      for(let y=Math.max(0,Math.floor((cy-r*1.20)*n/size));y<Math.min(n,Math.ceil((cy+r*1.20)*n/size));y++)for(let x=Math.max(0,Math.floor((cx-r*1.20)*n/size));x<Math.min(n,Math.ceil((cx+r*1.20)*n/size));x++){
        const off=(y*n+x)*3,delta=luma(painted,off)-luma(clean,off);
        peak=Math.max(peak,delta);if(delta>(mode==='light'?.018:.075))bright++;if(delta<-.04)dark++;
        maxColorDelta=Math.max(maxColorDelta,...[0,1,2].map(c=>Math.abs(painted[off+c]-clean[off+c])));
        if(mode==='tinted')assert(painted[off]===painted[off+1]&&painted[off]===painted[off+2],'Tinted snow must be achromatic');
      }
      assert(bright >= (n<=60?1:4) && peak >= (mode==='light'?.028:.15) && maxColorDelta >= (mode==='light'?24:35), `${mode} ${n}px: visible flake required at (${cx},${cy}), bright=${bright}, peak=${peak}, ΔRGB=${maxColorDelta}`);
      assert(dark<= (n<=60?2:12),`${mode} ${n}px: dark substitute for white snow at (${cx},${cy})`);
    }
  }
}
function solid(c){return {solid:c};}
function srgb(hex){return 'extended-srgb:'+hex.match(/../g).map(c=>(parseInt(c,16)/255).toFixed(5)).join(',')+',1.00000';}
function gradient(a,b){return {'linear-gradient':[srgb(a),srgb(b)]};}
// Format follows Apple's official AlternateAppIcon and Landmarks samples.
// Explicit native glass per layer; system mono/clear/tinted rendering derives
// from verified light/dark fills (not from an undocumented custom appearance).
const manifest={
  'fill-specializations':[
    {value:gradient('c8ff55','a8fe09')},
    {appearance:'dark',value:gradient('191919','000000')},
  ],
  groups:[
    {
      'blend-mode':'normal',
      'blur-material':.25,
      layers:[{ 'image-name':'Snow.png',name:'Snow',glass:true,opacity:1,
        'fill-specializations':[{value:solid(srgb('f8fff4'))},{appearance:'dark',value:solid(srgb('e8fff3'))}] }],
      lighting:'individual',shadow:{kind:'neutral',opacity:.5},specular:true,
      translucency:{enabled:true,value:.5},
    },
    {
      'blend-mode':'normal',
      layers:[{ 'image-name':'Wordmark.png',name:'SLOOSH',glass:true,opacity:1,
        'fill-specializations':[{value:solid(srgb('000000'))},{appearance:'dark',value:solid(srgb('93f300'))}] }],
      lighting:'individual',shadow:{kind:'neutral',opacity:.25},specular:true,
      translucency:{enabled:false,value:.5},
    },
  ],
  'supported-platforms':{circles:['watchOS'],squares:'shared'},
};
function rgbaPNG(im){return PNG.sync.write({width:im.width,height:im.height,data:im.data},{colorType:6,inputColorType:6,filterType:1,deflateStrategy:0});}
function wordmarkCanvas(letterLayer){
  const transparent={width:size,height:size,data:Buffer.alloc(size*size*4)};
  const {input,left,top}=letterLayer;
  assert.equal(input.width,780);assert(left===122&&top>=390&&top+input.height<=640,'Canonical icon wordmark layout');
  for(let row=0;row<input.height;row++){
    const from=row*input.width*4,to=((top+row)*size+left)*4;
    input.data.copy(transparent.data,to,from,from+input.width*4);
  }
  return transparent;
}
async function composerPackage(letterLayer,check){
 const assets=path.join(packageDir,'Assets');
 const snow=await snowMask(),mark=wordmarkCanvas(letterLayer);
 assert(mark.data.some((v,i)=>i%4===3&&v===255),'Opaque wordmark silhouette');
 assert(mark.data.every((v,i)=>i%4===3||v===0),'Unchanged black wordmark, no baked effects');
 if(!check)await fs.mkdir(assets,{recursive:true});
 for(const [name,im] of [['Snow.png',snow],['Wordmark.png',mark]]){
   const file=path.join(assets,name);
   if(check){const stored=decode(await fs.readFile(file));assert.equal(stored.colorType,6);assert.equal(stored.width,size);assert.equal(stored.height,size);assert(stored.data.equals(im.data),`${name}: native layer is stale; regenerate branding`);}
   else await fs.writeFile(file,rgbaPNG(im));
 }
 const file=path.join(packageDir,'icon.json'),json=JSON.stringify(manifest,null,2)+'\n';
 if(check){assert.equal(await fs.readFile(file,'utf8'),json,'Native glass manifest must remain in sync');assert.deepEqual((await fs.readdir(assets)).sort(),['Snow.png','Wordmark.png']);}
 else await fs.writeFile(file,json);
 console.log(`${check?'PASS':'Updated'} AppIcon-Winter.icon — native glass manifest and flat registered RGBA layer inputs`);
}
module.exports={winterLayers,verifySnowAtLauncherSize,composerPackage};
