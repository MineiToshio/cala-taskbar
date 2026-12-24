// brief-v12 §6 and the v12 fix round: the pointer pace, sampled every frame through the hero tour and each Show demo.
// About 400 ms before each action, intermediate surfaces visible for 1.4 s, Finder clicked within about 3 s,
// and no frame faster than 1000 px/s as an outside sampler measures it.
const assert=require('node:assert/strict');const {launch,watch,run,gotoHome}=require('./_v12lib.cjs');
const {tourPace}=require('./replica-contract.cjs');
const [url,engine]=process.argv.slice(2);
// Records every visible guide pointer per animation frame, plus the surfaces and the Zones overlay of its scene.
const sampler=()=>{
  window.__frames=[];
  const surfaces=s=>[s.previewPanel,s.switcher,s.flyout,s.nativeMenu].some(n=>n&&!n.hidden);
  const loop=t=>{
    const rows=[];
    for(const p of document.querySelectorAll('.tour-pointer')){
      if(p.hidden||+getComputedStyle(p).opacity<.05)continue;
      const root=p.closest('.hero-stage')?displays.hero:Object.values(displays).find(s=>s.root.contains(p));
      // Stage coordinates, so page scrolling never counts as pointer motion.
      const q=p.getBoundingClientRect(),o=(p.closest('.hero-stage')||root.root).getBoundingClientRect(),r={x:q.x-o.x,y:q.y-o.y};
      const mark=root?.zoneOverlay?.querySelector('.zone-mark');
      rows.push({id:root?.name,x:r.x,y:r.y,anim:p.hasAttribute('data-travel'),pressed:p.hasAttribute('data-pressed'),surface:root?surfaces(root):false,
        overlay:root?.zoneOverlay?!root.zoneOverlay.hidden:false,mark:mark&&!mark.hidden?mark.style.left+','+mark.style.top:''});
    }
    window.__frames.push({t,now:performance.now(),rows});
    requestAnimationFrame(loop);
  };
  requestAnimationFrame(loop);
};
function analyse(frames,id,label){
  const seq=frames.map(f=>({t:f.t,now:f.now,r:f.rows.find(r=>r.id===id)})).filter(f=>f.r);
  assert.ok(seq.length>30,label+': pointer seen');
  let worst=0,travels=[],run=null,presses=[],lastMove=null,overlayOn=null,glideGap=null,markSince=null,markKey='',holds=[];
  for(let i=1;i<seq.length;i++){
    const a=seq[i-1],b=seq[i],dt=b.t-a.t,d=Math.hypot(b.r.x-a.r.x,b.r.y-a.r.y);
    // 1000 px/s over the frame-timestamp interval, plus 4 px for a frame that lands on a step boundary.
    if(dt>0&&dt<100&&d-(dt+4)>worst){worst=d-(dt+4);if(process.env.PACE_DEBUG)console.log('jump',label,a.t.toFixed(0),JSON.stringify(a.r),JSON.stringify(b.r));}
    // The pressed state scales the pointer a little; that is not motion.
    const moving=d>.05&&a.r.pressed===b.r.pressed&&!b.r.pressed;
    if(b.r.anim){if(!run)run={start:a.t};run.end=b.t;}else if(run){travels.push(run.end-run.start+dt);run=null;}
    if(a.r.pressed&&!b.r.pressed)presses.push({end:b.t,surfaceBefore:a.r.surface,next:null,opened:false});
    const open=presses.at(-1);
    // A press that grabs a window for a drag is followed by the grab dwell, not by an observe pause.
    if(open&&open.next===null){ if(b.t-open.end<400&&b.r.surface&&!open.surfaceBefore)open.opened=true; if(moving){open.next=b.t-open.end;open.drag=!b.r.anim;} }
    if(b.r.overlay&&!a.r.overlay)overlayOn=b.t;
    if(overlayOn!==null&&glideGap===null&&moving&&a.r.overlay&&b.r.overlay)glideGap=b.t-overlayOn;
    if(a.r.overlay&&!b.r.overlay){if(markSince!==null)holds.push(b.t-markSince);overlayOn=null;}
    else if(b.r.mark!==markKey){markKey=b.r.mark;markSince=b.r.mark?b.t:null;}
    if(!b.r.overlay){markKey='';markSince=null;}
  }
  if(run)travels.push(run.end-run.start);
  // The cursor position belongs to the animation frame. Callback dispatch can
  // lag a frame and make the next callback interval shorter than the painted interval.
  let peak=0;
  for(let i=1;i<seq.length;i++){const a=seq[i-1],b=seq[i],dt=b.t-a.t;if(dt>8&&a.r.pressed===b.r.pressed){const v=Math.hypot(b.r.x-a.r.x,b.r.y-a.r.y)/dt*1000;if(v>peak){peak=v;if(process.env.PACE_DEBUG)console.log('peak',label,v.toFixed(0),dt.toFixed(1),(b.now-a.now).toFixed(1),JSON.stringify(a.r),JSON.stringify(b.r));}}}
  return {peak,worst,travels,presses:presses.filter(p=>p.next!==null&&!p.drag),grabs:presses.filter(p=>p.drag).map(p=>p.next),glideGap,holds};
}
run(async()=>{const b=await launch(engine);try{
  const p=await b.newPage({locale:'en-US',viewport:{width:1440,height:900}});const errors=watch(p);
  await gotoHome(p,url);await p.evaluate(sampler);
  const report=(label,r)=>{
    assert.ok(r.worst<=0,`${label}: a frame moved ${r.worst.toFixed(1)} px faster than 1000 px/s`);
    assert.ok(r.peak<=1000,`${label}: peak ${r.peak.toFixed(0)} px/s`);
    for(const d of r.travels)assert.ok(d>=650-20,`${label}: travel ${d.toFixed(0)} ms`);
    for(const q of r.presses)assert.ok(q.next>=1400-20,`${label}: ${q.next.toFixed(0)} ms after a press${q.opened?' that opened a surface':''}`);
    console.log(engine,label+':','pico',Math.round(r.peak),'px/s ·',r.travels.length,'trayectos (mín',Math.round(Math.min(...r.travels)),'ms),',r.presses.length,'pulsaciones (mín pausa',r.presses.length?Math.round(Math.min(...r.presses.map(q=>q.next))):'—','ms)',
      r.glideGap!==null?'· capa de Zonas '+Math.round(r.glideGap)+' ms antes de deslizar':'',r.holds.length?'· zona marcada '+Math.round(Math.max(...r.holds))+' ms antes de soltar':'');
  };
  // Hero tour.
  const start=p.locator('#tour-start');
  await p.evaluate(()=>{
    const coach=document.querySelector('#tour-buttons');
    let started;
    window.activeTourSteps=[];
    document.addEventListener('click',event=>{
      if(event.target.closest('#tour-start,#tour-next')){
        started=performance.now();
        window.tourStartedAt ??= started;
      }
    },true);
    new MutationObserver(()=>{
      if(started!==undefined && !coach.hidden && !coach.hasAttribute('data-playing')){
        window.activeTourSteps.push(performance.now()-started);
        started=undefined;
      }
    }).observe(coach,{attributes:true,attributeFilter:['data-playing','hidden']});
  });
  await start.click();
  const next=p.locator('#tour-buttons:not([data-playing]) #tour-next');
  // Click Next where it is, once it has settled. locator.click() scrolls the page when it retries a moving button; the
  // tour then repaints its hidden pointer on the moved stage, which the sampler reads as a jump.
  const clickNext=async()=>{
    const at=await p.waitForFunction(()=>{
      const el=document.querySelector('#tour-buttons:not([data-playing]) #tour-next');
      if(!el){window.nextBox='';return null;}
      const r=el.getBoundingClientRect(),x=r.x+r.width/2,y=r.y+r.height/2,box=[x,y,r.width,r.height].join();
      const settled=window.nextBox===box;window.nextBox=box;
      return settled&&el.contains(document.elementFromPoint(x,y))?{x,y}:null;
    });
    const {x,y}=await at.jsonValue();
    await p.mouse.click(x,y);
  };
  for(let step=1;step<4;step++)await clickNext();
  await next.waitFor();
  const {frames,started,steps}=await p.evaluate(()=>({frames:window.__frames.splice(0),started:window.tourStartedAt,steps:window.activeTourSteps}));
  const firstPress=frames.find(f=>f.rows.some(r=>r.id==='hero'&&r.pressed)).now-started;
  assert.ok(firstPress<=3200,'Finder clicked at '+firstPress);
  assert.equal(steps.length,4);
  assert.ok(steps.every(ms=>ms>0));
  const active=steps.reduce((sum,ms)=>sum+ms,0);
  assert.ok(active<=tourPace.activeMax,'active tour length '+active);
  console.log(engine,'recorrido: Finder pulsado a',Math.round(firstPress),'ms · reproducción activa',Math.round(active),'ms');
  const tour=analyse(frames,'hero','tour');
  report('recorrido',tour);
  assert.ok(tour.glideGap>=800-20,'tour: overlay before glide '+tour.glideGap);assert.ok(tour.holds.some(h=>h>=1000-20),'tour: target hold '+tour.holds);
  await clickNext();
  // Each Show demo.
  for(const name of ['taskbar','switcher','zones']){
    await p.evaluate(n=>document.querySelector(`[data-demo=${n}]`).scrollIntoView({block:'center'}),name);await p.waitForTimeout(400);
    await p.evaluate(()=>window.__frames.splice(0));
    await p.locator(`[data-demo=${name}]`).click();
    await p.waitForTimeout(500);
    await p.waitForFunction(n=>document.querySelector(`[data-demo=${n}]`).dataset.icon!=='stop'&&!/Stop|Detener/.test(document.querySelector(`[data-demo=${n}]`).textContent),name,{timeout:40000,polling:200});
    const frames=await p.evaluate(()=>window.__frames.splice(0));
    if(name==='switcher'){console.log(engine,'demostración switcher: sin puntero (solo teclas)');continue;}
    const r=analyse(frames,name,name);report('demostración '+name,r);
    if(name==='zones'){assert.ok(r.glideGap>=800-20,'zones: overlay before glide '+r.glideGap);assert.ok(r.holds.some(h=>h>=1000-20),'zones: target hold '+r.holds);}
  }
  assert.deepEqual(errors,[]);
}finally{await b.close();}});
