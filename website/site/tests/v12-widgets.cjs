// brief-v12 §7: compact Widgets section — face grid, purpose filter, a sheet per widget and the Tray settings sheet.
const assert=require('node:assert/strict');const {launch,watch,run,gotoHome}=require('./_v12lib.cjs');
const [url,engine]=process.argv.slice(2);
const copy=require('../src/i18n/'+new URL(url).pathname.split('/')[1]+'.json');
const removed=['[data-move-downloads]','#move-disk-more','#feature-tray'];
// Wait for the hash's smooth scroll to finish before clicking (a moving page sends clicks to the wrong tile).
const settle=p=>p.waitForFunction(()=>{const y=scrollY;const same=window.__y===y;window.__y=y;return same&&Math.abs(document.querySelector('#widgets').getBoundingClientRect().top)<160;},null,{polling:150,timeout:5000});
run(async()=>{let browser;
// Each group needs a fresh context. Chromium's single-process mode needs a fresh browser for it.
const newPage=async options=>{
  await browser?.close();
  browser=await launch(engine);
  return browser.newPage(options);
};
try{
  const p=await newPage({locale:'en-US',viewport:{width:1440,height:900},hasTouch:true});const errors=watch(p);
  // Sample readings only tick while the catalog and page are visible.
  await p.clock.install();
  await gotoHome(p,url);
  await p.evaluate(()=>{
    const reading=document.querySelector('#widget-grid [data-widget=system] .face-reading');
    window.tileWrites=0;
    new MutationObserver(records=>{window.tileWrites+=records.length;}).observe(reading,{childList:true});
  });
  await p.clock.runFor(6100);
  assert.equal(await p.evaluate(()=>window.tileWrites),0,'offscreen sample stays still');
  await p.locator('#widget-grid [data-widget=system]').scrollIntoViewIfNeeded();
  await p.waitForFunction(()=>window.tileWrites>0,null,{polling:100});
  await p.evaluate(()=>{
    Object.defineProperty(document,'visibilityState',{configurable:true,value:'hidden'});
    document.dispatchEvent(new Event('visibilitychange'));
    window.tileWrites=0;
  });
  await p.clock.runFor(6100);
  assert.equal(await p.evaluate(()=>window.tileWrites),0,'hidden page sample stays still');
  await p.evaluate(()=>{
    delete document.visibilityState;
    document.dispatchEvent(new Event('visibilitychange'));
  });
  await p.waitForFunction(()=>window.tileWrites>0,null,{polling:100});
  await p.locator('.widget-filter [data-filter=dev]').press('Enter');
  await p.evaluate(()=>{window.tileWrites=0;});
  await p.clock.runFor(6100);
  assert.equal(await p.evaluate(()=>window.tileWrites),0,'filtered sample stays still');
  // Desktop stays compact; phones lay the squares out in three columns and expose every filter.
  const height=()=>p.evaluate(()=>{const g=document.querySelector('#widget-grid'),cols=getComputedStyle(g).gridTemplateColumns.split(' ').length,
      cells=g.children.length,rows=new Set([...g.children].map(t=>Math.round(t.getBoundingClientRect().top))).size,f=document.querySelector('.widget-filter');
    return {h:document.getElementById('widgets').offsetHeight,cols,rows,needed:Math.ceil(cells/cols),filterRows:new Set([...f.children].map(b=>Math.round(b.getBoundingClientRect().top))).size,
      overflowing:[...g.children,f,...f.children].filter(el=>el.scrollWidth>el.clientWidth+1).map(el=>el.dataset.widget||el.dataset.filter||el.className),
      intro:document.querySelector('#widgets-intro').textContent,bg:getComputedStyle(document.querySelector('#widgets')).backgroundColor,body:getComputedStyle(document.body).backgroundColor};});
  for(const [w,h] of [[1440,900],[375,812],[390,844],[412,915]]){
    await p.setViewportSize({width:w,height:h});await p.goto('about:blank');await gotoHome(p,url+'#widgets');await settle(p);
    for(const selector of removed)assert.equal(await p.locator(selector).count(),0,selector+' still in the page');
    const r=await height();
    // The whole section fits under the 65 px header.
    if(w===1440)assert.ok(r.h<=h-65,`${w}: section ${r.h} > ${h-65}`);
    else {
      assert.equal(r.cols,3,'mobile widget columns');
      assert.deepEqual(r.overflowing,[],'mobile cards and filters fit');
    }
    assert.equal(r.rows,r.needed,`${w}: grid rows ${r.rows} for ${r.needed} rows of cells (holes)`);
    assert.equal(r.filterRows,w===1440?1:2,`${w}: filter rows`);
    // Fix round #11: "Tap" on a touch screen (this page emulates one), "Click" with a mouse (v12-content.cjs).
    assert.equal(r.intro,copy['v12.widgetsIntro']);
    assert.ok(r.bg==='rgba(0, 0, 0, 0)'||r.bg===r.body,`background ${r.bg} vs ${r.body}`);
    console.log(engine,w,'sección Widgets',Math.round(r.h),'px ·',r.cols,'columnas');
  }
  await p.setViewportSize({width:1440,height:900});await p.goto('about:blank');await gotoHome(p,url+'#widgets');await settle(p);
  // Grid: 21 tiles, every one shows a face and a name.
  const grid=await p.evaluate(()=>{const tiles=[...document.querySelectorAll('#widget-grid .widget-tile')];
    return {n:tiles.length,cols:getComputedStyle(document.querySelector('#widget-grid')).gridTemplateColumns.split(' ').length,complete:tiles.every(t=>t.querySelector('.tile-face').children.length&&t.querySelector('.tile-name').textContent.trim())};});
  assert.equal(grid.n,21);assert.ok(grid.complete);
  // Filter: Development shows 5; All restores 21; arrows move the selection.
  const visible=()=>p.evaluate(()=>[...document.querySelectorAll('#widget-grid .widget-tile')].filter(t=>!t.hidden).length);
  await p.locator('.widget-filter [data-filter=dev]').click();assert.equal(await visible(),5);
  await p.keyboard.press('ArrowRight');assert.equal(await p.locator('.widget-filter [aria-selected=true]').getAttribute('data-filter'),'mac');
  await p.keyboard.press('Home');assert.equal(await visible(),21);
  // Every tile opens its sheet with the right panel; Esc closes and focus returns to the tile.
  const ids=await p.evaluate(()=>[...document.querySelectorAll('#widget-grid .widget-tile')].map(t=>t.dataset.widget));
  for(const [i,id] of ids.entries()){
    const tile=p.locator(`#widget-grid [data-widget="${id}"]`);
    if(i%2)await tile.tap();else await tile.click();
    await p.waitForFunction(()=>document.querySelector('#widget-sheet').open);
    const s=await p.evaluate(()=>{const sc=displays.widgets,f=sc.flyout.getBoundingClientRect(),r=sc.root.getBoundingClientRect();return {panel:sc.panelId,visible:!sc.flyout.hidden,title:document.activeElement.id,
      inside:f.left>=r.left+7.5&&f.right<=r.right-7.5&&f.top>=r.top-.5,wide:sc.flyout.scrollWidth>sc.flyout.clientWidth+1};});
    // Every sheet shows its whole panel inside the stage, with no sideways overflow (Mail was cut at the edge).
    assert.deepEqual([s.panel,s.visible,s.inside,s.wide],[id,true,true,false],id+' sheet panel');
    if(s.panel!==null&&s.panel!==''){assert.ok(s.panel===id||s.panel==='more',id+' panel '+s.panel);assert.ok(s.visible);}
    assert.equal(s.title,'sheet-title');
    if(id==='neon'){
      const summary=copy['native.neonLeft'].replace('{percent}','22');
      assert.equal(await tile.locator('.face-reading').textContent(),summary);
      assert.equal(await tile.getAttribute('aria-description'),summary);
      assert.equal(await p.locator('.sheet-benefit').textContent(),copy['v9.widget.neon.benefit']);
      assert.ok((await p.locator('.sheet-needs').textContent()).includes(copy['v9.widget.neon.needs']));
      const neon=p.locator('#widget-display [data-panel=neon]');
      assert.deepEqual(await neon.locator('h4').allTextContents(),['sample-shop','sample-blog']);
      assert.match(await neon.locator('.neon-meter small').first().textContent(),new URL(url).pathname.startsWith('/es/')?/1,1 GB/:/1\.1 GB/);
      assert.equal(await neon.locator('.neon-meter strong').first().textContent(),summary);
      assert.equal(await neon.locator('.neon-footer').textContent(),copy['native.neonLimits']);
      const refresh=neon.getByRole('button',{name:copy['native.refresh'],exact:true});
      await p.clock.setFixedTime(new Date(2026,11,28,10,45));
      const lastRead=await neon.locator('.neon-head small').textContent();
      await refresh.press('Enter');
      assert.notEqual(await neon.locator('.neon-head small').textContent(),lastRead);
      assert.equal(await p.locator('#replica-announcement').textContent(),copy['native.neonRefreshed']);
      assert.equal(await refresh.evaluate(el=>el===document.activeElement),true,'refresh keeps keyboard focus');
    }
    if(id==='music'){
      assert.equal(await tile.locator('.tile-name').textContent(),copy['v9.widget.music.name']);
      assert.equal(await p.locator('#sheet-title').textContent(),copy['v9.widget.music.name']);
      assert.equal(await p.locator('.sheet-benefit').textContent(),copy['v9.widget.music.benefit']);
      assert.ok((await p.locator('.sheet-needs').textContent()).includes(copy['v9.widget.music.needs']));
      const signIn=p.locator('#widget-display [data-value=musicSignIn]');
      assert.equal(await signIn.textContent(),copy['native.musicSignIn']);
      await signIn.click();
      assert.ok(await p.getByText(copy['v9.widget.music.needs'],{exact:true}).isVisible());
    }
    await p.keyboard.press('Escape');
    await p.waitForFunction(()=>!document.querySelector('#widget-sheet').open);
    assert.equal(await p.evaluate(()=>document.activeElement.dataset.widget),id,'focus back on '+id);
  }
  // Escape cancels the Tasks editor before dismissing the sheet.
  await p.locator('#widget-grid [data-widget=tasks]').press('Enter');
  const tasks=p.locator('#widget-display [data-panel=tasks]');
  await tasks.locator('[data-action=task-add]').press('Enter');
  await tasks.locator('input[name=task]').fill('Unsaved task');
  await p.keyboard.press('Escape');
  assert.equal(await p.locator('#widget-sheet').evaluate(sheet=>sheet.open),true);
  assert.equal(await tasks.locator('.task-form').count(),0);
  await p.keyboard.press('Escape');
  await p.waitForFunction(()=>!document.querySelector('#widget-sheet').open&&document.activeElement?.dataset.widget==='tasks');
  // Fix round #2, #3 and #9: in light mode the sheet's replica is light like the hero; Mail shows its panel; the big clock reads.
  await p.emulateMedia({colorScheme:'light'});
  for(const id of ['calendar','mail']){
    await p.locator(`#widget-grid [data-widget="${id}"]`).click();await p.waitForFunction(()=>document.querySelector('#widget-sheet').open);
    const look=await p.evaluate(()=>{const lum=c=>{const m=c.match(/[\d.]+/g).map(Number).slice(0,3).map(v=>{v/=255;return v<=.04045?v/12.92:((v+.055)/1.055)**2.4;});return .2126*m[0]+.7152*m[1]+.0722*m[2];};
      const ratio=(a,b)=>{const x=lum(a),y=lum(b);return (Math.max(x,y)+.05)/(Math.min(x,y)+.05);};
      const face=document.querySelector('#widget-sheet .sheet-face .face-clock,#widget-sheet .sheet-face .face-reading,#widget-sheet .sheet-face');
      return {sheet:getComputedStyle(displays.widgets.flyout).backgroundColor,hero:getComputedStyle(displays.hero.flyout.hidden?displays.hero.root.querySelector('.native-bar'):displays.hero.flyout).backgroundColor,
        appearance:[displays.widgets.root.dataset.appearance,displays.hero.root.dataset.appearance],panel:displays.widgets.panelId,open:!displays.widgets.flyout.hidden,
        hiddenNote:Boolean(document.querySelector('#hidden-widget')),face:ratio(getComputedStyle(face).color,(n=>{for(;n;n=n.parentElement){const c=getComputedStyle(n).backgroundColor,a=c.match(/[\d.]+/g).map(Number);if(a.length<4||a[3]>.5)return c;}return 'rgb(255,255,255)';})(face))};});
    assert.equal(look.appearance[0],look.appearance[1],'sheet replica follows the page scheme like the hero');
    assert.equal(look.appearance[0],'light');
    assert.deepEqual([look.panel,look.open,look.hiddenNote],[id,true,false],id+' panel in the sheet');
    assert.ok(look.face>=4.5,id+' face contrast '+look.face.toFixed(1));
    await p.keyboard.press('Escape');await p.waitForFunction(()=>!document.querySelector('#widget-sheet').open);
  }
  // The connected example is accessible from More without crowding the hero bar.
  const hero=p.locator('[data-scene=hero]');
  assert.equal(await hero.locator('.native-bar [data-face=neon]').count(),0);
  const more=hero.locator('.native-bar [data-face=more]');
  await more.click();
  await hero.locator('.more-grid [data-face=neon]').click();
  assert.ok(await hero.locator('.flyout[data-panel=neon] .neon-footer').isVisible());
  await p.keyboard.press('Escape');
  // The System panel inside the sheet is interactive: its segmented control changes the list.
  await p.locator('#widget-grid [data-widget=system]').click();
  const before=await p.evaluate(()=>displays.widgets.flyout.querySelector('.system-list-head ~ *')?.textContent||displays.widgets.flyout.textContent);
  await p.locator('#widget-display [data-action=segment][data-value="metric:memory"]').first().click();
  assert.notEqual(await p.evaluate(()=>displays.widgets.flyout.querySelector('.system-list-head ~ *')?.textContent||displays.widgets.flyout.textContent),before);
  // Esc still closes the sheet after using the panel inside it.
  await p.keyboard.press('Escape');await p.waitForFunction(()=>!document.querySelector('#widget-sheet').open,null,{timeout:2000});
  // Weather shows the hourly and daily forecasts, and a keyboard unit change updates every reading.
  await p.setViewportSize({width:375,height:812});
  await p.emulateMedia({reducedMotion:'reduce'});
  await p.locator('.widget-filter [data-filter=day]').click();
  const weather=p.locator('#widget-grid [data-widget=weather]');
  assert.equal(await weather.locator('.face-reading').textContent(),'27°C');
  await p.clock.setFixedTime(new Date('2026-12-04T17:53:00Z'));
  await weather.press('Enter');
  const panel=p.locator('#widget-display [data-panel=weather]');
  const forecast=p.getByRole('table',{name:copy['native.weatherDaily']});
  const days=forecast.locator('tbody tr');
  const hours=panel.locator('.weather-hours li');
  const tiles=panel.locator('.weather-tiles');
  await forecast.waitFor();
  assert.equal(await p.locator('#sheet-title').textContent(),copy['v9.widget.weather.name']);
  assert.equal(await panel.getByRole('heading',{name:copy['native.weatherHourly']}).count(),1);
  assert.equal(await hours.count(),6);
  assert.equal(await hours.locator('time').count(),6);
  const conditionLabels=['Cloudy','PartlyCloudy','Clear','PartlyCloudy','Cloudy','Cloudy'];
  const conditions=items=>items.getByRole('img').evaluateAll(icons=>icons.map(icon=>icon.getAttribute('aria-label')));
  const percentages=async items=>(await items.locator('.weather-precip').allTextContents()).map(value=>value.replace(/\s/g,''));
  assert.deepEqual(await conditions(hours),conditionLabels.map(key=>copy['native.weather'+key]));
  assert.deepEqual(await percentages(hours),['5%','5%','5%','2%','2%','2%']);
  assert.equal(await days.count(),7);
  assert.equal(await days.first().getByRole('rowheader').textContent(),copy['native.weatherToday']);
  assert.deepEqual(await conditions(days),[...conditionLabels,'Rain'].map(key=>copy['native.weather'+key]));
  assert.deepEqual(await percentages(days),['5%','3%','0%','5%','12%','19%','58%']);
  const endpoints=await days.locator('.weather-range').evaluateAll(tracks=>tracks.map(track=>{
    const rail=track.getBoundingClientRect(), fill=track.firstElementChild.getBoundingClientRect();
    return [fill.left,fill.right].map(edge=>(edge-rail.left)/rail.width);
  }));
  const expectedEndpoints=[[2,5],[1,6],[1,7],[2,6],[1,5],[0,4],[0,3]];
  assert.equal(endpoints.length,expectedEndpoints.length);
  for(const [i,ends] of endpoints.entries())assert.ok(ends.every((end,j)=>Math.abs(end-expectedEndpoints[i][j]/7)<0.01),
    `day ${i+1} forecast endpoints: ${ends}`);
  assert.deepEqual(await tiles.locator('dt').allTextContents(),
    ['UV','Humidity','Wind','CloudCover'].map(key=>copy['native.weather'+key]));
  const uv=tiles.locator('dd').first();
  assert.equal(await uv.textContent(),'8 · '+copy['native.weatherUVVeryHigh']);
  const uvMarker=await uv.locator('.weather-uv-scale').evaluate(scale=>{
    const inset=getComputedStyle(scale,'::after').insetInlineStart;
    return parseFloat(inset)/(inset.endsWith('%')?100:scale.clientWidth);
  });
  assert.ok(Math.abs(uvMarker-8/11)<0.01,`UV 8 marker: ${uvMarker}`);
  assert.doesNotMatch(await panel.innerText(),/yesterday|ayer|open-meteo/i);
  const readings=async()=>({
    current:await panel.locator('.weather-temperature').textContent(),
    range:await panel.locator('.weather-current [role=group]').getAttribute('aria-label'),
    feelsLike:await panel.locator('.weather-current .subtle').textContent(),
    hours:await hours.locator('strong').allTextContents(),
    lows:await days.locator('.weather-low').allTextContents(),
    highs:await days.locator('.weather-high').allTextContents(),
    wind:await tiles.locator('dd').nth(2).evaluate(el=>[...el.childNodes]
      .filter(node=>!node.classList?.contains('sr-only')).map(node=>node.textContent).join(''))
  });
  const expectedReadings=(unit,current,feels,low,high,hourly,lows,highs,wind)=>({
    current:current+unit,
    range:`${copy['native.weatherMax']} ${high}${unit}, ${copy['native.weatherMin']} ${low}${unit}`,
    feelsLike:copy['native.weatherFeelsLike'].replace('{temperature}',feels+'°'),
    hours:hourly.map(n=>n+'°'),lows:lows.map(n=>n+'°'),highs:highs.map(n=>n+'°'),wind
  });
  const metric=expectedReadings('°C',27,30,25,28,[27,28,28,28,27,26],[25,24,24,25,24,23,23],[28,29,30,29,28,27,26],'13 km/h · S');
  assert.deepEqual(await readings(),metric);
  const wind=tiles.locator('dd').nth(2);
  assert.equal(await wind.locator('[aria-hidden=true]').textContent(),'S');
  assert.equal(await wind.locator('.sr-only').textContent(),copy['native.weatherSouthLabel']);
  assert.equal(await panel.locator('.weather-current .weather-icon[aria-hidden=true]').count(),1);
  const face=p.locator('#widget-display .native-bar [data-face=weather]');
  assert.ok((await face.getAttribute('aria-label')).includes(copy['native.weatherCloudy']));
  assert.equal(await face.evaluate(el=>el.getBoundingClientRect().bottom<=el.closest('.sheet-body').getBoundingClientRect().bottom),true,'mobile Weather bar above the sheet footer');
  const units=p.getByRole('group',{name:copy['native.weatherUnit']});
  const celsius=units.getByRole('button',{name:copy['native.weatherCLabel'],exact:true});
  const fahrenheit=units.getByRole('button',{name:copy['native.weatherFLabel'],exact:true});
  assert.equal(await celsius.textContent(),'°C');
  assert.equal(await fahrenheit.textContent(),'°F');
  const unitBorder=button=>button.evaluate(el=>{
    const style=getComputedStyle(el);
    return [style.borderTopWidth,style.borderTopColor,style.color];
  });
  const [borderWidth,borderColor,textColor]=await unitBorder(celsius);
  assert.equal(borderWidth,'2px');
  assert.equal(borderColor,textColor,'the selected unit has a visible outline in light mode');
  assert.equal((await unitBorder(fahrenheit))[1],'rgba(0, 0, 0, 0)');
  await fahrenheit.press('Space');
  assert.equal(await fahrenheit.getAttribute('aria-pressed'),'true');
  assert.deepEqual(await unitBorder(fahrenheit),[borderWidth,borderColor,textColor]);
  assert.equal((await unitBorder(celsius))[1],'rgba(0, 0, 0, 0)');
  assert.equal(await fahrenheit.evaluate(el=>document.activeElement===el),true);
  assert.equal(await face.locator('.face-reading').textContent(),'81°F');
  assert.equal(await weather.locator('.face-reading').textContent(),'81°F');
  assert.match(await face.getAttribute('aria-label'),/81°F/);
  assert.deepEqual(await readings(),expectedReadings('°F',81,86,77,82,[81,82,82,82,81,79],
    [77,75,75,77,75,73,73],[82,84,86,84,82,81,79],'8 mph · S'));
  await face.press('Enter');assert.equal(await forecast.isVisible(),false);
  await face.press('Enter');assert.equal(await forecast.isVisible(),true);
  await celsius.press('Enter');
  assert.equal(await face.locator('.face-reading').textContent(),'27°C');
  assert.deepEqual(await readings(),metric);
  await p.keyboard.press('Escape');await p.waitForFunction(()=>document.activeElement?.dataset.widget==='weather');
  await p.clock.setFixedTime(new Date());
  await p.setViewportSize({width:1440,height:900});
  await p.emulateMedia({reducedMotion:'no-preference'});
  // A keyboard activation from the FAQ switches away from Development and restores focus on close.
  const devTab=p.locator('.widget-filter [data-filter=dev]');
  await devTab.press('Enter');
  assert.equal(await weather.isHidden(),true);
  const weatherLink=p.getByRole('link',{name:copy.weatherDemoLink});
  await p.locator('summary').filter({hasText:copy.weatherQ}).press('Enter');
  await weatherLink.press('Enter');
  await forecast.waitFor();
  assert.equal(await p.locator('.widget-filter [aria-selected=true]').getAttribute('data-filter'),'day');
  await p.locator('#sheet-prev').press('Enter');
  assert.equal(await p.locator('#sheet-title').textContent(),copy['v9.widget.calendar.name']);
  await p.locator('#sheet-next').press('Enter');
  assert.equal(await p.locator('#sheet-title').textContent(),copy['v9.widget.weather.name']);
  await p.keyboard.press('Escape');
  await p.waitForFunction(()=>document.activeElement?.id==='weather-demo-link');
  assert.equal(await weatherLink.isVisible(),true);
  assert.equal(await weather.isVisible(),true);
  // Prev / Next cycle inside the filter.
  await p.locator('.widget-filter [data-filter=dev]').click();
  const dev=await p.evaluate(()=>[...document.querySelectorAll('#widget-grid .widget-tile')].filter(t=>!t.hidden).map(t=>t.dataset.widget));
  await p.locator(`#widget-grid [data-widget="${dev[0]}"]`).click();
  const seen=[];for(let i=0;i<dev.length;i++){await p.locator('#sheet-next').click();seen.push(await p.locator('#sheet-title').textContent());}
  assert.equal(new Set(seen).size,dev.length);
  await p.locator('#sheet-prev').click();
  assert.equal(await p.locator('#sheet-title').textContent(),seen.at(-2));
  await p.locator('#sheet-close').click();await p.locator('.widget-filter [data-filter=all]').click();
  // Deep link to Calendar shows Join.
  await p.goto('about:blank');await gotoHome(p,url+'#widgets?w=calendar');await p.waitForFunction(()=>document.querySelector('#widget-sheet').open);
  assert.ok(await p.evaluate(()=>{const j=displays.widgets.flyout.querySelector('[data-action=external][data-value=join]');return Boolean(j&&j.getBoundingClientRect().width);}),'Join visible');
  await p.keyboard.press('Escape');await p.waitForFunction(()=>!document.querySelector('#widget-sheet').open,null,{timeout:2000});
  // Tray settings sheet: Disk → In More removes it from the mini bar; Reset → confirm brings it back.
  await p.locator('#tray-sheet-open').click();await p.waitForFunction(()=>document.querySelector('#tray-sheet').open);
  assert.equal(await p.locator('#tray-settings [data-slot-group=hidden] [data-slot-row=weather]').count(),1);
  assert.ok(await p.locator('#tray-settings [data-slot-group=more] [data-slot-detail=neon]').isVisible());
  const diskInBar=()=>p.evaluate(()=>Boolean(displays.placement.nativeBar.querySelector('.bar-trailing > [data-face=disk]')));
  const moveDisk=async to=>{await p.locator('#tray-settings [data-slot-row=disk]').click({button:'right'});await p.locator(`#tray-settings .settings-menu [data-slot-to=${to}]`).click();};
  // The page's sample keeps Disk in More: bring it to the bar first, then send it back with the row menu.
  if(!await diskInBar()){await moveDisk('bar');assert.equal(await diskInBar(),true,'Disk on the mini bar');}
  await moveDisk('more');
  assert.equal(await diskInBar(),false,'mini bar lost Disk');
  await p.locator('#tray-settings [data-slot-reset]').click();
  await p.locator('#tray-settings .settings-reset-dialog button[value=reset]').click();
  await p.waitForTimeout(100);
  // Reset restores the app's shipped order (barDefaults), which has Disk in the bar.
  assert.equal(await p.evaluate(()=>barDefaults.includes('disk')),true);
  assert.equal(await diskInBar(),true,'Disk back after reset');
  assert.equal(await p.locator('#tray-settings [data-slot-group=hidden] [data-slot-row=weather]').count(),1);
  await p.keyboard.press('Escape');
  // Restoring a saved layout from before Weather, Music and Neon preserves custom settings and adds them to Hidden.
  await p.evaluate(()=>{
    const saved=JSON.parse(localStorage.getItem('cala-website-tray'));
    saved.hidden=saved.hidden.filter(id=>!['weather','music'].includes(id));
    saved.bar=saved.bar.filter(id=>id!=='neon');
    saved.columns=8;
    localStorage.setItem('cala-website-tray',JSON.stringify(saved));
  });
  // #feature-tray lands on #widgets.
  await p.goto('about:blank');await gotoHome(p,url+'#feature-tray');await p.waitForTimeout(1500);
  assert.ok(await p.evaluate(()=>Math.abs(document.querySelector('#widgets').getBoundingClientRect().top)<80&&location.hash==='#widgets'),'alias');
  assert.deepEqual(await p.evaluate(()=>[trayPlacement.columns,trayPlacement.hidden]),[8,['weather','music','neon']]);
  // Every tile is the same square at any width and filter, with its symbol, reading and name whole, readable and level with its neighbours.
  const squares=await newPage({locale:'en-US',viewport:{width:1440,height:900},reducedMotion:'reduce'});const squareErrors=watch(squares);
  await squares.clock.setFixedTime(new Date(2026,8,30,12,58));
  await gotoHome(squares,url);
  assert.match(await squares.locator('#widget-grid [data-widget=calendar] .face-reading').textContent(),/^12:58/);
  const measure=()=>squares.evaluate(()=>{
    const grid=document.querySelector('#widget-grid'),edges=grid.getBoundingClientRect(),faults=[];
    const tiles=[...grid.children].filter(tile=>!tile.hidden),boxes=tiles.map(tile=>tile.getBoundingClientRect());
    const spread=values=>Math.max(...values)-Math.min(...values);
    const levels={symbol:[],reading:[],name:[]};
    tiles.forEach((tile,i)=>{
      const id=tile.dataset.widget,box=boxes[i],rect=el=>el.getBoundingClientRect();
      const symbols=[...tile.querySelectorAll('.tile-face svg')],readings=[...tile.querySelectorAll('.face-reading')],name=tile.querySelector('.tile-name'),note=tile.querySelector('.tile-tag');
      if(Math.abs(box.width-box.height)>1)faults.push(`${id} is ${box.width} x ${box.height}`);
      if(box.width<44)faults.push(id+' is under 44 px');
      if(!symbols.length)faults.push(id+' has no symbol');
      for(const el of [...readings,name,...note?[note]:[]]){
        const range=document.createRange();range.selectNodeContents(el);
        for(const line of range.getClientRects())
          if(line.left<box.left+2||line.right>box.right-2||line.top<box.top||line.bottom>box.bottom)faults.push(`${id} "${el.textContent}" leaves the tile`);
        for(let node=el;node!==tile.parentElement;node=node.parentElement){
          const style=getComputedStyle(node);
          if(style.textOverflow==='ellipsis'||style.webkitLineClamp!=='none')faults.push(`${id} "${el.textContent}" can be shortened`);
        }
        if(parseFloat(getComputedStyle(el).fontSize)<10.9)faults.push(`${id} "${el.textContent}" is too small`);
      }
      const lines=new Set([...(()=>{const range=document.createRange();range.selectNodeContents(name);return range.getClientRects();})()].map(line=>Math.round(line.top)));
      if(lines.size>2)faults.push(id+' name takes '+lines.size+' lines');
      for(const el of symbols)levels.symbol.push(rect(el).top-box.top);
      for(const el of readings){
        levels.reading.push(rect(el).bottom-box.top);
        if(rect(el).bottom>rect(name).top+.5||symbols.some(symbol=>rect(symbol).bottom>rect(el).top+.5))faults.push(id+' reading overlaps');
      }
      levels.name.push(rect(name).top-box.top);
      if(note&&symbols.some(symbol=>rect(symbol).right+4>rect(note).left))faults.push(id+' note touches the symbol');
    });
    for(const [part,values] of Object.entries(levels))if(spread(values)>1)faults.push(part+' line off by '+spread(values));
    if(spread(boxes.flatMap(box=>[box.width,box.height]))>1)faults.push('tiles differ in size');
    const columns=getComputedStyle(grid).gridTemplateColumns.split(' ').length;
    tiles.forEach((tile,i)=>{if(Math.abs(boxes[i].left-boxes[i%columns].left)>1||Math.abs(boxes[i].top-boxes[i-i%columns].top)>1)faults.push(tile.dataset.widget+' is out of its row or column');});
    if(Math.abs(boxes[0].left-edges.left)>1)faults.push('the first tile is not at the left edge');
    if(document.documentElement.scrollWidth>innerWidth)faults.push('the page scrolls sideways');
    return {count:tiles.length,columns,width:edges.width,side:boxes[0].width,full:tiles.length%columns===0&&Math.abs(boxes.at(-1).right-edges.right)<=1,faults};
  });
  for(const width of [320,375,390,430,630,664,768,1024,1280,1440,1920]){
    await squares.setViewportSize({width,height:900});
    let side;
    for(const [filter,count] of [['all',21],['day',5],['dev',5],['mac',5],['quick',6]]){
      await squares.locator(`.widget-filter [data-filter=${filter}]`).click();
      const m=await measure();
      side??=m.side;
      assert.deepEqual(m.faults,[],`${width} ${filter}`);
      assert.equal(m.count,count,`${width} ${filter}: tiles`);
      assert.ok(Math.abs(m.side-side)<=1,`${width} ${filter}: ${m.side} px instead of ${side}`);
      if(filter==='all'){
        assert.equal(m.columns,m.width<600?3:7,`${width}: responsive column count`);
        assert.ok(m.full,`${width}: the last row is short`);
        console.log(engine,width,m.columns+' × '+count/m.columns,'cuadros de',m.side.toFixed(1),'px');
      }
    }
  }
  assert.deepEqual(squareErrors,[]);
  // Phone sheet: Start, the widget and the clock share the bar, so Join only appears with Calendar.
  // Worst case is a wide clock: "12:58 p. m." on /es/.
  const phone=await newPage({locale:'en-US',viewport:{width:320,height:800},reducedMotion:'reduce'});const phoneErrors=watch(phone);
  await phone.clock.setFixedTime(new Date(2026,8,30,12,58));
  await gotoHome(phone,url);
  const sheetBar=()=>phone.evaluate(meeting=>{
    const scene=displays.widgets,bar=scene.nativeBar,box=el=>el.getBoundingClientRect(),edges=box(bar);
    const inside=el=>{const r=box(el);return r.width>0&&r.left>=edges.left-.5&&r.right<=edges.right+.5;};
    const clock=bar.querySelector('[data-face=calendar]'),title=bar.querySelector('.join-pill small');
    const outside=Object.entries({clock,time:clock.querySelector('[data-clock]'),date:clock.querySelector('[data-short-date]'),edge:bar.querySelector('.desktop-edge')})
      .filter(([,el])=>!inside(el)).map(([name,el])=>name+' +'+(box(el).right-edges.right).toFixed(1));
    const whole=!title||title.textContent.includes(meeting)&&title.scrollWidth<=title.clientWidth&&inside(title)&&
      box(title).left>=box(bar.querySelector('.bar-start')).right&&box(title).right<=box(clock).left+.5;
    return {id:scene.catalogActive,time:clock.querySelector('[data-clock]').textContent,join:Boolean(title),whole,outside};
  },copy['v12.content.meeting']);
  const crowded=[];
  for(const width of [320,360,375,390,412,430]){
    await phone.setViewportSize({width,height:800});
    await phone.locator(`#widget-grid [data-widget="${ids[0]}"]`).click();
    const shown=new Set();
    for(let i=0;i<ids.length;i++){
      const state=await sheetBar();shown.add(state.id);
      assert.match(state.time,/^12:58/);
      if(state.outside.length||!state.whole||state.join!==(state.id==='calendar'))crowded.push({width,...state});
      await phone.locator('#sheet-next').click();
    }
    assert.equal(shown.size,21,width+': every widget measured');
    await phone.keyboard.press('Escape');await phone.waitForFunction(()=>!document.querySelector('#widget-sheet').open);
  }
  assert.deepEqual(crowded,[],'phone sheet bar: clock, desktop edge and the whole meeting title fit');
  // An open sheet follows the 767 px breakpoint both ways; wider screens keep Join beside every widget.
  await phone.locator('#widget-grid [data-widget=weather]').click();
  for(const [width,join] of [[767,false],[768,true],[767,false],[1440,true],[390,false]]){
    await phone.setViewportSize({width,height:800});
    await phone.waitForFunction(join=>Boolean(displays.widgets.nativeBar.querySelector('.join-pill'))===join,join,{timeout:2000})
      .catch(()=>assert.fail(width+' px Weather sheet: Join should be '+(join?'shown':'hidden')));
  }
  await phone.keyboard.press('Escape');
  await phone.setViewportSize({width:320,height:568});
  await phone.locator('#widget-grid [data-widget=neon]').click();
  const neonOnPhone=phone.locator('#widget-display [data-panel=neon]');
  const scrollable=neonOnPhone.locator('.neon-projects');
  const footer=neonOnPhone.locator('.neon-footer');
  const footerY=(await footer.boundingBox()).y;
  await scrollable.evaluate(el=>{el.scrollTop=el.scrollHeight;});
  assert.ok(await scrollable.evaluate(el=>el.scrollTop>0),'phone can scroll through projects');
  assert.equal((await footer.boundingBox()).y,footerY,'limits stay visible while projects scroll');
  await phone.keyboard.press('Escape');
  assert.deepEqual(phoneErrors,[]);
  // Tray settings callouts stay whole, beside their row and clear of its button, wherever the list is scrolled.
  const misplaced=[];
  for(const [width,height] of [[320,568],[390,844],[1440,900]]){
    const tray=await newPage({locale:'en-US',viewport:{width,height},reducedMotion:'reduce'});const trayErrors=watch(tray);
    await gotoHome(tray,url);
    await tray.locator('#tray-sheet-open').click();
    const list=tray.locator('#tray-settings'),callout=list.locator('.cala-callout[data-shown]');
    const rows=await list.locator('[data-slot-detail]').evaluateAll(buttons=>buttons.map(button=>button.dataset.slotDetail));
    assert.equal(rows.length,8);
    const check=async(id,position)=>{
      await tray.evaluate(()=>settingsCallout.dismiss());
      const button=list.locator(`[data-slot-detail="${id}"]`);
      const scrolled=await list.evaluate(el=>el.scrollTop);
      await button.click();
      await callout.evaluate(node=>Promise.all(node.getAnimations().map(animation=>animation.finished)));
      const state=await button.evaluate(button=>{
        const list=button.closest('#tray-settings'),node=list.querySelector('.cala-callout'),title=node.querySelector('strong');
        const box=node.getBoundingClientRect(),from=button.getBoundingClientRect(),clip=list.getBoundingClientRect();
        const tail=node.querySelector('.callout-tail').getBoundingClientRect(),point=tail.left+tail.width/2;
        const onTop=(element,rect)=>element.contains(document.elementFromPoint(rect.left+rect.width/2,rect.top+rect.height/2));
        const gap=box.bottom<=from.top?from.top-box.bottom:box.top-from.bottom;
        return {
          whole:box.top>=Math.max(0,clip.top)&&box.bottom<=Math.min(innerHeight,clip.bottom)&&box.left>=Math.max(0,clip.left)&&
            box.right<=Math.min(innerWidth,clip.right)&&onTop(node,box),
          // No ellipsis and no cut-off second line.
          uncut:title.scrollWidth<=title.clientWidth&&title.scrollHeight<=title.clientHeight+1,
          beside:gap>=0&&gap<=12&&point>=from.left&&point<=from.right,
          clear:onTop(button,from),
          at:[Math.round(box.top),Math.round(from.top)],
        };
      });
      if(!state.whole||!state.uncut||!state.beside||!state.clear)misplaced.push({width,id,position,scrolled,...state});
    };
    // The list at its top, middle and end, with every button in view there…
    for(const [position,share] of [['top',0],['middle',.5],['end',1]]){
      await list.evaluate((el,share)=>{el.scrollTop=(el.scrollHeight-el.clientHeight)*share;},share);
      const inView=await list.evaluate(el=>{const clip=el.getBoundingClientRect();return [...el.querySelectorAll('[data-slot-detail]')]
        .filter(button=>{const r=button.getBoundingClientRect();return r.top>=clip.top&&r.bottom<=clip.bottom;}).map(button=>button.dataset.slotDetail);});
      for(const id of inView)await check(id,'list '+position);
    }
    // …and every row brought to the first, middle and last line of the visible list.
    for(const id of rows)for(const [position,share] of [['first',0],['centre',.5],['last',1]]){
      await list.locator(`[data-slot-detail="${id}"]`).evaluate((button,share)=>{
        const list=button.closest('#tray-settings'),clip=list.getBoundingClientRect(),r=button.getBoundingClientRect();
        list.scrollTop+=r.top-clip.top-(clip.height-r.height)*share;
      },share);
      await check(id,'row '+position);
    }
    assert.deepEqual(trayErrors,[]);
  }
  assert.deepEqual(misplaced,[],'Tray settings callouts');
  assert.deepEqual(errors,[]);
  console.log(engine,'→ 21 mosaicos (',grid.cols,'columnas a 1440), Clima por teclado con °C/°F, Desarrollo = 5, hoja por widget con Esc y foco, anterior/siguiente, ?w=calendar con Unirse, Disco → Más → restablecer, #feature-tray → #widgets, barra de la hoja de 320 a 430 px, avisos de Bandeja junto a su fila');
}finally{await browser?.close();}});
