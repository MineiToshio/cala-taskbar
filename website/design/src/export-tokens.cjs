const fs = require('node:fs');
const {resolve}=require('node:path');
const {pathToFileURL}=require('node:url');
const {chromium}=require(process.env.CALA_PLAYWRIGHT_MODULE || 'playwright');
const dir=resolve(__dirname,'..');
const contract=require(resolve(dir,'replica-contract.cjs'));
const exportProperties = {
  '.native-bar':['height','padding-left','gap','box-shadow'],
  '.native-bar[data-autohide]':['transition'],
  '.replica .bar-app':['width'],
  '.replica .bar-start':['width'],
  '.bar-start .icon':['width','height'],
  '.app-image':['width','height'],
  '.bar-app[data-running]::after':['width','height','bottom'],
  '.replica .tray-face':['padding-inline'],
  '.face-reading':['font-size','font-weight','font-variant-numeric'],
  '.face-clock':['font-size'],
  '.replica .desktop-edge':['width'],
  '.native-shell':['border-radius','box-shadow'],
  '.flyout':['padding','bottom','gap'],
  '.flyout[data-panel="more"]':['width','gap'],
  '.more-grid':['grid-template-columns','grid-auto-rows'],
  '.preview-panel':['bottom'],
  '.peek-card':['padding','border-radius','gap'],
  '.peek-title, .switch-title':['height','font-size','gap'],
  '.window-thumb':['aspect-ratio','border-radius'],
  '.switcher':['padding'],
  '.switch-card .window-thumb':['aspect-ratio','border-radius'],
  '.replica .switch-card':['padding','border-radius'],
  '.switch-grid':['gap'],
  '.theme-picker':['width','padding','gap'],
  '.theme-swatch':['height','border-radius','transition'],
  '.native-row, .replica .native-row':['font-size','border-radius','gap'],
  '.replica .native-toggle':['width','height','transition'],
  '.native-slider':['height','gap'],
  '.native-slider input::-webkit-slider-runnable-track':['height','border-radius'],
  '.native-card':['border-radius'],
  '.system-meter':['height','gap','grid-template-columns'],
  '.system-spark':['width','height'],
  '.native-month span':['width','height'],
  '.disk-bar':['height','gap'],
  '.disk-row':['height'],
  '.mail-message, .replica .mail-message':['height'],
  '.replica .zone-pill':['height'],
  '.zone-mark':['transition'],
  '.zones-toast':['height'],
  '.guide-pointer':['width','height','transition']
};
function dtcg(prop,value){
  if (/^#[\da-f]{3,8}$/i.test(value)) {
    const raw=value.slice(1);
    const hex=raw.length===3 || raw.length===4 ? [...raw].map(c=>c+c).join('') : raw;
    const channels=hex.match(/../g).map(v=>parseInt(v,16)/255);
    return {$type:'color',$value:{colorSpace:'srgb',components:channels.slice(0,3),...(channels.length===4 ? {alpha:channels[3]} : {})}};
  }
  const size=/^(-?(?:\d+(?:\.\d+)?|\.\d+))(px|rem)$/.exec(value);
  if(size) return {$type:'dimension',$value:{value:+size[1],unit:size[2]}};
  if(prop==='font-weight' && /^\d+$/.test(value)) return {$type:'fontWeight',$value:+value};
  if ((prop==='--font'||prop==='--mono') && value.includes(',')) {
    return {$type:'fontFamily',$value:value.split(',').map(part=>part.trim().replace(/^"|"$/g,''))};
  }
  return {};
}
(async()=>{
 const browser=await chromium.launch({args:JSON.parse(process.env.CALA_CHROMIUM_ARGS || '[]')});
 try {
  const page=await browser.newPage({viewport:{width:1440,height:900},reducedMotion:'reduce'});
  await page.goto(pathToFileURL(resolve(dir,'index.html')).href);
  const inventory=await page.evaluate(({exportProperties,required})=>{
    const rules=[],frames=[];
    let index=0;
    function read(list,media=[]){
      for(const rule of list){
        if(rule instanceof CSSMediaRule){read(rule.cssRules,[...media,rule.conditionText]);continue;}
        if(rule instanceof CSSKeyframesRule){frames.push(rule.cssText);continue;}
        if (!rule.selectorText || !rule.style) continue;
        const probe = document.createElement('div').style;
        const demanded = rule.selectorText.split(', ').flatMap(selector=>required[selector] || []);
        for (const prop of [...(exportProperties[rule.selectorText] || []), ...demanded]) {
          const value = rule.style.getPropertyValue(prop);
          if (value) probe.setProperty(prop,value);
        }
        const expanded = [...probe].filter(prop=>rule.style.getPropertyValue(prop).trim());
        const pending = ['font','background'].filter(prop=>demanded.includes(prop) && rule.style.getPropertyValue(prop).trim() &&
          ![...rule.style].some(item=>item.startsWith(prop+'-') && rule.style.getPropertyValue(item).trim()));
        const propNames=new Set([...rule.style].filter(prop=>prop.startsWith('--')).concat(expanded,pending));
        const properties=Object.fromEntries([...propNames].map(prop=>[prop,rule.style.getPropertyValue(prop).trim()]).filter(([,v])=>v));
        if(Object.keys(properties).length) rules.push({index,selector:rule.selectorText,media,properties});
        index++;
      }
    }
    read(document.styleSheets[0].cssRules);
    return {rules,frames,themes:strings};
  },{exportProperties,required:contract.requiredRules});
  const ext='com.cala.css';
  const tokens={$description:'Cala · v9. Tokens del sitio y de las réplicas, exportados del CSS de index.html.',
    $extensions:{[ext]:{source:'index.html',format:'https://www.designtokens.org/tr/2025.10/format/'}},
    foundation:{},replicas:{},themes:{},motion:{keyframes:{},interpolation:{}}};
  const block=(selector,media,properties)=>{
   let css=selector+' {\n'+Object.entries(properties).map(([prop,v])=>'  '+prop+': '+v+';').join('\n')+'\n}';
   for(const query of [...media].reverse()) css='@media '+query+' {\n'+css.split('\n').map(line=>'  '+line).join('\n')+'\n}';
   return css;
  };
  const paragraphs=['/* Cala v10 · CSS de referencia para la web y las réplicas. */'];
  const duplicateProps=new Set();
  for(const {index,selector,media,properties} of inventory.rules){
   const kept={};
   const family=selector===':root'?tokens.foundation:selector.includes('data-theme')?tokens.themes:tokens.replicas;
   const label=selector===':root' ? 'site' : selector.replace(/[^\w-]+/g,'-').replace(/^-|-$/g,'');
   const group= family[label+'-'+index]={};
   for(const [prop,value] of Object.entries(properties)){
    const key=JSON.stringify([selector,media,prop,value]);
    duplicateProps.add(key);
    kept[prop]=value;
    group[prop.replace(/^--/,'')]={...dtcg(prop,value),$extensions:{[ext]:{value,rule:index,selector,media,property:prop}}};
   }
   if(Object.keys(kept).length) paragraphs.push(block(selector,media,kept));
  }
  const names={};
  for(const [locale,dict] of Object.entries(inventory.themes)){
   for(const [key,name] of Object.entries(dict).filter(([key])=>key.startsWith('theme-'))){
    const property='--'+key+'-'+locale;
    const value=JSON.stringify(name);
    names[property]=value;
    tokens.themes[property.slice(2)]={$extensions:{[ext]:{value,dictionary:key,locale,export:property}}};
   }
  }
  paragraphs.push(block(':root',[],names));
  tokens.behavior={};
  const behaviorProps={};
  function add(name,value,metadata) {
    const property='--'+name;
    behaviorProps[property]=value;
    tokens.behavior[name]={$extensions:{[ext]:{value,export:property,...metadata}}};
  }
  for(const [key,[value,file,script]] of Object.entries(contract.behaviors)){
    const name='behavior-'+key;
    add(name,String(value),{script:key.startsWith('quota-') ? key.slice(6)+':'+value : key.startsWith('travel-') ? key.slice(7)+':'+String(value) : key.startsWith('size-') ? key.slice(5)+':'+String(value) : key+':'+value});
    if(file) add(name+'-swift',String(value),{native:'Sources/Cala/'+file,script});
  }
  for(const [i,condition] of contract.media.entries()) add('media-'+(i+1),JSON.stringify(condition),{condition});
  paragraphs.push(block(':root',[],behaviorProps));
  for(const css of inventory.frames){
   const name=css.split(' ')[1];
   tokens.motion.keyframes[name]={$extensions:{[ext]:{keyframes:css}}};
   paragraphs.push(css);
  }
  fs.writeFileSync(dir+'/tokens.css',paragraphs.join('\n\n').split('\n').map(line=>line.trimEnd()).join('\n')+'\n');
  fs.writeFileSync(dir+'/tokens.json',JSON.stringify(tokens,null,2)+'\n');
  console.log('Exportadas '+duplicateProps.size+' declaraciones CSS y '+Object.keys(names).length+' nombres.');
 } finally {await browser.close();}
})().catch(error=>{console.error(error);process.exitCode=1});
