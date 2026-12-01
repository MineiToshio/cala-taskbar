// ST: the same Header, Row, Toggle, Slider and panel renderers are used across scenes.
const icon = (id, cls = 'icon') => `<svg class="${cls}" aria-hidden="true"><use href="#i-${id}"/></svg>`;
const esc = value => String(value).replace(/[&<>"']/g, char => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[char]));
const app = key => t('native.' + key);
const a = key => esc(app(key));
const fill = (text, values) => text.replace(/\{(\w+)\}/g, (match,key) => values[key] ?? match);
const label = (key, values) => esc(fill(app(key), values));
const caption = key => esc(t('v9.' + key));
const line = (...children) => `<div class="native-line">${children.join('')}</div>`;
const head = (title, end = '') => `<header class="native-head"><span class="grow">${a(title)}</span>${end}</header>`;
const dot = (color = 'var(--status-ok)') => `<i class="native-dot" style="--dot:${color}" aria-hidden="true"></i>`;
const track = (share, color = 'var(--theme-accent)', height = 5) => `<div aria-hidden="true" class="native-track" style="--share:${share}%;--fill:${color};--track:${height}px"><i></i></div>`;
const iconButton = (symbol, title, action = 'external', value = title) =>
  `<button type="button" class="native-icon-button" data-action="${action}" data-value="${esc(value)}" aria-label="${a(title)}">${icon(symbol)}</button>`;
const foot = (symbol, title) => row(symbol, a(title), '', 'external', title);
const row = (symbol, title, sub = '', action = '', value = '', end = '', disabled = false) => {
  const attrs = action ? ` type="button" data-action="${action}" data-value="${esc(value)}"${disabled ? " disabled" : ""}` : '';
  const tag = action ? 'button' : 'div';
  return `<${tag} class="native-row"${attrs}>${symbol.includes('<') ? symbol : symbol ? icon(symbol) : ''}<span class="grow ellipsis">${title}${sub ? `<small class="ellipsis">${sub}</small>` : ''}</span>${end}</${tag}>`;
};
const toggle = (title, checked, id) => `<button type="button" class="native-toggle" role="switch" aria-label="${a(title)}" aria-checked="${checked}" data-action="toggle" data-value="${id}"></button>`;
const slider = (key, value, first, last, max = 100, step = 1) =>
  `<div class="native-slider">${icon(first)}<input type="range" aria-label="${a(key)}" data-range="${key}" min="0" max="${max}" step="${step}" value="${value}" style="--fill:${value / max * 100}%">${icon(last)}</div>`;
const segments = (group, choices, active, blue = false) =>
  `<div class="native-segments" ${blue ? 'data-blue' : ''}>${choices.map(value =>
    `<button type="button" data-action="segment" data-value="${group}:${value}" aria-pressed="${active === value}">${a(value)}</button>`).join('')}</div>`;
const check = icon('check', 'icon native-check');
const divider = '<hr>';

const widgets = [
  ['wifi','wifi',316], ['volume','sound',316], ['claude-codex','provider-spark',380],
  ['system','cpu',420], ['disk','disk',380], ['docker','whale',380], ['servers','rack',380],
  ['projects','code',380], ['mail','envelope',380], ['tasks','checklist',380], ['battery','battery',316],
  ['keyboard','keyboard',316], ['bluetooth','bluetooth',316], ['brightness','sun',316],
  ['user','person',316], ['downloads','download-circle',316], ['trash','trash',316],
  ['calendar','calendar',380], ['join','video',380]
];
const widgetById = Object.fromEntries(widgets.map(widget => [widget[0],widget]));
const widgetName = id => caption('widget.' + id + '.name');
const barDefaults = widgets.slice(0,11).map(([id]) => id);
const moreDefaults = widgets.slice(11,17).map(([id]) => id);
const appIcons = {files:'finder',browser:'safari',mailApp:'mail',notes:'notes',terminal:'terminal',previewApp:'preview',chrome:'chrome',slack:'slack'};
function appImage(id) {
  const file = appIcons[id];
  return file ? '<img class="app-image" alt="" draggable="false" src="assets/app-icons/' + file + '.png">' :
    '<span class="app-image" aria-hidden="true">' + icon('hammer') + '</span>';
}
const appName = id => app('app.' + id);

function smallPanel(scene, id) {
  const s = scene.sample;
  switch (id) {
    case 'wifi': {
      const networks = [['Studio Network',false],['Studio Guest',false],['Workshop',true]];
      const group = (key,items) => items.length ? '<small class="native-group">' + a(key) + '</small>' +
        items.map(([name,secure]) => row('wifi',name,secure ? a('passwordProtected') : '',secure ? 'external' : 'network',secure ? 'wifiSettings' : name)).join('') : '';
      return head('wifi', toggle('wifi',s.wifi,'wifi')) + divider +
        (s.wifi ? (s.network ? row('wifi',esc(s.network),a('connected'),'network',s.network,check) : '') +
          group('knownNetworks',networks.filter(([name,secure]) => !secure && name !== s.network)) +
          group('otherNetworks',networks.filter(([,secure]) => secure)) + divider : '') + foot('gear','wifiSettings');
    }
    case 'volume':
      return head('sound',toggle('sound',s.sound,'sound')) + slider('sound',s.volume,'speaker.fill','speaker.wave.3.fill') +
        divider + foot('gear','soundSettings');
    case 'bluetooth':
      return head('bluetooth',toggle('bluetooth',s.bluetooth,'bluetooth')) + divider +
        (s.bluetooth ? ['Studio Headphones','Travel Mouse'].map(name =>
          row('bluetooth',name,s.devices.includes(name) ? a('connected') : '','device',name,
            s.devices.includes(name) ? check : '')).join('') + divider : '') +
        foot('gear','bluetoothSettings');
    case 'brightness':
      return head('brightness') + slider('brightness',s.brightness,'sun.min','sun') + divider +
        foot('gear','displaySettings');
    case 'battery':
      return head('battery') + divider +
        row('battery','' + a('battery'),'72% · ' + label('remainingTime',{hours:6,minutes:15})) +
        line(icon('leaf'),`<span class="grow">${a('lowPower')}</span>`,toggle('lowPower',s.lowPower,'lowPower')) +
        divider + foot('gear','batterySettings');
    case 'keyboard':
      return head('keyboardLanguage') + divider +
        [['U.S.','US'],[a('spanishInput'),'ES']].map(([name,code]) =>
          row('',name,code,'keyboard',code,s.keyboard === code ? check : '')).join('') +
        divider + foot('gear','keyboardSettings');
    case 'user':
      return head('profiles') + divider + ['Alex Rivera','Studio Guest'].map(name =>
        row('person',name,'','profile',name,s.profile === name ? check : '')).join('') + divider + foot('lock','loginWindow');
    case 'downloads':
      return head('downloads') + divider +
        [['Studio brief.pdf','2.4 MB','file',label('minutesDownload',{count:12})],['Reference assets.zip','37.6 MB','file',label('hoursDownload',{count:1})],['Design handoff','', 'folder',label('hoursDownload',{count:2})]].map(([name,size,symbol,age]) =>
          `<div class="native-line">${row(symbol,name,(size || a('folder')) + ' · ' + age,'download-open',name)}${iconButton('search','findInFinder','download-reveal',name)}</div>`).join('') +
        divider + row('folder',a('openDownloads'),'','download-folder');
    case 'trash':
      return head('trash') + divider + row('trash', !finderAllowed ? a('trashDenied') :
        s.trash == null ? a('trashMeasuring') : s.trash ? label('trashCount',{count:s.trash}) : a('trashEmpty')) +
        (!finderAllowed ? '<small class="subtle">' + a('trashPermission') + '</small>' + foot('gear','openAutomation') : '') + divider +
        foot('folder','openTrash') + row('trash-off',a('emptyTrash'),'','trash-confirm','', '',!finderAllowed || !s.trash);
  }
}

const metrics = ['processor','memory','energy'];
const gigabyte = 2 ** 30, megabyte = 2 ** 20;
const memoryUsed = 9 * gigabyte, memoryTotal = 16 * gigabyte;
const memoryText = (bytes,whole = false) => {
  const [unit,divisor] = bytes >= gigabyte ? ['GB',gigabyte] : ['MB',megabyte];
  const digits = unit === 'GB' && !whole ? 1 : 0;
  return new Intl.NumberFormat(language,{minimumFractionDigits:digits,maximumFractionDigits:digits}).format(bytes/divisor) + ' ' + unit;
};
const consumers = {
  processor:[['browser',6],['chrome',4],['previewApp',3],['mailApp',2],['terminal',2],[null,4]],
  memory:[['chrome',2.1*gigabyte],['xcode',1.6*gigabyte],['slack',1.2*gigabyte],['previewApp',980*megabyte],['notes',720*megabyte],[null,2.4*gigabyte]],
  energy:[['browser',7.2],['chrome',4.8],['mailApp',3.2],['terminal',2.7],['previewApp',2.1],[null,5]]
};
const values = {processor:21,memory:memoryUsed,energy:25};
function metricText(key, value) {
  if (key === 'memory') return memoryText(value);
  if (key === 'processor') return value + '%';
  return new Intl.NumberFormat(language,{minimumFractionDigits:1,maximumFractionDigits:1}).format(value);
}
function spark(index, points = 60) {
  const trace = Array.from({length:points},(_,i) => {
    const level = [20,56,25][index] + ((i * (index + 3)) % (index === 2 ? 11 : 7)) - 2 + (index === 1 ? i / 8 : 0);
    return [i * (130 / (points - 1)),26 * (1 - level / 100)];
  }).map(pair => pair.map(value => value.toFixed(2)).join(',')).join(' ');
  return `<svg class="system-spark" viewBox="0 0 130 26" aria-hidden="true"><polyline points="${trace}"/></svg>`;
}
function systemPanel(scene) {
  const s = scene.sample;
  return head('system') + `<div>${metrics.map((name,index) =>
    `<button type="button" class="system-meter" data-action="segment" data-value="metric:${name}">
      <span class="system-meter-label"><strong>${a(name)}</strong><small>${dot()} ${a('normal')}</small></span>
      <span class="system-value">${name === 'energy' ? values[name] : metricText(name,values[name])}${name === 'memory' ? ` <small>${label('memoryOf',{total:memoryText(memoryTotal,true)})}</small>` : name === 'energy' ? ` <small>${a('impact')}</small>` : ''}</span>${spark(index)}
    </button>`).join('')}</div>` +
    `<div class="system-list-head">${line(`<strong class="grow">${a('topConsumers')}</strong>`,segments('metric',metrics,s.metric))}</div>` +
    `<div class="system-list">${consumers[s.metric].map(([appId,value]) => {
      const score = metricText(s.metric,value);
      const text = appId ? esc(appName(appId)) : a('others');
      const contents = line(appId ? appImage(appId) : icon('gears'),`<span class="grow">${text}</span>`,
        appId ? '' : icon(s.systemExpanded ? 'chevron' : 'right'),`<strong class="tabular">${score}</strong>`) +
        track(value / values[s.metric] * 100,appId ? 'var(--theme-accent)' : 'color-mix(in srgb,var(--ink) 30%,transparent)');
      return appId ? `<div class="consumer">${contents}</div>` :
        `<button type="button" class="consumer" data-action="system-expand" aria-expanded="${s.systemExpanded}">${contents}</button>
        ${s.systemExpanded ? `<div class="system-subrows">${line(a('macos'),`<span class="grow"></span>`,score)}</div>` : ''}`;
    }).join('')}</div>` + divider +
    `<footer class="system-footer">${foot('gauge','activityMonitor')}<button type="button" data-action="panel" data-value="system-details">${a('details')} ${icon('chevron')}</button></footer>`;
}
function systemDetails() {
  const sections = [
    ['cpu','processor',[['appsTasks','17%'],['macos','4%'],['capacity',label('cores',{count:10})]]],
    ['memory','memory',[['inUse',label('memoryUsed',{used:memoryText(memoryUsed),total:memoryText(memoryTotal)})],['apps',memoryText(7.2*gigabyte)],['reserved',memoryText(1.8*gigabyte)],['compressed',memoryText(620*megabyte)],['pressure',a('normal')],['memoryOnDisk',label('memoryUsed',{used:memoryText(461*megabyte),total:memoryText(gigabyte)})]],'memoryNote'],
    ['waveform','macActivity',[['timeOn','1 d 3 h'],['unmeasured',label('processCount',{count:12})],['otherAccounts',label('processCount',{count:4})]],'activitiesNote']
  ];
  return `<div class="native-line"><button type="button" class="native-back grow" data-action="panel" data-value="system">${icon('chevron')} ${a('system')}</button><strong>${a('details')}</strong></div>
    ${sections.map(([glyph,title,rows,note]) => `<section class="native-card details-card">
      ${line(icon(glyph),`<strong>${a(title)}</strong>`)}
      ${rows.map(([name,value]) => line(icon({appsTasks:'grid',macos:'gear',capacity:'layers',inUse:'chart',apps:'grid',reserved:'gear',compressed:'arrows',pressure:'gauge',memoryOnDisk:'disk',timeOn:'clock',unmeasured:'eye-off',otherAccounts:'people'}[name]),`<span class="grow subtle">${a(name)}</span>`,`<span class="tabular">${value}</span>`)).join('')}
      ${note ? `<p class="subtle">${a(note)}</p>` : ''}</section>`).join('')}
    ${foot('gauge','activityMonitor')}`;
}
function diskPanel() {
  const name = (id,name) => id ? name : a('diskOthers');
  return head('storage') +
    `<div class="disk-top"><strong>${label('diskAvailable',{size:'148 GB'})}</strong><small>${label('diskTotal',{size:'512 GB',percent:29})}</small></div>
    <div class="disk-bar" aria-hidden="true"><i></i><i></i><i></i></div>
    <div class="disk-legend subtle">${['used','purgeable','free'].map((key,index) =>
      `<span>${dot(['var(--theme-accent)','color-mix(in srgb,var(--theme-accent) 38%,transparent)','var(--native-line)'][index])} ${a(key)} ${['364 GB','22 GB','126 GB'][index]}</span>`).join('')}</div>` +
    divider + `<strong class="native-group">${a('spaceGoes')}</strong>` +
    `<div class="disk-list">${[['app.fill',a('applications'),70],['hammer',a('developerTools'),46],['tray.full.fill',a('caches'),34],['folder-gear',a('diskProjects'),24],['folder-fill',a('appData'),17],[null,'',173]].map(([symbol,title,size]) =>
      `<div class="disk-row">${line(icon(symbol || 'gears'),`<span class="grow">${name(symbol,title)}</span>`,`<small class="subtle tabular">${size} GB</small>`)}${track(Math.min(100,size / 70 * 100),'color-mix(in srgb,var(--theme-accent) 75%,transparent)',3)}</div>`).join('')}</div>` +
    divider + row('sparkles',a('reviewSpace'),a('reviewSpaceNote'),'external','reviewSpace') + row('refresh',a('measureAgain'),'','measure-disk') + foot('gear','storageSettings');
}

// One locale for every clock and date in the replicas, like the app's Locale.current (Flyout.swift:747, CalendarViews.swift:150):
// the site's language, with the visitor's own region when it speaks that language (es-ES → 14:40, es-PE → 2:40 p. m.).
const replicaLocale = () => {
  const own = (navigator.languages?.[0] || navigator.language || '').toLowerCase();
  return new Intl.Locale(own.startsWith(language + '-') ? own : language === 'es' ? 'es-PE' : 'en-US');
};
const format = (date, options) => new Intl.DateTimeFormat(replicaLocale(),options).format(date);
const time = (date, seconds = false) => format(date,{hour:'numeric',minute:'2-digit',...(seconds ? {second:'2-digit'} : {})});
const addMinutes = (date,minutes) => new Date(+date + 60_000 * minutes);
const quotaLimits = Object.freeze({critical:10,attention:25});
const quotaTone = percent => percent < quotaLimits.critical ? 'critical' : percent < quotaLimits.attention ? 'attention' : 'ok';
function quotaAge(observed) {
  const seconds = Math.max(0,Math.floor((Date.now() - observed) / 1000));
  if (seconds < 5) return app('updatedNow');
  const [key, divisor] = seconds < 60 ? ['updatedSeconds',1] : seconds < 3600 ? ['updatedMinutes',60] :
    seconds < 86400 ? ['updatedHours',3600] : ['updatedDays',86400];
  return fill(app(key),{count:Math.floor(seconds/divisor)});
}
function quotaReset(epoch) {
  const remaining = epoch - Date.now();
  if (remaining <= 0) return a('resetting');
  const date = new Date(epoch);
  const seconds = Math.floor(remaining/1000);
  const days = Math.floor(seconds/86400), hours = Math.floor(seconds/3600)%24, minutes = Math.floor(seconds/60)%60;
  const units = [days && days+' d',hours && hours+' h',minutes && minutes+' min'].filter(Boolean).join(' ') || seconds+' s';
  return label('resetAt',{date:format(date,{weekday:'short'})+' '+date.getDate()+', '+time(date),relative:units});
}
function quotasPanel(scene) {
  return `<div class="quota-title"><strong>${a('quotaTitle')}</strong><span class="subtle">${a('remainingAllowance')}</span></div>` +
    [['Claude','provider-spark','Max',63,44],['Codex','provider-prompt','Plus',31,75]].map(([name,glyph,plan,...percentages],provider) =>
      `<article class="native-card quota-card">${line(icon(glyph),`<b class="grow">${name}</b>`,`<span class="native-badge">${plan}</span>`)}
        ${percentages.map((percent,index) => {
          const color = 'var(--status-' + quotaTone(percent) + ')';
          return `<div class="quota-window">${line(`<span class="grow">${a(index ? 'weekly' : 'fiveHour')}</span>`,`<span><strong>${percent}%</strong> <small>${a('left')}</small></span>`)}
            ${track(percent,color,6)}<p class="subtle" data-reset="${index}">${quotaReset(scene.sample.quota.resets[index])}</p>
            <p class="subtle">${a('noEstimate')}</p></div>`;
        }).join('')}
        ${divider}${line(`<span class="grow subtle quota-age" data-quota-age="${provider}">${esc(quotaAge(scene.sample.quota.observed[provider]))}</span>`,`<button class="quota-refresh" type="button" data-action="refresh" data-value="${name}">${icon('refresh')} <span>${a('refresh')}</span></button>`)}</article>`).join('');
}
const calendarFormat = (date,options) => new Intl.DateTimeFormat(replicaLocale(),options).format(date);
const calendarTimeOptions = (seconds = false) => ({hour:'numeric',minute:'2-digit',...(seconds ? {second:'2-digit'} : {})});
function calendarAgenda(scene,clock) {
  const midnight = new Date(clock.getFullYear(),clock.getMonth(),clock.getDate());
  const tomorrow = new Date(clock.getFullYear(),clock.getMonth(),clock.getDate()+1);
  const horizon = new Date(clock.getFullYear(),clock.getMonth(),clock.getDate()+7,clock.getHours(),clock.getMinutes(),clock.getSeconds());
  const visible = scene.events.filter(event => event.end > clock && event.start < horizon).sort((first,second) => first.start-second.start);
  const next = visible.find(event => event.start > clock);
  const range = new Intl.DateTimeFormat(replicaLocale(),calendarTimeOptions());
  let previousDay;
  if (!visible.length) return `<p class="subtle">${a('noCalendarEvents')}</p>`;
  return visible.map(event => {
    const {start,end,url,name,color} = event;
    const day = start <= clock ? midnight : new Date(start.getFullYear(),start.getMonth(),start.getDate());
    const heading = +day === +midnight ? a('today') : +day === +tomorrow ? a('tomorrow') :
      esc(calendarFormat(day,{weekday:'long',day:'numeric',month:'short'}));
    const group = previousDay !== +day ? `<strong class="calendar-day subtle">${heading}</strong>` : '';
    previousDay = +day;
    return group + `<article class="native-card agenda-event ${start <= clock ? 'agenda-current' : event === next ? 'agenda-next' : ''}">${dot(color)}
      <div class="grow"><b>${name === 'meeting' ? esc(t('v12.content.meeting')) : caption(name)}</b>${start <= clock || event === next ? ` <span class="native-badge">${a(start <= clock ? 'now' : 'next')}</span>` : ''}
      <p>${esc(range.formatRange(start,end))}</p>${url ? `<small>${esc(t('v10.videoCall'))}</small>` : ''}</div>
      ${url ? `<button type="button" data-action="external" data-value="join">${a('join')}</button>` : ''}</article>`;
  }).join('');
}
function calendarPanel(scene) {
  const now = new Date(Date.now());
  const offset = scene.sample.month;
  const month = new Date(now.getFullYear(),now.getMonth() + offset,1);
  const calendarLocale = replicaLocale();
  const weekStart = (calendarLocale.getWeekInfo?.().firstDay ?? calendarLocale.weekInfo?.firstDay ?? 7) % 7;
  const firstDay = (month.getDay() - weekStart + 7) % 7;
  const days = new Date(month.getFullYear(),month.getMonth() + 1,0).getDate();
  const daysOfWeek = Array.from({length:7},(_,i) => calendarFormat(new Date(2024,0,7 + (weekStart+i)%7),{weekday:'narrow'}).toLocaleUpperCase(calendarLocale));
  const monthName = calendarFormat(month,{month:'long',year:'numeric'});
  return `<div class="calendar-clock"><time data-clock-seconds>${esc(calendarFormat(now,calendarTimeOptions(true)))}</time><p class="subtle">${esc(calendarFormat(now,{dateStyle:'full'}))}</p></div>` +
    divider + `<div class="native-line calendar-nav"><strong class="grow">${esc(monthName)}</strong>
      ${iconButton('more','previousMonth','month','-1')}${iconButton('chevron','nextMonth','month','1')}</div>
      <div class="native-month">${daysOfWeek.map(day => `<small>${esc(day)}</small>`).join('')}
      ${'<span></span>'.repeat(firstDay)}
      ${Array.from({length:days},(_,i) => `<span ${offset === 0 && i + 1 === now.getDate() ? 'data-today' : ''}>${i + 1}</span>`).join('')}</div>` +
    divider + line(`<b class="grow">${a('upcoming')}</b>`,`<small class="subtle">${label('nextDays',{days:7})}</small>`) +
    `<div class="calendar-agenda">${scene.agendaMarkup}</div>` +
    divider + foot('calendar','openCalendar') + foot('sliders','configureCalendar') +
    (offset ? row('refresh',a('backToday'),'','month','reset') : '') + foot('gear','notificationSettings');
}

function serverPanel(scene) {
  const samples = [['component-library','Vite',5173,'bolt',215],['studio-web','Next.js',3000,'triangle',300],['studio-data','PostgreSQL',5432,'database',100]];
  const visible = samples.filter(([name]) => !scene.sample.stopped.includes(name));
  const list = (group,rows) => rows.length ? `<b class="server-group subtle">${a(group)}</b>` + rows.map(([name,runtime,port,glyph]) =>
    `<div class="resource-row">${icon(glyph)}<span class="grow"><b>${name}${name === 'component-library' ? ` <span class="server-network" title="${a('serverNetwork')}">${icon('wifi')}</span>` : ''}</b><small>${runtime} · 1 h</small></span>
      <button type="button" class="resource-port" data-action="${port === 5432 ? 'copy-port' : 'external'}" data-value="${port === 5432 ? 'copyAddress' : 'openBrowser'}" aria-label="${a(port === 5432 ? 'copyAddress' : 'openBrowser')}">:${port}${port === 5432 ? '' : ' ↗'}</button>
      ${iconButton('stop','stop','stop-server',name)}</div>`).join('') : '';
  return head('servers',`<small class="subtle">${label('serverRunning',{count:visible.length,size:visible.reduce((sum,item)=>sum+item[4],0) + ' MB'})}</small>${iconButton('refresh','refresh','refresh')}`) +
    (visible.length ? `<section class="native-card server-list">${list('apps',visible.filter(item => item[2] !== 5432))}
      ${list('databases',visible.filter(item => item[2] === 5432))}</section>
      ${visible.length > 1 ? scene.sample.stopAll ? line(`<span class="grow">${label('stopAllQuestion',{count:visible.length})}</span>`,
        `<button data-action="stop-cancel">${a('cancel')}</button><button data-action="stop-confirm">${a('stopAll')}</button>`) : row('stop-circle',a('stopAll'),'','stop-all') : '' }` :
      `<section class="native-card"><b>${a('noServers')}</b><p class="subtle">${a('serverHint')}</p></section>`);
}
const dockerGroups = [
  ['blog',[['db','mariadb:11',false,null,['blog_db']],['web','wordpress:6',false]]],
  ['tienda-api',[['api','node:22',true,3000],['postgres','postgres:16',true,null,['tienda-api_postgres']],['redis','redis:7',false]]],
  ['', [['mailpit','axllent/mailpit',true,8025],['minio','minio/minio:latest',false]]]
];
const visibleContainers = s => dockerGroups.flatMap(([,rows]) => rows).filter(([name]) => !s.dockerRemoved.has(name));
function dockerPanel(scene) {
  const s = scene.sample;
  const container = ([name,image,running,port]) => {
    const active = s.dockerChanges[name] ?? running;
    if (s.dockerConfirm === name) return `<div class="resource-row docker-confirm"><span class="grow">${label('removeContainerQuestion',{name})}</span>
      <button type="button" data-action="docker-cancel">${a('cancel')}</button>
      <button type="button" data-action="docker-remove" data-value="${esc(name)}">${a('removeContainerConfirm')}</button></div>`;
    return `<div class="resource-row">${dot(active ? 'var(--status-ok)' : 'var(--secondary)')}<span class="grow"><b>${name}</b>
      <small>${a(active ? 'running' : name === 'redis' && !(name in s.dockerChanges) ? 'containerExited' : 'stopped')} · ${active ? '3 h · ' : ''}${image}</small></span>
      ${port && active ? `<button type="button" class="resource-port" data-action="external" data-value="openBrowser">:${port} ↗</button>` : ''}
      ${iconButton('ellipsis','dockerActions','docker-menu',name)}${iconButton(active ? 'stop' : 'play',active ? 'stopContainer' : 'start','docker-change',name)}</div>`;
  };
  const runtime = s.docker ? a('running') : a('motorOff');
  const containers = visibleContainers(s);
  const groups = dockerGroups.map(([name,rows]) => [name,rows.filter(([item]) => !s.dockerRemoved.has(item))]).filter(([,rows]) => rows.length);
  const counts = containers.filter(([name,,running]) => s.dockerChanges[name] ?? running).length;
  const volumeUse = volume => {
    const users = containers.filter(([, , , ,mounts]) => mounts?.includes(volume)).map(([name]) => name);
    users.sort((first,second) => first.localeCompare(second,language));
    return users.length ? label('volumeUsed',{names:users.join(', ')}) : a('unused');
  };
  const resources = s.dockerTab === 'images' ?
    [['node:22','825 MB'],['postgres:16','455 MB'],['redis:7','117 MB'],['mariadb:11','402 MB']] :
    [['tienda-api_postgres','118 MB'],['blog_db','84 MB'],['minio-data','23 MB']];
  return head('docker',dot(s.docker ? 'var(--status-ok)' : 'var(--secondary)') + `<small class="subtle">${runtime}</small>` + (s.docker ? toggle('dockerEngine',true,'docker') : '')) +
    (s.docker ? `<small class="subtle">Docker Desktop ${label('dockerRunning',{running:counts,total:containers.length})} ${label('dockerRam',{size:'1.42 GB'})}</small>` +
      segments('dockerTab',['containers','images','volumes'],s.dockerTab,true) +
      `<div class="docker-list">${s.dockerTab === 'containers' ? groups.map(([name,rows]) =>
        `<section class="native-card docker-group">${name ? `<button type="button" class="native-line docker-group-title" data-action="docker-group" data-value="${name}" aria-expanded="${!s.dockerCollapsed.includes(name)}">${icon('chevron')} ${icon('layers')} <b>${name}</b>
            <small class="subtle">${rows.filter(([item,,running]) => s.dockerChanges[item] ?? running).length}/${rows.length}</small></button>` : ''}
          ${s.dockerCollapsed.includes(name) ? '' : rows.map(container).join('')}</section>`).join('') :
          resources.map(([name,size],index) => `<section class="native-card resource-row">${icon(s.dockerTab === 'images' ? 'layers' : 'disk')}
            <span class="grow"><b>${name}</b><small>${size}</small></span>${s.dockerTab === 'volumes' ? `<small>${volumeUse(name)}</small>` : index < 2 ? `<small class="native-badge">${a('inUse')}</small>` : ''}</section>`).join('')}</div>` :
      `<section class="native-card"><b>${a('dockerOff')}</b>${row('play',a('startDocker'),'','toggle','docker')}</section>`) +
    (s.docker ? divider + foot('person','dockerSignIn') + `<small class="subtle">${label('dockerUsed',{used:'3.44 GB',reclaimable:'454.2 MB'})}</small>` + foot('display','openDocker') : '');
}
const projectData = [
  ['Add keyboard navigation','Añadir navegación con teclado','notebook','#42','ciPassed','alex'],
  ['Update deployment workflow','Actualizar el flujo de despliegue','status-page','#15','ciRunning','morgan'],
  ['Polish the onboarding screens','Pulir las pantallas de bienvenida','notebook','#43','ciPassed']
];
function projectPanel(scene) {
  const s = scene.sample;
  const entry = ([en,es,repo,number,status,author],index) =>
    `<button type="button" class="resource-row project-row" data-action="project" data-value="${index}" aria-expanded="${s.projectOpen === String(index)}">
      <span class="project-mark">${icon(index === 1 ? 'code' : 'image')}</span><span class="grow ellipsis"><b>${esc(language === 'es' ? es : en)}</b>
      <small>${repo} · ${number} · ${author ? author + ' · ' : ''}${label('minutesAgo',{count:6})}</small></span><small class="project-badge" data-running="${status === 'ciRunning'}">${status === 'ciRunning' ? '◷' : '✓'} ${a(status)}</small>${icon(s.projectOpen === String(index) ? 'chevron' : 'right')}</button>
      ${s.projectOpen === String(index) ? (index < 2 ? foot('file','viewDiff') : foot('external-arrow','openPr')) + (status === 'ciRunning' ? foot('window','viewCi') : '') : ''}`;
  return head('projects',`<small class="subtle">${label('secondsAgo',{count:6})}</small>${iconButton('refresh','refresh','refresh')}${iconButton('gear','projectSettings')}`) +
    segments('projectTab',['activity','repos'],s.projectTab) +
    (s.projectTab === 'activity' ? `<div class="project-list"><h4>${a('toReview')} <span>2</span></h4>
      ${entry(projectData[0],0)}${divider}${entry(projectData[1],1)}
      <h4>${a('yourPrs')} <span>1</span></h4>${entry(projectData[2],2)}</div>` :
      `<div class="project-list">${row('code','notebook','','external','projects')}${row('code','status-page','','external','projects')}</div>`) +
    divider + `<div class="project-sources subtle">${dot()} GitHub ${dot('var(--secondary)')} Vercel ${dot('var(--secondary)')} Sentry</div>`;
}
// v12 (brief §3): playful, Cala-themed sample mail. Text lives under v12.content.* (EN/ES).
const sampleMessages = [
  ['Lucía','mail1','18:30','#7668d6'],['Desk Club','mail2','17:17','#288455'],['Ana','mail3','16:04','#ad496d'],
  ['Jamie','mail4','14:50','#a96f2f'],['Studio Updates','mail5','13:37','#237fd8']
];
const mailText = (key,part) => t('v12.content.'+key+'.'+part);
const unreadMail = (s,i) => (i < 3 || s.mailUnread.includes(i)) && !s.mailRead.includes(i) && !s.mailRemoved.includes(i);
function mailPanel(scene) {
  const s = scene.sample;
  const isUnread = i => unreadMail(s,i);
  const unread = sampleMessages.filter((_,i) => isUnread(i)).length;
  if (s.mailOpen !== null) {
    const [name,key,date] = sampleMessages[s.mailOpen];
    return line(`<button class="native-back" data-action="mail-back">${icon('chevron')}${a('mail')}</button>`,
      `<strong class="grow">${esc(mailText(key,'subject'))}</strong>`) +
      divider + line(`<b class="grow">${esc(name)}</b>`,`<time>${date}</time>`) + `<p>${esc(mailText(key,key === 'mail1' ? 'body' : 'preview'))}</p>`;
  }
  return `<header class="native-head">${appImage('mailApp')}${a('mail')}
    ${unread ? `<span class="native-badge">${label('unread',{count:unread})}</span>` : ''}<span class="grow"></span>
    ${iconButton('refresh','refresh','refresh')}${iconButton('gear','mailSettings')}</header>` +
    divider + `<div class="mail-list">${sampleMessages.map(([name,key,date,color],i) => {
      if (s.mailRemoved.includes(i)) return '';
      const fresh = isUnread(i);
      const title = esc(mailText(key,'subject'));
      return `<div class="mail-message" ${fresh ? 'data-unread' : ''}>
        ${fresh ? dot('var(--theme-accent)') : '<i class="mail-dot-space"></i>'}
        <button class="native-avatar" style="--avatar:${color}" data-action="mail-select" data-value="${i}" aria-label="${esc(name)}" aria-pressed="${s.mailSelected.includes(i)}">${name.split(' ').map(n => n[0]).join('')}</button>
        <button class="grow ellipsis mail-body" data-action="mail-open" data-value="${i}">${line(`<b class="grow ellipsis">${name}</b>`,`<time>${date}</time>`)}<strong class="ellipsis">${title}</strong><small class="ellipsis">${esc(mailText(key,'preview'))}</small></button></div>`;
    }).join('')}</div>` + divider +
    `<footer class="system-footer">${!s.mailSelected.length ?
      row('envelope',a('markAllRead'),'','mail-read') + foot('external-arrow','openGmail') :
      line(`<span class="native-badge grow">${s.mailSelected.length === 1 ? a('selectedOne') : label('selectedCount',{count:s.mailSelected.length})}</span>`,
        iconButton('folder','archive','mail-remove'),iconButton('trash','deleteMail','mail-remove'),
        iconButton('envelope','readMail','mail-mark'),iconButton('envelope','unreadMail','mail-unread'),iconButton('close','clearMail','mail-clear'))}</footer>`;
}

const taskFixtures = {
  // The first Studio task has one subtask, as in REF tray-tasks (the "1 ›" capsule).
  Studio:[['Review onboarding screens','Revisar las pantallas de bienvenida',0],
    ['Write release notes','Escribir las notas de la versión',1],['Export demo assets','Exportar los archivos de la demo',null]],
  Personal:[['Pick up the prints','Recoger las impresiones',0]]
};
function localDay(date,offset = 0) {
  const day = new Date(date.getFullYear(),date.getMonth(),date.getDate()+offset);
  return [day.getFullYear(),String(day.getMonth()+1).padStart(2,'0'),String(day.getDate()).padStart(2,'0')].join('-');
}
const fixtureTaskDates = list => Object.fromEntries(taskFixtures[list].map(([, ,day],i) => [i,day === null ? '' : localDay(now,day)]));
const tasksFor = s => [...taskFixtures[s.taskList],...s.customTasks.map(value => [value,value])];
const dueTasks = s => {
  const today = localDay(new Date(Date.now()));
  return tasksFor(s).filter((_,i) => !s.taskDone.includes(i) && s.taskDates[i] && s.taskDates[i] <= today).length;
};
function taskDateText(value) {
  const clock = new Date(Date.now());
  if (value === localDay(clock)) return a('today');
  if (value === localDay(clock,1)) return a('tomorrow');
  return esc(format(new Date(value+'T12:00'),{day:'numeric',month:'short'}));
}
function tasksPanel(scene) {
  const s = scene.sample;
  const tasks = tasksFor(s), due = dueTasks(s);
  const title = index => esc(s.taskEdits[index] ?? tasks[index][language === 'es' ? 1 : 0]);
  const editor = (existing = false,index) =>
    `<form class="task-form" data-task-form>
      <input name="task" aria-label="${a(existing ? 'taskTitle' : 'newTask')}" placeholder="${a(existing ? 'taskTitle' : 'taskField')}"
        ${existing ? `value="${title(index)}"` : ''} required maxlength="120">
      <div class="task-editor-controls">
        <button type="button" data-action="task-date">${a('taskDate')}</button><input type="date" name="due" aria-label="${a('taskDate')}" value="${existing ? esc(s.taskDates[index] || '') : ''}" hidden>
        <button type="button" data-action="task-details">${a('details')}</button><label hidden><textarea name="details" aria-label="${a('details')}" placeholder="${a('addDetails')}">${existing ? esc(s.taskDetails[index] || '') : ''}</textarea></label>
        <button type="button" data-action="task-cancel" aria-label="${a('cancel')}">${icon('close')}</button>
      </div>
      <button type="submit">${a(existing ? 'taskDone' : 'add')}</button>
    </form>`;
  return `<header class="native-head"><span class="integration-mark">${icon('check')}</span><button data-action="task-list" aria-label="${a('switchList')}">${icon('chevron')} ${esc(s.taskList)}</button>
    ${due ? `<span class="native-badge task-today">${label('tasksToday',{count:due})}</span>` : ''}<span class="grow"></span>
    ${iconButton('plus','newTask','task-add')}${iconButton('refresh','refresh','refresh')}${iconButton('gear','tasksSettings')}</header>` +
    (s.taskAdding ? editor() : '') +
    `<div class="task-list">${tasks.map((_,i) => {
      if (s.taskDone.includes(i)) return '';
      const parent = s.taskList === 'Studio' && i === 0;
      const bucket = !s.taskDates[i] ? '' : s.taskDates[i] < localDay(new Date(Date.now())) ? 'overdue' : s.taskDates[i] === localDay(new Date(Date.now())) ? 'today' : 'later';
      return `<div class="task-row">${iconButton('circle','markDone','task-toggle',i)}
        ${s.taskEditing === i ? editor(true,i) :
          `<button type="button" class="grow ellipsis task-edit" data-action="task-edit" data-value="${i}">${title(i)}</button>`}
        ${s.taskDates[i] ? `<small class="task-due" data-bucket="${bucket}">${taskDateText(s.taskDates[i])}</small>` : ''}
        ${parent ? `<button type="button" class="task-subtasks" data-action="task-subtasks" aria-expanded="${Boolean(s.subtasksOpen)}" aria-label="${a(s.subtasksOpen ? 'hideSubtasks' : 'showSubtasks')}">1${icon('chevron.down')}</button>` : ''}</div>
        ${parent && s.subtasksOpen ? `<div class="task-row task-child">${iconButton('circle','markDone','external','markDone')}<span class="grow ellipsis">${esc(t('v10.subtask'))}</span></div>` : ''}`;
    }).join('')}</div>
    <details><summary class="subtle">${icon('chevron')}${a('completed')}</summary>
      ${s.taskDone.filter(i => tasks[i]).map(i => `<div class="task-row">${iconButton('check','markNotDone','task-toggle',i)}<span>${title(i)}</span></div>`).join('')}</details>` +
    divider + foot('external-arrow','openTasks');
}

const widgetPanels = {
  system:systemPanel,'system-details':systemDetails,disk:diskPanel,'claude-codex':quotasPanel,
  calendar:calendarPanel,join:calendarPanel,servers:serverPanel,docker:dockerPanel,
  projects:projectPanel,mail:mailPanel,tasks:tasksPanel
};
