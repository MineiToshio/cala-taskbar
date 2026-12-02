// brief-v12 §4: previews and switcher cards from the app defaults on a depicted 1512 × 982 display, scaled by s.
const assert=require('node:assert/strict');const {launch,watch,run,gotoHome}=require('./_v12lib.cjs');
const contract=require('./replica-contract.cjs');
const [url,engine]=process.argv.slice(2);
// Phone: the depicted screen is 390 ÷ s wide, so SwitcherLayout picks 2 columns at 360 × s.
const rows=[['hero',1280,720,176,151],['hero',1440,900,223,191],['hero',1920,1080,288,247],['taskbar',1440,900,248,213],['hero',390,844,171,151]];
run(async()=>{const b=await launch(engine);try{
  const p=await b.newPage({locale:'en-US',reducedMotion:'reduce'});const errors=watch(p);
  assert.equal(contract.behaviors['size-previewWidth'][0],420);assert.equal(contract.behaviors['size-switcherMaxCard'][0],360);
  for(const [scene,w,h,preview,card] of rows){
    await p.setViewportSize({width:w,height:h});await gotoHome(p,url);
    const r=await p.evaluate(([name])=>{const s=displays[name];void s;s.resize();
      s.preview('browser');const panel=s.previewPanel,thumb=panel.querySelector('.window-thumb').getBoundingClientRect(),head=panel.querySelector('.peek-title').getBoundingClientRect();
      const n=panel.querySelectorAll('.peek-card').length;s.closePreview();
      const extra=s.switchWindows().slice(4).map(i=>s.windows.find(w=>w.id===i.id)).filter(Boolean);for(const w of extra)w.closed=true;if(extra.length)s.renderWindows();
      s.openSwitcher();const sr=s.switcher.getBoundingClientRect(),reg=name==='hero'?s.region():s.root.getBoundingClientRect(),fits=sr.top>=reg.top-1&&sr.bottom<=reg.bottom-(name==='hero'?0:48)+1;const cards=s.switcher.querySelectorAll('.switch-card').length,cw=s.switcher.querySelector('.window-thumb').getBoundingClientRect().width,cols=+getComputedStyle(s.switcher).getPropertyValue('--columns');s.closeSwitcher();
      return {fits,n,thumb:thumb.width,head:head.height,cards,cw,cols,want:switcherLayout(cards,Math.min(1512,(name==='hero'?s.region().width:s.root.clientWidth)/s.depictScale())).cols,scale:s.depictScale()};},[scene]);
    assert.equal(r.n,2,scene+' '+w+' cards');
    assert.ok(Math.abs(r.thumb-preview)<=2,`${scene} ${w}: preview ${r.thumb} vs ${preview}`);
    assert.ok(Math.abs(r.head-28)<=1,'header 28');
    assert.ok(r.cards<=4);// The grid never leaves the screen: on a short screen it shrinks below the table value (SwitcherLayout's byH).
    assert.ok(r.fits,`${scene} ${w}: switcher inside the screen`);
    if(r.cards===4)assert.ok(Math.abs(r.cw-card)<=2||r.cw<card,`${scene} ${w}: switcher ${r.cw} vs ${card}`);
    assert.equal(r.cols,r.want,'columns from SwitcherLayout');
    console.log(engine,scene,w+'×'+h,'s',r.scale.toFixed(3),'· vista previa',Math.round(r.thumb),'· selector',Math.round(r.cw),'×',r.cols,'columnas ('+r.cards+' ventanas)'+(Math.abs(r.cw-card)>2?' · ajustado a la altura de la pantalla (tabla '+card+')':''));
  }
  assert.deepEqual(errors,[]);
}finally{await b.close();}});
