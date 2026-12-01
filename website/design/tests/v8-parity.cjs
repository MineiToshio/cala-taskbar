const assert=require('node:assert/strict');
const {chromium}=require(process.env.CALA_PLAYWRIGHT_MODULE);
const [url]=process.argv.slice(2);
(async()=>{
 const b=await chromium.launch({args:JSON.parse(process.env.CALA_CHROMIUM_ARGS)});
 try{
  const p=await b.newPage({locale:"en-US",viewport:{width:1440,height:900},reducedMotion:'reduce'});
  await p.goto(url+'archive/v8-index.html');
  const notes=p.locator('[data-window-key=notes]');
  const title=notes.locator('.window-titlebar');const before=await title.boundingBox();
  await title.click({position:{x:before.width*.55,y:before.height/2}});
  assert.equal(await p.evaluate(()=>activeWindow().app),'notes');
  await p.mouse.move(before.x+before.width*.55,before.y+before.height/2);
  await p.mouse.down();await p.mouse.move(before.x+before.width*.55-70,before.y+before.height/2+32,{steps:5});await p.mouse.up();
  const moved=await title.boundingBox();assert.notEqual(moved.x,before.x);
  await notes.locator('[data-window-action=minimize]').click();
  assert.equal(await p.evaluate(()=>windowFor('notes').status),'minimized');
  assert.equal(await p.evaluate(()=>document.activeElement.dataset.app),'notes');
  await p.locator('button[data-app=notes]').first().click();
  assert.equal(await p.evaluate(()=>activeWindow().app),'notes');
  const restored=await title.boundingBox();
  assert.deepEqual([restored.x,restored.y],[moved.x,moved.y]);
  await notes.locator('[data-window-action=close]').click();
  assert.equal(await p.evaluate(()=>windowFor('notes').status),'closed');
  assert.equal(await p.evaluate(()=>document.activeElement.dataset.app),'notes');
  console.log('Archivo v8 → elevar, arrastrar, minimizar, restaurar posición, cerrar y devolver foco');
 }finally{await b.close();}
})().catch(e=>{console.error(e);process.exitCode=1});
