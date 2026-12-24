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
    assert.deepEqual(metrics,{overflow:0,rows:20,locale});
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
    console.log(engine+' '+width+'×'+height+' '+locale+' '+colorScheme+' → 20 widgets, 0 errores, 0 desbordamientos');
  }
  // Safari's Tab skips buttons by default; Option+Tab walks every control in WebKit.
  const tabKey=engine==='webkit'?'Alt+Tab':'Tab';
  for(const [width,height,before,first,next,tomorrow] of [
    [375,812,'2026-12-04T17:59:00Z','2026-12-04T18:00:00Z','2026-12-04T19:00:00Z','Saturday'],
    [390,844,'2026-12-05T04:59:00Z','2026-12-05T05:00:00Z','2026-12-05T06:00:00Z','Sunday'],
    [412,915,'2026-12-04T17:59:00Z','2026-12-04T18:00:00Z','2026-12-04T19:00:00Z','Saturday']
  ]){
    await page.setViewportSize({width,height});
    await page.clock.setSystemTime(new Date(before));
    await gotoHome(page,new URL('/en/?weather-live=1',url).href);
    await page.locator('#widget-grid [data-widget=weather]').press('Enter');
    const panel=page.locator('#widget-display [data-panel=weather]');
    const hour=panel.locator('.weather-hours time').first();
    assert.equal(await hour.getAttribute('datetime'),new Date(first).toISOString());
    const settings=panel.locator('[data-value=weatherSettings]');
    await panel.getByRole('button',{name:'Celsius (°C)'}).press(tabKey);
    assert.equal(await panel.getByRole('button',{name:'Fahrenheit (°F)'}).evaluate(el=>document.activeElement===el),true);
    await page.keyboard.press(tabKey);
    assert.equal(await settings.evaluate(el=>document.activeElement===el),true);
    await settings.scrollIntoViewIfNeeded();
    const scroll=el=>[el.scrollTop,el.closest('.sheet-body').scrollTop];
    const position=await panel.evaluate(scroll);
    if(width<412)assert.ok(position[0]>0,`${width}px Weather panel scrolls`);
    await page.clock.fastForward(120_000);
    assert.equal(await hour.getAttribute('datetime'),new Date(next).toISOString());
    assert.equal(await panel.locator('tbody th').nth(1).textContent(),tomorrow);
    assert.equal(await settings.evaluate(el=>document.activeElement===el),true);
    assert.deepEqual(await panel.evaluate(scroll),position,`${width}px Weather scroll stays in place`);
    await page.keyboard.press('Escape');
    // Native focus restoration can precede the dialog's close handler, which cancels the timer.
    await page.waitForFunction(()=>displays.widgets.flyout.hidden&&document.activeElement?.dataset.widget==='weather');
    await page.clock.fastForward(3_600_000);
    assert.equal(await hour.getAttribute('datetime'),new Date(next).toISOString(),'closed panel forecast stays untouched');
    console.log(`${width}px → actualización con el panel abierto, teclado y desplazamiento verificados`);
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
      const limaDay=new Intl.DateTimeFormat('en-CA',{timeZone:'America/Lima',day:'numeric',month:'numeric',year:'numeric'});
      const dailyRain=await page.locator('#widget-display .weather-forecast .weather-precip').allTextContents();
      const maximums=new Map(dailyRain.map((value,i)=>[limaDay.format(Date.parse(instant)+i*86_400_000),parseInt(value,10)]));
      const hourlyRain=await page.locator('#widget-display .weather-hours .weather-precip').allTextContents();
      for(const [i,value] of hourlyRain.entries()){
        const time=actual[i][0], max=maximums.get(limaDay.format(new Date(time)));
        assert.ok(parseInt(value,10)<=max,`${region} at ${time}: hourly rain ${value} exceeds the day's ${max}%`);
      }
    }
    console.log(`${region} → seis horas futuras en Lima, formato de 24 horas y cambio de día verificados`);
  }
  for(const [width,height] of [[320,640],[768,1024],[1024,768]]){
    await page.setViewportSize({width,height});await gotoHome(page,url+'?stress=1');
    await page.locator('#language').selectOption('es');
    if(width===320){
      await page.locator('#widget-grid [data-widget=system]').press('Enter');
      const panel=page.locator('#widget-display .flyout');
      const fits=control=>control.evaluate(button=>{
        const flyout=button.closest('.flyout'),stage=button.closest('.display').getBoundingClientRect();
        const rect=flyout.getBoundingClientRect(),target=button.getBoundingClientRect();
        const style=getComputedStyle(button);
        const outline=(parseFloat(style.outlineWidth)+parseFloat(style.outlineOffset))*rect.width/flyout.offsetWidth;
        return rect.left>=stage.left+7.5&&rect.right<=stage.right-7.5&&
          button.matches(':focus-visible')&&target.left-outline>=stage.left&&target.right+outline<=stage.right;
      });
      const details=panel.locator('[data-value=system-details]');
      await details.focus();
      assert.ok(await fits(details),'320px System panel and Details focus fit the stage');
      await details.press('Enter');
      const back=panel.locator('[data-value=system]');
      await back.focus();
      assert.ok(await fits(back),'320px System Details panel and Back focus fit the stage');
      await page.keyboard.press('Escape');
      await page.waitForFunction(()=>!document.querySelector('#widget-sheet').open);
    }
    await page.evaluate(()=>{
      document.documentElement.style.fontSize='200%';
      selectWidget('system');
    });
    assert.equal(await page.evaluate(()=>document.documentElement.scrollWidth),width);
  }
  assert.deepEqual(errors,[]);
  console.log(engine+' → ES 320/768/1024 px, raíz 200 %, sin desbordar');
 } finally {await browser.close();}
})().catch(e=>{console.error(e);process.exitCode=1});
