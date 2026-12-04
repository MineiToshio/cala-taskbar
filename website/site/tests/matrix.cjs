const {gotoHome}=require('./_v12lib.cjs');
const assert=require('node:assert/strict'),path=require('node:path'),fs=require('node:fs');
const {chromium,webkit}=require(process.env.CALA_PLAYWRIGHT_MODULE);
const [url,engine,shots]=process.argv.slice(2);
(async()=>{
 const browser=engine==='webkit'?await webkit.launch({executablePath:process.env.CALA_WEBKIT}):await chromium.launch({args:JSON.parse(process.env.CALA_CHROMIUM_ARGS)});
 try {
  const page=await browser.newPage({locale:"en-US",reducedMotion:'reduce'});
  const errors=[];page.on('pageerror',e=>errors.push(e.message));page.on('console',m=>{if(m.type()==='error')errors.push(m.text())});
  await page.clock.install({time:new Date('2026-11-30T16:00:00Z')});
  for(const [width,height] of [[1440,900],[412,915],[390,844],[375,667]])for(const colorScheme of ['light','dark'])for(const locale of ['en','es']){
    await page.setViewportSize({width,height});await page.emulateMedia({colorScheme});
    await gotoHome(page,new URL('/'+locale+'/?matrix=1',url).href);
    await page.locator('#language').selectOption(locale);
    await page.evaluate(()=>{for(const id of ['hero','taskbar','switcher','zones','widgets','placement','themes'])void displays[id];});
    const metrics=await page.evaluate(()=>{
      const ids=[...document.querySelectorAll('[data-widget]')].map(el=>el.dataset.widget);
      for(const id of ids){
        selectWidget(id);
        const panel=displays.widgets.flyout.getBoundingClientRect();
        if(!displays.widgets.flyout.hidden && (panel.left < -1 || panel.right>innerWidth+1))throw new Error(id+' overflow '+panel.right);
      }
      selectWidget('weather');
      const weather=displays.widgets.flyout;
      if(weather.scrollWidth>weather.clientWidth+1)throw new Error('Weather panel has horizontal overflow');
      return {overflow:document.documentElement.scrollWidth-innerWidth,rows:ids.length,locale:document.documentElement.lang};
    });
    assert.deepEqual(metrics,{overflow:0,rows:19,locale});
    const settings=page.locator('#widget-display [data-panel=weather] [data-value=weatherSettings]');
    await settings.scrollIntoViewIfNeeded();
    const settingsFit=await settings.evaluate(row=>{
      const bounds=row.getBoundingClientRect();
      const clips=['.flyout','.sheet-stage','.sheet-body','#widget-sheet'].map(selector=>row.closest(selector).getBoundingClientRect());
      clips.push({top:0,bottom:innerHeight,left:0,right:innerWidth});
      return clips.every(clip=>bounds.top>=clip.top-1&&bounds.bottom<=clip.bottom+1&&bounds.left>=clip.left-1&&bounds.right<=clip.right+1);
    });
    assert.ok(settingsFit,`${width}×${height} ${locale}: Weather settings are fully visible after scrolling`);
    if(colorScheme==='dark'){
      const contrast=await page.locator('#widget-display .weather-range').first().evaluate(track=>{
        const canvas=document.createElement('canvas');
        canvas.width=canvas.height=1;
        const ctx=canvas.getContext('2d');
        const luminance=colors=>{
          ctx.clearRect(0,0,1,1);
          for(const color of colors){ctx.fillStyle=color;ctx.fillRect(0,0,1,1);}
          const channels=Array.from(ctx.getImageData(0,0,1,1).data).slice(0,3).map(channel=>{
            const s=channel/255;
            return s<=.04045?s/12.92:((s+.055)/1.055)**2.4;
          });
          return .2126*channels[0]+.7152*channels[1]+.0722*channels[2];
        };
        const rail=luminance([getComputedStyle(track.closest('.native-card')).backgroundColor,getComputedStyle(track).backgroundColor]);
        const fill=luminance([getComputedStyle(track.firstElementChild).backgroundColor]);
        return (Math.max(fill,rail)+.05)/(Math.min(fill,rail)+.05);
      });
      assert.ok(contrast>=3.3,`Weather forecast range contrast ${contrast.toFixed(2)}:1`);
    }
    assert.deepEqual(errors,[]);
    console.log(engine+' '+width+'×'+height+' '+locale+' '+colorScheme+' → 19 widgets, 0 errores, 0 desbordamientos');
  }
  for(const [locale,region,midnight,weekdays] of [
    ['en','en-GB','00',['Today','Saturday','Sunday','Monday','Tuesday','Wednesday','Thursday','Friday']],
    ['es','es-ES','0',['Hoy','sábado','domingo','lunes','martes','miércoles','jueves','viernes']]
  ]){
    await page.setViewportSize({width:1440,height:900});
    await gotoHome(page,new URL('/'+locale+'/?weather-time=1',url).href);
    await page.evaluate(region=>Object.defineProperty(navigator,'languages',{value:[region]}),region);
    for(const [instant,firstSlot,labels,dayOffset] of [
      ['2026-12-04T17:53:00Z','2026-12-04T18:00:00Z',['13','14','15','16','17','18'],0],
      ['2026-12-05T03:53:00Z','2026-12-05T04:00:00Z',['23',midnight,'01','02','03','04'],0],
      ['2026-12-05T05:03:00Z','2026-12-05T06:00:00Z',['01','02','03','04','05','06'],1]
    ]){
      await page.clock.setFixedTime(new Date(instant));
      await page.evaluate(()=>selectWidget('weather'));
      const hours=page.locator('#widget-display .weather-hours time');
      const actual=await hours.evaluateAll(nodes=>nodes.map(time=>[time.dateTime,time.textContent]));
      assert.deepEqual(actual,labels.map((label,index)=>[
        new Date(Date.parse(firstSlot)+index*3_600_000).toISOString(),
        region==='es-ES'?String(Number(label)):label
      ]),`${region} forecast at ${instant}`);
      assert.deepEqual(await page.locator('#widget-display .weather-forecast tbody th').allTextContents(),
        [weekdays[0],...weekdays.slice(1+dayOffset,7+dayOffset)],`${region} forecast weekdays at ${instant}`);
    }
    console.log(`${region} → seis horas futuras en Lima, formato de 24 horas y cambio de día verificados`);
  }
  for(const [width,height] of [[320,640],[768,1024],[1024,768]]){
    await page.setViewportSize({width,height});await gotoHome(page,url+'?stress=1');
    await page.locator('#language').selectOption('es');await page.evaluate(()=>{
      document.documentElement.style.fontSize='200%';
      selectWidget('system');
    });
    assert.equal(await page.evaluate(()=>document.documentElement.scrollWidth),width);
  }
  assert.deepEqual(errors,[]);
  console.log(engine+' → ES 320/768/1024 px, raíz 200 %, sin desbordar');
 } finally {await browser.close();}
})().catch(e=>{console.error(e);process.exitCode=1});
