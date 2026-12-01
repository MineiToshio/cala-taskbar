const fs = require('node:fs'), path = require('node:path'), zlib = require('node:zlib');
const {chromium} = require(process.env.CALA_PLAYWRIGHT_MODULE);
(async () => {
  const [url,files,output] = process.argv.slice(2);
  const browser = await chromium.launch({args:JSON.parse(process.env.CALA_CHROMIUM_ARGS)});
  try {
    const page = await browser.newPage({viewport:{width:1440,height:900}});
    const cdp = await page.context().newCDPSession(page);
    await cdp.send('Network.enable');
    await cdp.send('Network.setCacheDisabled',{cacheDisabled:true});
    await cdp.send('Emulation.setCPUThrottlingRate',{rate:4});
    await cdp.send('Network.emulateNetworkConditions',{offline:false,latency:400,downloadThroughput:50000,uploadThroughput:50000,connectionType:'cellular3g'});
    await page.addInitScript(() => {
      window.longTasks = [];window.intervals = [];
      if (PerformanceObserver.supportedEntryTypes.includes('longtask')) new PerformanceObserver(l=>longTasks.push(...l.getEntries().map(e=>({start:e.startTime,ms:e.duration})))).observe({type:'longtask'});
      let last;
      const frame = time => { if (last) intervals.push(time-last);last=time;requestAnimationFrame(frame); };
      requestAnimationFrame(frame);
    });
    await page.goto(url,{timeout:90000});
    const control = page.locator('[data-scene=hero] .bar-app[data-app=files]');
    await control.click();
    const measurements = await page.evaluate(()=>({
      firstClickMs:Math.round(performance.now()),
      lastFrames:intervals.slice(-30),
      longTasks,
      loaded:performance.getEntriesByType('resource').map(e=>new URL(e.name).pathname),
    }));
    const relative = new Set(['index.html',...measurements.loaded.filter(url=>url.includes('/assets/')).map(url=>url.split('/assets/')[1]).map(file=>'assets/'+file)]);
    const resources=Object.fromEntries([...relative].map(file=>[file,zlib.gzipSync(fs.readFileSync(path.join(files,file))).length]));
    const result={cpu:4,latency:400,bytesPerSecond:50000,gzipBytes:Object.values(resources).reduce((a,b)=>a+b,0),resources,...measurements};
    fs.writeFileSync(output,JSON.stringify(result,null,2)+'\n');
    console.log(JSON.stringify({gzipBytes:result.gzipBytes,firstClickMs:result.firstClickMs,resources:relative.size,longTasks:result.longTasks.length}));
  } finally {await browser.close();}
})().catch(error=>{console.error(error);process.exitCode=1;});
