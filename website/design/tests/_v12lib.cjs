// Shared helpers for the v12 tests.
const {chromium,webkit}=require(process.env.CALA_PLAYWRIGHT_MODULE);
exports.launch=engine=>engine==='webkit'?webkit.launch({executablePath:process.env.CALA_WEBKIT}):chromium.launch({args:JSON.parse(process.env.CALA_CHROMIUM_ARGS||'[]')});
exports.watch=page=>{const errors=[];page.on('pageerror',e=>errors.push(e.message));page.on('console',m=>{if(m.type()==='error')errors.push(m.text())});return errors;};
exports.run=main=>main().catch(e=>{console.error(e);process.exitCode=1;});
