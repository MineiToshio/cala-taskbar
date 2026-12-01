// WebKit checks that do not need OS input events (for runs where the macOS screen is locked and
// WebKit drops synthetic mouse input): frames and hit tests, Safari focus on the clicked app,
// English text under an explicit locale, demo label, 320 px overflow, dark window scheme.
const assert=require('node:assert/strict');
const {webkit}=require(process.env.CALA_PLAYWRIGHT_MODULE);
const [url]=process.argv.slice(2);
(async()=>{
 const b=await webkit.launch({executablePath:process.env.CALA_WEBKIT});
 try{
  const p=await b.newPage({locale:'en-US',viewport:{width:1440,height:900},reducedMotion:'reduce'});
  const errors=[];p.on('pageerror',e=>errors.push(e.message));p.on('console',m=>{if(m.type()==='error')errors.push(m.text())});
  await p.goto(url);
  // 1. Safari does not focus a button on click: the hero focuses the clicked app itself.
  const focus=await p.evaluate(()=>{
    const button=document.querySelector('[data-scene=hero] .bar-app[data-app=files]');
    button.dispatchEvent(new MouseEvent('click',{bubbles:true,cancelable:true,detail:1}));
    return {front:displays.hero.front,focused:document.activeElement===button,active:button.hasAttribute('data-active')};
  });
  assert.deepEqual(focus,{front:'files',focused:true,active:true});
  // 2. Explicit English locale: English demo label and Calendar agenda.
  // v12: the tray chapter is gone; the Taskbar demo carries the label.
  await p.locator('[data-demo=taskbar]').evaluate(el=>el.click());
  assert.match(await p.locator('[data-demo=taskbar]').innerText(),/Stop/);
  await p.locator('[data-demo=taskbar]').evaluate(el=>el.click());
  await p.goto(url+'#widgets?w=calendar');
  await p.locator('#widget-display .flyout[data-panel=calendar]').waitFor();
  const agenda=await p.locator('#widget-display .calendar-agenda').innerText();
  assert.match(agenda,/Cala demo with Sam[\s\S]*Now[\s\S]*Video call[\s\S]*Join/);
  const footer=await p.evaluate(()=>{const f=displays.widgets.flyout,last=[...f.querySelectorAll('.native-row')].at(-1).getBoundingClientRect(),box=displays.widgets.root.getBoundingClientRect();return last.bottom<=box.bottom-48&&f.scrollHeight<=f.clientHeight+1;});
  assert.equal(footer,true,'Calendar footer rows visible');
  // 3. Meeting seed inside one day.
  const sameDay=await p.evaluate(()=>{const {start,end}=displays.widgets.events[0];return start.toDateString()===new Date(+end-1).toDateString();});
  assert.equal(sameDay,true);
  // 4. Dark scheme: windows follow the page.
  await p.emulateMedia({colorScheme:'dark',reducedMotion:'reduce'});await p.goto(url);
  const dark=await p.evaluate(()=>getComputedStyle(document.querySelector('[data-scene=hero] [data-window=studio]')).backgroundColor);
  await p.emulateMedia({colorScheme:'light',reducedMotion:'reduce'});await p.goto(url);
  const light=await p.evaluate(()=>getComputedStyle(document.querySelector('[data-scene=hero] [data-window=studio]')).backgroundColor);
  assert.notEqual(dark,light);
  // 5. 320 px, Spanish, 200 % root font: no horizontal overflow.
  await p.setViewportSize({width:320,height:640});await p.goto(url+'?stress=1');
  await p.locator('#language').selectOption('es');
  assert.equal(await p.evaluate(()=>{document.documentElement.style.fontSize='200%';selectWidget('system');return document.documentElement.scrollWidth;}),320);
  assert.deepEqual(errors,[]);
  console.log('webkit → foco de la app pulsada, Detener/Stop con locale explícito, Calendario completo, reunión en un día, ventanas oscuras, 320 px sin desbordar');
 }finally{await b.close();}
})().catch(e=>{console.error(e);process.exitCode=1});
