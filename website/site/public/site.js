const strings = window.__CALA_STRINGS__ = JSON.parse(document.getElementById('cala-strings').textContent);
const localizedHead = JSON.parse(document.getElementById('cala-head').textContent);
const applicationScript = document.getElementById('cala-application');
const applicationData = JSON.parse(applicationScript.textContent);
const languageSelect = document.querySelector('#language');
let language = document.documentElement.lang;
function t(key) {
  if (!Object.hasOwn(strings[language],key)) throw new Error('Missing translation: ' + key);
  return strings[language][key];
}
function translate(root) {
  const spanishPreference = navigator.languages?.find(code => /^es(?:-|$)/i.test(code));
  const prefersSpain = language === 'es' && spanishPreference?.toLowerCase() === 'es-es';
  for (const element of root.querySelectorAll('[data-i18n]')) {
    element.textContent = (prefersSpain ? element.dataset.esEs : undefined) ?? t(element.dataset.i18n);
  }
  for (const element of root.querySelectorAll('[data-i18n-label]')) element.setAttribute('aria-label',t(element.dataset.i18nLabel));
}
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
const segments = (group, choices, active, blue = false, names = {}) =>
  `<div class="native-segments" ${blue ? 'data-blue' : ''}>${choices.map(value =>
    `<button type="button" data-action="segment" data-value="${group}:${value}" aria-pressed="${active === value}"${names[value] ? ` aria-label="${a(names[value])}"` : ''}>${a(value)}</button>`).join('')}</div>`;
const check = icon('check', 'icon native-check');
const divider = '<hr>';

const widgets = [
  ['wifi','wifi',316], ['volume','sound',316], ['claude-codex','provider-spark',380],
  ['system','cpu',420], ['disk','disk',380], ['docker','whale',380], ['servers','rack',380],
  ['projects','code',380], ['neon','neon',380], ['mail','envelope',380], ['tasks','checklist',380], ['battery','battery',316],
  ['keyboard','keyboard',316], ['bluetooth','bluetooth',316], ['brightness','sun',316],
  ['user','person',316], ['downloads','download-circle',316], ['trash','trash',316],
  ['weather','weather-cloud',336], ['music','music',336], ['calendar','calendar',380], ['join','video',380]
];
const widgetById = Object.fromEntries(widgets.map(widget => [widget[0],widget]));
const widgetName = id => caption('widget.' + id + '.name');
const barDefaults = widgets.slice(0,12).map(([id]) => id);
const moreDefaults = widgets.slice(12,18).map(([id]) => id);
const appIcons = {files:'finder',browser:'safari',mailApp:'mail',notes:'notes',terminal:'terminal',previewApp:'preview',chrome:'chrome',slack:'slack'};
function appImage(id) {
  const file = appIcons[id];
  return file ? '<img class="app-image" alt="" draggable="false" src="/app-icons/' + file + '.svg">' :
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
    case 'music':
      return head('musicService') + divider + foot('music','musicSignIn');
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
    `<div class="disk-top"><strong>${label('diskAvailable',{size:'126 GB'})}</strong><small>${label('diskTotal',{size:'512 GB',percent:25})}</small></div>
    <div class="disk-bar" aria-hidden="true"><i></i><i></i><i></i></div>
    <div class="disk-legend subtle">${['used','purgeable','free'].map((key,index) =>
      `<span>${dot(['var(--theme-accent)','color-mix(in srgb,var(--theme-accent) 38%,transparent)','var(--native-line)'][index])} ${a(key)} ${['364 GB','22 GB','126 GB'][index]}</span>`).join('')}</div><p class="disk-note subtle">${a('purgeableNote')}</p>` +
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

const weatherCurrent = {condition:'Cloudy', temperature:27, feelsLike:30, uv:8, humidity:75, wind:13, clouds:80};
const weatherHourMs = 3_600_000;
const weatherDayMs = 24 * weatherHourMs;
const weatherHourlyConditions = [
  ['Cloudy', 27],
  ['PartlyCloudy', 28],
  ['Clear', 28],
  ['PartlyCloudy', 28],
  ['Cloudy', 27],
  ['Cloudy', 26]
];
// Each array gives the hourly precipitation chance in six four-hour blocks of the Lima day.
const weatherForecast = [
  ['Cloudy', [5,5,3,5,2,5], 25, 28],
  ['PartlyCloudy', [3,2,1,0,1,2], 24, 29],
  ['Clear', [0,0,0,0,0,0], 24, 30],
  ['PartlyCloudy', [4,5,2,0,2,3], 25, 29],
  ['Cloudy', [8,7,5,6,10,12], 24, 28],
  ['Cloudy', [12,14,13,16,19,17], 23, 27],
  ['Rain', [48,52,48,50,55,58], 23, 26]
];
const weatherGlyphs = {Clear:'sun', PartlyCloudy:'weather-partly-cloudy', Cloudy:'weather-overcast', Rain:'weather-rain'};
const weatherNightGlyphs = {Clear:'weather-moon', PartlyCloudy:'weather-partly-cloudy-night'};
const weatherIcon = (condition, {announce = false, night = false} = {}) => {
  const glyph = (night && weatherNightGlyphs[condition]) || weatherGlyphs[condition];
  if (!announce) return icon(glyph,'icon weather-icon');
  return `<svg class="icon weather-icon" role="img" aria-label="${a('weather' + condition)}"><use href="#i-${glyph}"/></svg>`;
};
const weatherTemperature = (celsius, unit, compact = false) =>
  Math.round(unit === 'weatherF' ? celsius * 9 / 5 + 32 : celsius) + (compact ? '°' : app(unit));
const weatherPercent = value => esc(new Intl.NumberFormat(replicaLocale(),{style:'percent'}).format(value / 100));
const weatherPrecipitation = value =>
  `<span class="weather-precip">${icon('weather-umbrella')}${weatherPercent(value)}</span>`;

function weatherForecastRows(unit) {
  const temp = value => weatherTemperature(value,unit,true);
  const weekLow = Math.min(...weatherForecast.map(([, , min]) => min));
  const weekHigh = Math.max(...weatherForecast.map(([, , , max]) => max));
  const rangePercent = value => (value - weekLow) / (weekHigh - weekLow) * 100;
  const timeZone = 'America/Lima';
  const locale = replicaLocale();
  const hourLabel = new Intl.DateTimeFormat(locale,{hour:'numeric',timeZone});
  const localHour = new Intl.DateTimeFormat('en',{hour:'numeric',hourCycle:'h23',timeZone});
  const weekday = new Intl.DateTimeFormat(locale,{weekday:'long',timeZone});
  const now = Date.now();
  // Lima uses a fixed whole-hour UTC offset.
  const currentHour = Math.floor(now / weatherHourMs) * weatherHourMs;
  const today = currentHour - Number(localHour.format(currentHour)) * weatherHourMs;
  const hourly = weatherHourlyConditions.map(([condition,tempC],i) => {
    const time = new Date(currentHour + (i + 1) * weatherHourMs);
    const hour = Number(localHour.format(time));
    const day = Math.floor((time - today) / weatherDayMs);
    const precip = weatherForecast[day][1][Math.floor(hour / 4)];
    return `<li>
      <time datetime="${time.toISOString()}">${esc(hourLabel.format(time))}</time>
      ${weatherIcon(condition,{announce:true,night:hour < 6 || hour >= 18})}
      <span class="sr-only">${a('weatherPrecipitation')}</span>${weatherPrecipitation(precip)}
      <strong>${temp(tempC)}</strong>
    </li>`;
  }).join('');
  const daily = weatherForecast.map(([condition,precipitation,min,max],i) => `
    <tr><th scope="row">${i === 0 ? a('weatherToday') : esc(weekday.format(today + i * weatherDayMs))}</th>
      <td>${weatherPrecipitation(Math.max(...precipitation))}</td>
      <td>${weatherIcon(condition,{announce:true})}</td>
      <td class="subtle weather-low">${temp(min)}</td>
      <td><div class="native-track weather-range" aria-hidden="true" style="--start:${rangePercent(min)}%;--share:${rangePercent(max) - rangePercent(min)}%"><i></i></div></td>
      <td class="weather-high">${temp(max)}</td></tr>`).join('');
  return {hourly,daily};
}

function weatherPanel(scene) {
  const unit = scene.sample.weatherUnit;
  const temp = (value, compact = true) => weatherTemperature(value,unit,compact);
  const [, , low, high] = weatherForecast[0];
  const current = weatherCurrent;
  const fahrenheit = unit === 'weatherF';
  const {hourly,daily} = weatherForecastRows(unit);
  const units = `<div role="group" aria-label="${a('weatherUnit')}">${segments('weatherUnit',['weatherC','weatherF'],unit,false,{
    weatherC:'weatherCLabel', weatherF:'weatherFLabel'
  })}</div>`;
  const title = (key, glyph) => `<h4 class="native-line weather-section-title">${icon(glyph)}${a(key)}</h4>`;
  const tile = (key, glyph, value, detail = '') =>
    `<div class="native-card"><dt class="native-line subtle">${icon(glyph)}${a(key)}</dt><dd>${value}${detail}</dd></div>`;
  return head('weatherCity',units) +
    `<div class="weather-current tabular">
      <div>
        <strong class="weather-temperature">${temp(current.temperature,false)}</strong>
        <b class="weather-condition">${a('weather' + current.condition)}</b>
        <div role="group" aria-label="${a('weatherMax')} ${temp(high,false)}, ${a('weatherMin')} ${temp(low,false)}">
          <span aria-hidden="true">↑ ${temp(high)} / ↓ ${temp(low)}</span>
        </div>
        <div class="subtle">${label('weatherFeelsLike',{temperature:temp(current.feelsLike)})}</div>
      </div>
      ${weatherIcon(current.condition)}
    </div>
    <section class="native-card weather-section">
      ${title('weatherHourly','clock')}
      <ul class="weather-hours tabular" role="list">${hourly}</ul>
    </section>
    <section class="native-card weather-section">
      ${title('weatherDaily','calendar')}
      <table class="weather-forecast tabular" aria-label="${a('weatherDaily')}">
        <colgroup><col><col class="weather-precip-col"><col class="weather-icon-col"><col class="weather-temp-col"><col class="weather-range-col"><col class="weather-temp-col"></colgroup>
        <thead><tr><td></td><th scope="col"><span class="sr-only">${a('weatherPrecipitation')}</span></th><th scope="col"><span class="sr-only">${a('weatherCondition')}</span></th>
          <th scope="col"><span class="sr-only">${a('weatherMin')}</span></th><td></td><th scope="col"><span class="sr-only">${a('weatherMax')}</span></th></tr></thead>
        <tbody>${daily}</tbody>
      </table>
    </section>
    <dl class="weather-tiles tabular">
      ${tile('weatherUV','sun',current.uv + ' · ' + a('weatherUVVeryHigh'),
        `<span class="weather-uv-scale" aria-hidden="true" style="--marker:${current.uv / 11 * 100}%"></span>`)}
      ${tile('weatherHumidity','weather-humidity',weatherPercent(current.humidity))}
      ${tile('weatherWind','weather-wind',fill(a('weatherWindValue'),{
        speed:Math.round(current.wind * (fahrenheit ? 0.621371 : 1)),
        unit:a(fahrenheit ? 'weatherMPH' : 'weatherKMH'),
        direction:`<span aria-hidden="true">${a('weatherSouth')}</span><span class="sr-only">${a('weatherSouthLabel')}</span>`
      }))}
      ${tile('weatherCloudCover','weather-cloud',weatherPercent(current.clouds))}
    </dl>` + foot('gear','weatherSettings');
}

// Fictitious Free-plan projects, ordered by usage like the Cala panel.
const neonProjects = [
  {name:'sample-shop', organization:'Sample Studio', transfer:3.9, compute:41.5},
  {name:'sample-blog', organization:'Sample Labs', transfer:0.12, compute:18},
];
const neonMetrics = [
  {key:'transfer', title:'neonTransfer', unit:'GB', limit:5, digits:2},
  {key:'compute', title:'neonCompute', unit:'CU-h', limit:100, digits:1}
];
const neonLeft = (used,limit) => Math.floor((limit - used) / limit * 100 + 1e-9);
const neonSampleLeft = neonLeft(neonProjects[0].transfer,neonMetrics[0].limit);
const neonSummary = () => fill(app('neonLeft'),{percent:neonSampleLeft});
function neonPanel(scene) {
  const locale = language === 'es' ? 'es-ES' : 'en-US';
  const readAt = scene.sample.neonReadAt ?? new Date(2026,11,28,8,18);
  const clock = new Intl.DateTimeFormat(locale,{hour:'numeric',minute:'2-digit'}).format(readAt);
  const lastRead = label('neonLastRead',{time:clock});
  const cards = neonProjects.map(project => {
    const measures = neonMetrics.map(({key,title,unit,limit,digits}) => {
      const used = project[key];
      const left = neonLeft(used,limit);
      const number = new Intl.NumberFormat(locale,{maximumFractionDigits:digits});
      return `<div class="neon-meter" data-low="${left <= 25}">
        ${line(`<span class="grow">${a(title)}</span>`,`<strong>${label('neonLeft',{percent:left})}</strong>`)}
        ${track((limit - used) / limit * 100,'var(--neon-meter)')}
        <small class="subtle">${label(key === 'transfer' ? 'neonTransferUsage' : 'neonComputeUsage',{
          remaining:number.format(limit - used),used:number.format(used),limit,unit
        })}</small>
      </div>`;
    }).join('');
    return `<section class="native-card neon-project">
      ${line(`<div class="grow"><h4>${esc(project.name)}</h4><small class="subtle">${esc(project.organization)}</small></div>`,
        iconButton('external-arrow','neonOpenProject','neon-project',project.name))}
      ${measures}<small class="subtle">${a('neonReset')}</small>
    </section>`;
  }).join('');
  return `<header class="native-head neon-head">${icon('neon')}<span class="grow">${a('neon')}</span>
    <small class="subtle">${lastRead}</small>
    ${iconButton('refresh','refresh','neon-refresh')}
    ${iconButton('gear','neonSettings','neon-settings')}
    </header><div class="neon-projects">${cards}</div><footer class="neon-footer subtle">${a('neonLimits')}</footer>`;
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
  projects:projectPanel,neon:neonPanel,mail:mailPanel,tasks:tasksPanel,weather:weatherPanel
};
// SB: display, bar, live thumbnail, switcher and Zones share the same model.
const scheme = matchMedia('(prefers-color-scheme:light)');
const reduce = matchMedia('(prefers-reduced-motion:reduce)');
const themes = ['system','graphite','midnight','ocean','sunset','forest','lavender','candy','snow'];
const setPreference = (key,value) => { try { localStorage.setItem(key,value); } catch {} };
const preference = key => { try { return localStorage.getItem(key); } catch { return null; } };
let theme = themes.includes(preference('cala-website-theme')) ? preference('cala-website-theme') : 'system';
let transparency = 0;
const now = new Date();
let finderAllowed = true;
// v12 (brief §4): previews and switcher cards use the app defaults on a depicted 1512 × 982 display, scaled by s.
const uiSizes = Object.freeze({previewWidth:420,previewMin:300,previewMax:560,previewAspect:0.62,switcherMaxCard:360,switcherAspect:0.625,displayW:1512,displayH:982,minScale:0.42});
// SwitcherLayout.layout(count:screen:) from Switcher.swift:68–80, ties going to more columns.
function switcherLayout(count,width = uiSizes.displayW,height = uiSizes.displayH) {
  const n = Math.max(count,1), availW = width * .92 - 28, availH = height * .85 - 28 - 34;
  let best = {cols:1,width:120};
  for (let cols = 1; cols <= Math.min(n,6); cols++) {
    const rows = Math.ceil(n / cols);
    const byW = (availW - (cols - 1) * 8) / cols - 16, byH = (availH - (rows - 1) * 8) / rows - 40;
    const w = Math.min(uiSizes.switcherMaxCard,byW,byH / uiSizes.switcherAspect);
    if (w > best.width || w === best.width && cols > best.cols) best = {cols,width:w};
  }
  return best;
}
const uiTiming = Object.freeze({
  previewOpen:50, peek:40, peekRestore:150, previewClose:300,
  barReflow:200, moreReflow:120, settle:150, retire:170,
  zoneSwap:150, zoneDwell:350, zoneToast:1200, zoneSnap:40,
  edgeDwell:250, edgePush:100, edgeGap:100, edgeAngle:25, edgeTravel:8, edgeStep:6, edgeAnchor:2,
  quickHide:120, hide:500, engage:300, joinRefresh:15000, agendaRefresh:60000
});
// Example meetings stay inside one calendar day, so the agenda never shows a range across midnight.
function dayMeeting(base,offset) {
  const day = new Date(base.getFullYear(),base.getMonth(),base.getDate());
  return new Date(Math.max(+day,Math.min(+addMinutes(day,24*60-31),+addMinutes(base,offset))));
}
const initialMeeting = dayMeeting(now,-5);
const minutesUntil = date => Math.ceil((+date - Date.now()) / 60_000);

function announce(message) { document.querySelector('#replica-announcement').textContent = message; }

const windowSeed = {
  studio:['browser','studio','#369ff1',[.22,.16,.62],[.10,.17,.86]],
  library:['browser','library','#179983',[.33,.14,.48]],
  notes:['notes','notesTitle','#d0a02a',[.02,.03,.56]],
  files:['files','documents','#369ff1',[.02,.03,.56],[.03,.03,.84]],
  terminal:['terminal','console','#1d1d1d',[.60,.50,.38]],
  'mail-window':['mailApp','inbox','#45a5d9',[.13,.15,.58]],
  'preview-window':['previewApp','previewDoc','#bcbccc',[.17,.13,.61]]
};
const heroPlaces = {
  // Notes sits just below Terminal, so its title bar is never covered (v12 fix round #7).
  files:[.02,8,.30], studio:[.24,48,.40], terminal:[.68,16,.28],
  notes:[.74,region => 16 + Math.min(760,region.width*.28)*(region.height < 420 ? .55 : .62) + 10,.24],
  'mail-window':[.30,24,.42], 'preview-window':[.34,32,.40], library:[.30,40,.42]
};
// Phones: the front window at 88 % width, the others cascading behind with only their 24 px title bars showing.
const heroCompactPlaces = {files:[.06,8,.88], studio:[.06,32,.88], terminal:[.06,56,.88], notes:[.06,56,.88], 'mail-window':[.06,56,.88], 'preview-window':[.06,56,.88], library:[.06,56,.88]};
// The Taskbar chapter has its own desktop: two Safari windows and Notes, none of the hero's Finder scene.
const scenePlaces = {themes:{studio:[.30,.08,.52],library:[.06,.20,.46]},taskbar:{studio:[.38,.16,.46],library:[.05,.07,.42],notes:[.71,.05,.25]},switcher:{files:[.04,.06,.42],studio:[.28,.14,.46],terminal:[.62,.36,.34]}};
// Phones have room for wide, staggered windows with each title bar exposed.
const compactFeaturePlaces = {
  taskbar:{notes:[.14,16,.82],library:[.04,50,.84],studio:[.07,84,.90,220]},
  switcher:{terminal:[.12,16,.84],files:[.04,50,.85],studio:[.10,84,.86]}
};
// v11 Features: reduced but real bar configurations, as a user can set them (fewer pinned apps; tray items hidden).
const sceneBars = {
  taskbar:{apps:['files','browser','notes'],faces:['wifi','volume','battery']},
  switcher:{apps:['files','browser','notes','terminal'],faces:['wifi','battery']},
  zones:{apps:['files','notes'],faces:[]},
  themes:{apps:['files','browser','notes','terminal'],faces:['wifi','volume','battery']}
};
const sceneSeeds = {
  hero:['studio','terminal','notes','files','mail-window','preview-window','library'],
  taskbar:['studio','library','notes'], switcher:['studio','library','files','terminal','notes'],
  zones:['files','notes'], tray:[], widgets:[], placement:[], themes:['studio','library']
};
function samples() {
  return {
    wifi:true,network:'Studio Network',sound:true,volume:63,brightness:68,bluetooth:true,devices:['Studio Headphones'],
    lowPower:false,keyboard:'US',profile:'Alex Rivera',trash:4,metric:'processor',systemExpanded:false,month:0,stopped:[],weatherUnit:'weatherC',
    docker:true,dockerChanges:{},dockerRemoved:new Set(),dockerConfirm:null,dockerCollapsed:[],dockerTab:'containers',projectTab:'activity',projectOpen:null,neonReadAt:null,
    mailRead:[],mailRemoved:[],mailSelected:[],mailOpen:null,mailUnread:[],taskList:'Studio',taskDetails:{},taskDates:fixtureTaskDates('Studio'),taskDone:[],taskAdding:false,taskEditing:null,taskEdits:{},customTasks:[]
  };
}
const layouts = [
  ['columns',[[0,0,.5,1],[.5,0,.5,1]]],['thirds',[[0,0,1/3,1],[1/3,0,1/3,1],[2/3,0,1/3,1]]],
  ['grid',[[0,0,.5,.5],[.5,0,.5,.5],[0,.5,.5,.5],[.5,.5,.5,.5]]],
  ['mainSide',[[0,0,2/3,1],[2/3,0,1/3,1]]],['sideMain',[[0,0,1/3,1],[1/3,0,2/3,1]]],
  ['rows',[[0,0,1,.5],[0,.5,1,.5]]],['stacked',[[0,0,.5,1],[.5,0,.5,.5],[.5,.5,.5,.5]]],
  ['wide',[[0,0,.25,1],[.25,0,.5,1],[.75,0,.25,1]]]
];
function layoutIcon(index) {
  return `<svg class="zone-picture" viewBox="0 0 26 16" aria-hidden="true"><rect class="zone-screen" x=".3" y=".3" width="25.4" height="15.4" rx="1"/>${layouts[index][1].map(([x,y,w,h]) =>
    `<rect x="${1+x*24}" y="${1+y*14}" width="${w*24-.35}" height="${h*14-.35}" rx=".35" class="zone-picture-cell"/>`).join('')}</svg>`;
}
const pointerArt = `<svg class="guide-pointer" viewBox="0 0 18 24" aria-hidden="true" hidden><path d="M2 1v18l4.4-4.3 3.7 7.8 2.8-1.3-3.6-7.4 6.2-.4Z" fill="#111" stroke="#fff" stroke-width="1" stroke-linejoin="round"/></svg>`;
const handArt = '<path d="M5 13V7a1.5 1.5 0 0 1 3 0v4-8a1.5 1.5 0 0 1 3 0v7-4a1.3 1.3 0 0 1 2.6 0v5-2a1.3 1.3 0 0 1 2.6 0v6c0 4-2 7-5 7H8l-5-7a1.5 1.5 0 1 1 2-2Z" fill="#fff" stroke="#111" stroke-width="1"/>';
// Mirrors ZonePicking.span: a shared side connects cells, a shared corner does not.
function connectedSpan(zones,anchor,target) {
  const [a,b] = [zones[anchor],zones[target]];
  const x = Math.min(a[0],b[0]), y = Math.min(a[1],b[1]);
  const right = Math.max(a[0]+a[2],b[0]+b[2]), bottom = Math.max(a[1]+a[3],b[1]+b[3]);
  const tolerance = .002, roundoff = 4 * Number.EPSILON;
  const contained = zones.map(([left,top,w,h],index) =>
    left >= x-tolerance && top >= y-tolerance && left+w <= right+tolerance && top+h <= bottom+tolerance ? index : -1
  ).filter(index => index >= 0);
  const reached = new Set([anchor]), frontier = [anchor];
  while (!reached.has(target) && frontier.length) {
    const [left,top,w,h] = zones[frontier.pop()];
    for (const index of contained) {
      if (reached.has(index)) continue;
      const [l,t,width,height] = zones[index];
      const overlapX = Math.min(left+w,l+width)-Math.max(left,l);
      const overlapY = Math.min(top+h,t+height)-Math.max(top,t);
      if (overlapX >= -roundoff && overlapY >= -roundoff && (overlapX > roundoff || overlapY > roundoff)) {
        reached.add(index);
        frontier.push(index);
      }
    }
  }
  return {bounds:[x,y,right-x,bottom-y],members:reached.has(target) ? [...new Set([anchor,target,...contained])] : null};
}

// v11 callout: the website explaining what Cala would do (brief-v11 §4). One per host, tagged "Demo".
// A prompt stays until its outcome; a message stays calloutTiming.stay ms, pauses on hover or focus,
// and is dismissed by Esc, a click elsewhere or the next callout.
const calloutTiming = Object.freeze({stay:4000,stayCompact:3000,fade:140,gap:10,inset:8});
const phoneLayout = matchMedia('(max-width: 767px)');
const callouts = new Set();
class Callout {
  constructor(host,field = () => host.getBoundingClientRect()) {
    this.host = host;
    this.field = field;
    this.node = document.createElement('div');
    this.node.className = 'cala-callout';
    this.node.setAttribute('role','status');
    this.node.setAttribute('aria-live','polite');
    this.node.hidden = true;
    host.append(this.node);
    this.prompt = null;
    this.message = null;
    for (const [type,hold] of [['pointerenter',true],['pointerleave',false],['focusin',true],['focusout',false]])
      this.node.addEventListener(type,() => this.hold(hold));
    callouts.add(this);
  }
  show(options) {
    for (const other of callouts) if (other !== this && other.message) other.dismiss();
    this.message = options;
    // Phones use the compact variant: title only, 3 s (brief-v12 §2).
    this.remaining = phoneLayout.matches ? calloutTiming.stayCompact : calloutTiming.stay;
    this.held = this.node.matches(':hover');
    this.render(true);
    this.arm();
  }
  setPrompt(options) {
    const same = JSON.stringify(options && {...options,anchor:null}) === JSON.stringify(this.prompt && {...this.prompt,anchor:null});
    this.prompt = options;
    if (!this.message) this.render(!same);
  }
  dismiss() {
    clearTimeout(this.timer);
    if (!this.message) return;
    this.message = null;
    this.render(true);
  }
  arm() {
    clearTimeout(this.timer);
    if (this.held || !this.message) return;
    this.started = performance.now();
    this.timer = setTimeout(() => this.dismiss(),this.remaining);
  }
  hold(on) {
    if (!this.message) return;
    if (on && !this.held) { clearTimeout(this.timer); this.remaining -= performance.now() - this.started; }
    this.held = on;
    if (!on) this.arm();
  }
  render(changed = false) {
    const current = this.message || this.prompt;
    if (!current) { this.node.hidden = true; delete this.node.dataset.shown; this.node.removeAttribute('data-kind'); return; }
    if (!this.node.isConnected) this.host.append(this.node);
    const anchor = typeof current.anchor === 'function' ? current.anchor() : current.anchor;
    if (!anchor || !anchor.isConnected || !anchor.getClientRects().length) { this.node.hidden = true; return; }
    const glyph = current.glyph || anchor.querySelector?.('img.app-image,svg.icon')?.outerHTML || '';
    if (changed || this.node.hidden) {
      this.node.dataset.kind = this.message ? 'message' : 'prompt';
      this.node.toggleAttribute('data-compact',Boolean(current.compact) || phoneLayout.matches);
      this.node.innerHTML = `<span class="callout-glyph" aria-hidden="true">${glyph}</span><span class="callout-text"><strong>${esc(current.title)}</strong>${current.body ? `<small>${esc(current.body)}</small>` : ''}</span><em class="callout-tag">${esc(t('v11.demoTag'))}</em><i class="callout-tail" aria-hidden="true"></i>`;
      delete this.node.dataset.shown;
    }
    this.node.hidden = false;
    this.place(anchor,current.row,current.side?.(),current.below,current.top?.());
    if (!this.node.dataset.shown) requestAnimationFrame(() => { if (!this.node.hidden) this.node.dataset.shown = ''; });
  }
  place(anchor,row,side,preferBelow = false,topInset) {
    const field = this.field(), host = this.host.getBoundingClientRect(), a = anchor.getBoundingClientRect();
    // A host that scrolls (Tray settings) offsets its children from the start of its content, not from its visible box.
    const originX = host.left - this.host.scrollLeft, originY = host.top - this.host.scrollTop;
    const w = this.node.offsetWidth, h = this.node.offsetHeight, {gap,inset} = calloutTiming;
    this.node.toggleAttribute('data-side',Boolean(side));
    if (side) {
      // Beside a container (e.g. the More panel) so the callout never hides its neighbours; the tail points at the anchor.
      const box = side.getBoundingClientRect(), cy = a.top + a.height / 2;
      const left = Math.max(field.left + inset,box.left - gap - w);
      const top = Math.max(field.top + inset,Math.min(field.bottom - inset - h,cy - h / 2));
      this.node.removeAttribute('data-below');
      this.node.style.left = left - originX + 'px';
      this.node.style.top = top - originY + 'px';
      this.node.style.setProperty('--tail-y',Math.max(14,Math.min(h - 14,cy - top)) + 'px');
      return;
    }
    const cx = a.left + a.width / 2;
    let left = row ? a.left : cx - w / 2;
    let top = a.top - gap - h, below = false;
    // preferBelow: open under the target (with the tail pointing up at it) when the space above holds its neighbours.
    if (preferBelow && a.bottom + gap + h <= field.bottom - inset || top < field.top + inset) { top = a.bottom + gap; below = true; }
    // A cause in the full-width bar (Start, the clock) may sit under the screen's side insets: clamp sideways to
    // the stage instead, so the tail still lands on it. Vertically the callout always stays inside the screen.
    const across = anchor.closest?.('.native-bar') ? host : field;
    left = Math.max(across.left + inset,Math.min(across.right - inset - w,left));
    top = topInset === undefined ? Math.max(field.top + inset,Math.min(field.bottom - inset - h,top)) : field.top + topInset;
    this.node.toggleAttribute('data-below',below);
    this.node.style.left = left - originX + 'px';
    this.node.style.top = top - originY + 'px';
    // The tail points at the cause even when the panel is clamped to the screen.
    this.node.style.setProperty('--tail',Math.max(12,Math.min(w - 12,cx - left)) + 'px');
  }
  refresh() { if (!this.node.hidden) this.render(); }
}
document.addEventListener('keydown',event => { if (event.key === 'Escape') for (const item of callouts) item.dismiss(); });
document.addEventListener('pointerdown',event => {
  for (const item of callouts) if (item.message && !item.node.contains(event.target)) item.dismiss();
},true);
addEventListener('resize',() => { for (const item of callouts) item.refresh(); });

// A fixed point (where a menu was invoked) used as a callout anchor.
// A pointer that already ended cannot be captured (NotFoundError); the drag then follows the bubbling events instead.
const capturePointer = (node,id) => { try { node.setPointerCapture(id); } catch {} };
function pointAnchor(event,fallback) {
  const box = fallback?.getBoundingClientRect?.();
  const x = event?.clientX || (box ? box.left + box.width / 2 : 0), y = event?.clientY || (box ? box.top : 0);
  const rect = {left:x,right:x,top:y,bottom:y,width:0,height:0,x,y};
  return {isConnected:true,getClientRects:() => [rect],getBoundingClientRect:() => rect,querySelector:() => null};
}
class Display {
  constructor(root) {
    this.root = root;
    this.name = root.dataset.scene;
    this.sample = samples();
    const start = ['hero','widgets'].includes(this.name) ? initialMeeting : dayMeeting(now,6);
    this.events = [
      {start,end:addMinutes(start,30),url:'https://meet.google.com/abc-defg-hij',name:'meeting',color:'#0a84ff'},
      {start:new Date(now.getFullYear(),now.getMonth(),now.getDate()+1,10,30),url:null,name:'workBlock',color:'#a285ec'}
    ];
    this.events[1].end = addMinutes(this.events[1].start,45);
    this.dockMailBadge = 3;
    this.windowNodes = new Map();
    this.windows = this.seedWindows();
    this.front = sceneSeeds[this.name][0];
    this.order = sceneBars[this.name]?.apps.slice() || ['files','browser','mailApp','notes','terminal','previewApp'];
    this.running = new Set(this.order);
    this.pinned = new Set(['files','browser']);
    if (this.name === 'hero') { this.pinned.add('mailApp'); this.running.delete('mailApp'); }
    this.faceOrder = [];
    this.taskLists = new Map();
    this.sample.quota = {pending:[false,false],observed:[+now,+now],resets:[+addMinutes(now,129),+addMinutes(now,5166)]};
    this.added = [];
    this.hiddenFaces = [];
    this.moreOrder = [...moreDefaults.slice(0,3),'disk','docker','tasks',...moreDefaults.slice(3)];
    this.previewApp = '';
    this.panelId = '';
    this.anchor = '';
    this.zoneLayout = 0;
    this.root.classList.add('replica','display');
    if (['hero','taskbar','switcher','zones'].includes(this.name)) this.root.tabIndex = 0;
    this.root.innerHTML = `<svg class="landscape" viewBox="0 0 1440 840" preserveAspectRatio="xMidYMid slice" aria-hidden="true"><use href="#cala-landscape"/></svg>
      <div class="desktop-windows"></div><div class="native-bar"></div>
      <div class="bar-edge" hidden></div><div class="preview-panel native-shell" hidden></div>
      <div class="flyout native-shell" tabindex="-1" hidden></div><div class="switcher native-shell" hidden></div>
      <input class="switch-input" type="text" tabindex="-1" hidden autocomplete="off" spellcheck="false">
      <div class="zone-overlay" hidden></div><div class="zone-picker" hidden></div><div class="zones-toast" hidden></div>
      <div class="native-menu" role="menu" hidden></div>${this.name === 'hero' ? '' : '<div class="guide-pointer tour-pointer" hidden aria-hidden="true"><svg viewBox="0 0 18 24"></svg></div>'}`;
    for (const name of ['native-bar','bar-edge','preview-panel','flyout','switcher','switch-input','zone-overlay','zone-picker','zones-toast','native-menu']) {
      this[name.replace(/-([a-z])/g,(_,letter) => letter.toUpperCase())] = this.root.querySelector('.' + name);
    }
    this.layer = this.root.querySelector('.desktop-windows');
    if (this.name === 'hero') this.layer.insertAdjacentHTML('afterbegin','<p class="desktop-note" data-i18n="normal" aria-hidden="true"></p>');
    this.hint = this.name === 'hero';
    this.callout = new Callout(this.root,() => this.name === 'hero' ? this.region() : this.root.getBoundingClientRect());
    this.root.addEventListener('click',event => this.click(event));
    this.root.addEventListener('dblclick',event => {
      const title = event.target.closest('.desktop-windows .sample-title');
      if (title && !event.target.closest('button')) this.changeWindow(this.windows.find(w => w.id === title.closest('[data-window]').dataset.window),'maximize');
    });
    this.root.addEventListener('pointerover',event => this.over(event));
    this.root.addEventListener('pointerout',event => this.out(event));
    this.root.addEventListener('pointerdown',event => { this.initialSnapshot = false; this.down(event); });
    this.root.addEventListener('pointermove',event => this.move(event));
    this.root.addEventListener('pointerup',event => this.up(event));
    this.root.addEventListener('pointercancel',event => this.up(event,true));
    this.root.addEventListener('lostpointercapture',event => { if (this.drag?.hero) this.up(event,true); });
    this.root.addEventListener('focusin',event => {
      if (event.target.matches('.more-grid .tray-face')) this.rove(event.target);
    });
    this.root.addEventListener('contextmenu',event => this.context(event));
    this.root.addEventListener('auxclick',event => {
      const card = event.target.closest('[data-peek]');
      if (card && event.button === 1) { event.preventDefault(); this.closeWindow(card.dataset.peek); }
    });
    this.root.addEventListener('keydown',event => {
      if (event.key === 'Meta' && this.zonePoint && !this.zoneOverlay.hidden) this.pickZone(...this.zonePoint,true);
      this.key(event);
    });
    this.root.addEventListener('keyup',event => {
      if (event.key === 'Alt' && this.switchState?.shortcut) this.commitSwitcher();
      if (event.key === 'Meta' && this.zonePoint && !this.zoneOverlay.hidden) this.pickZone(...this.zonePoint,false);
      if (event.key === 'Shift' && this.drag?.window && !this.drag.right) this.hideZones();
    });
    this.root.addEventListener('input',event => this.input(event));
    this.root.addEventListener('submit',event => {
      if (!event.target.matches('[data-task-form]')) return;
      event.preventDefault();
      const fields = new FormData(event.target);
      const entry = fields.get('task').trim();
      const index = this.sample.taskEditing ?? tasksFor(this.sample).length;
      if (entry) {
        if (this.sample.taskEditing === null) this.sample.customTasks.push(entry);
        else this.sample.taskEdits[this.sample.taskEditing] = entry;
      }
      this.sample.taskDetails[index] = fields.get('details') || '';
      this.sample.taskDates[index] = fields.get('due') || '';
      this.sample.taskEditing = null;
      this.sample.taskAdding = false;
      this.renderPanel();
    });
    this.root.addEventListener('wheel',event => {
      if (event.target.closest('[data-face=volume]')) {
        event.preventDefault();
        this.sample.volume = Math.max(0,Math.min(100,this.sample.volume + (-event.deltaY * (event.deltaMode === 0 ? .4 : 3))));
        this.updateFaces();
        const input = this.flyout.querySelector('input[data-range=sound]');
        if (input) {
          input.value = this.sample.volume;
          input.style.setProperty('--fill',this.sample.volume + '%');
        }
      }
    },{passive:false});
    this.size = new ResizeObserver(() => this.resize());
    this.size.observe(root);
    if (this.name === 'hero') this.size.observe(this.layer);
  }
  seedWindows() {
    return sceneSeeds[this.name].map((id,i) => {
      const [app,title,color,place,compactPlace] = windowSeed[id];
      const position = this.name === 'zones' && id === 'files' ? [.42,.29,.50] : scenePlaces[this.name]?.[id] || place;
      return {id,app,title,color,place:position,compactPlace,z:20-i,
        // The hero's second Safari window (Theme Gallery) rests minimized, so Safari's preview shows two cards.
        minimized:this.name==='hero' && (id === 'library' || this.root.clientWidth<520 && ['notes','terminal'].includes(id)),
        closed:this.name === 'hero' && ['mail-window','preview-window'].includes(id)};
    });
  }
  resize() {
    const height = this.root.clientHeight;
    const width = this.root.clientWidth;
    const small = width < 520;
    const screen = this.name === 'hero' ? this.layer.getBoundingClientRect() : null;
    const screenKey = screen ? [screen.top-this.root.getBoundingClientRect().top,screen.width,screen.height].map(Math.round).join() : '';
    if (width !== this.width || height !== this.height || screenKey !== this.screenKey) {
      this.screenKey = screenKey;
      this.height = height;
      this.width = width;
      this.small = small;
      this.renderBar();
      this.renderWindows();
      if (this.previewApp) this.preview(this.previewApp);
      if (this.panelId) this.renderPanel();
      if (this.switchState) this.renderSwitcher();
      if (!this.zoneOverlay.hidden) this.paintZones(true);
      if (this.name==='widgets') updateFullSize(this);
    }
  }
  applyTheme() {
    this.root.dataset.theme = theme;
    this.root.dataset.appearance = ['candy','snow'].includes(theme) || theme === 'system' && scheme.matches ? 'light' : 'dark';
    this.root.style.setProperty('--bar-strength',(100 - transparency) + '%');
    const accent = getComputedStyle(this.root).getPropertyValue('--theme-accent').trim();
    const brightness = accent.slice(1).match(/../g).map(pair => parseInt(pair,16)/255)
      .map(value => value <= .04045 ? value/12.92 : ((value+.055)/1.055)**2.4);
    const luminance = .2126*brightness[0]+.7152*brightness[1]+.0722*brightness[2];
    const contrast = 1.05/(luminance+.05);
    this.root.style.setProperty('--join-ink',contrast >= 4 || contrast >= (luminance+.05)/.056 ? '#fff' : '#121212');
  }
  visibleApps() {
    if (this.name === 'tray' || this.name === 'placement') return [];
    if (this.name === 'widgets') return this.small || this.width < 690 ? [] : this.order.slice(0,2);
    const order = this.order.filter(id => this.running.has(id) || this.pinned.has(id));
    if (!this.small) return order;
    // Phones: a real narrow configuration, four pinned apps (brief-v12 §2).
    if (this.name === 'hero') return ['files','browser','mailApp','notes'].filter(id => order.includes(id));
    const compact = order.filter(id => (this.guideApps || ['files','browser','notes']).includes(id));
    return compact.slice(0,this.root.clientWidth >= 390 ? 3 : 2);
  }
  placement() { return this.privatePlacement || (['hero','tray','widgets','placement'].includes(this.name) ? trayPlacement : null); }
  compactSetupBar() {
    // Fit two reorderable apps at maximum icon size in the narrowest phone layouts.
    return this.name === 'themes' && phoneLayout.matches && this.width < 390;
  }
  visibleFaces() {
    // The widget sheet shows only the widget it is about (the clock is always there for Calendar).
    if (this.name === 'widgets') return this.catalogActive && this.catalogActive !== 'calendar' ? [this.catalogActive] : [];
    const placement = this.placement();
    if (placement) {
      if (!placement.trayOn) return [];
      if (!this.small) return placement.bar;
      if (this.name === 'widgets') return placement.bar.filter(id=>id===this.catalogActive || id==='wifi');
      const priority = placement.bar.filter(id=>['wifi','battery','downloads','disk'].includes(id));
      if (['tray','placement'].includes(this.name)) return priority.slice(0,3);
      // Phones keep CPU and memory beside Join, so the tour's widget step works at every width.
      // Phones keep every tray item in More, so the bar fits four apps, More and the clock.
      if (this.name === 'hero') return [];
      return this.joinVisible() ? priority.filter(id=>id==='downloads') : priority.slice(0,2);
    }
    const result = sceneBars[this.name] ? sceneBars[this.name].faces.slice() : this.small ? ['wifi',...(this.name === 'widgets' ? ['system'] : []),'battery'] :
      ['wifi','volume','claude-codex','system','servers','projects','mail','battery'];
    if (this.name === 'themes' && !result.includes('system')) result.splice(1,0,'system');
    if (this.small && this.name !== 'tray' && !sceneBars[this.name] && this.joinVisible()) {
      result.splice(0,result.length,...(this.name === 'widgets' ? ['system'] : []));
    }
    const ids = [...new Set([...this.faceOrder,...result,...this.added])];
    const faces = ids.filter(id => (result.includes(id) || this.added.includes(id)) && !this.hiddenFaces.includes(id) && !this.movedToMore?.includes(id));
    return this.compactSetupBar() ? faces.filter(id => id === 'system') : faces;
  }
  availableMore() {
    if (this.name === 'widgets') return [];
    const placement = this.placement();
    if (placement) return !placement.trayOn ? [] : this.name === 'hero' && this.small ? [...placement.bar,...placement.more] : placement.more;
    if (sceneBars[this.name]) return [];
    const faces = this.visibleFaces();
    const fallback = this.name === 'widgets' ? barDefaults : this.small && this.name !== 'tray' ? barDefaults : ['disk','docker','tasks'];
    return [...new Set([...this.moreOrder,...fallback])].filter(id => !faces.includes(id) && !this.hiddenFaces.includes(id));
  }
  faceBody(id) {
    const reading = (glyph,value = '') => `<span class="face-stack">${icon(glyph)}${value ? `<span class="face-reading">${value}</span>` : ''}</span>`;
    if (id === 'more') return icon('more');
    if (id === 'calendar') return '<span class="face-clock"><time data-clock></time><time data-short-date></time></span>';
    if (id === 'wifi') return icon(this.sample.wifi && this.sample.network ? 'wifi' : 'wifi-off');
    if (id === 'bluetooth') return icon(this.sample.bluetooth ? 'bluetooth' : 'bluetooth-off');
    if (id === 'keyboard') return `<span class="face-language">${this.sample.keyboard}</span>`;
    if (id === 'claude-codex') return `<span class="face-providers">${reading('provider-spark','63%')}${reading('provider-prompt','31%')}</span>`;
    if (id === 'system') return reading('cpu','21%');
    if (id === 'disk') return reading('disk','25%');
    if (id === 'battery') return reading('battery','72%');
    if (id === 'weather') return `<span class="face-stack"><span class="weather-face-icon">${weatherIcon(weatherCurrent.condition)}</span>
      <span class="face-reading">${weatherTemperature(weatherCurrent.temperature,this.sample.weatherUnit)}</span></span>`;
    if (id === 'docker') return '<span class="docker-face' + (this.sample.docker && !this.sample.dockerRemoved.has('redis') && !this.sample.dockerChanges.redis ? ' docker-running' : '') + '">' + reading('whale',this.sample.docker ? String(visibleContainers(this.sample).filter(([name,,on]) => this.sample.dockerChanges[name] ?? on).length) : '') + '</span>';
    if (id === 'servers') return reading('rack',this.sample.stopped.length < 3 ? String(3-this.sample.stopped.length) : '');
    if (id === 'mail') return reading('envelope',String(sampleMessages.filter((_,i)=>unreadMail(this.sample,i)).length || ''));
    if (id === 'tasks') return reading('checklist',dueTasks(this.sample) || '');
    if (id === 'projects') return reading('code','2');
    if (id === 'neon') return reading('neon',neonSampleLeft + '%');
    if (id === 'volume') return icon(!this.sample.sound || this.sample.volume === 0 ? 'speaker.fill' : this.sample.volume < 34 ? 'speaker.wave.1.fill' : this.sample.volume < 67 ? 'sound' : 'speaker.wave.3.fill');
    return icon(widgetById[id][1]);
  }
  face(id,inMore = false,index = 0) {
    const name = this.faceLabel(id);
    const tab = inMore ? index > 0 ? -1 : 0 : 0;
    return `<button type="button" class="tray-face" data-face="${id}" tabindex="${tab}" aria-label="${name}">${this.faceBody(id)}</button>`;
  }
  faceLabel(id) {
    if (id === 'weather') return [widgetName(id),a('weather' + weatherCurrent.condition),weatherTemperature(weatherCurrent.temperature,this.sample.weatherUnit)].join(', ');
    if (id === 'neon') return widgetName(id) + ', ' + esc(neonSummary());
    return id === 'more' ? a('more') : widgetName(id);
  }
  renderBar() {
    const active = this.windows.find(window => window.id === this.front && !window.closed && !window.minimized);
    const leading = this.visibleApps().map(id => {
      const windows = this.windows.filter(window => window.app === id && !window.closed);
      return `<button type="button" class="bar-app" data-app="${id}" aria-label="${esc(appName(id))}"
        ${this.running.has(id) ? windows.length ? 'data-running' : 'data-running data-no-windows' : ''}
        ${active?.app === id ? 'data-active' : ''}>${appImage(id)}${id === 'mailApp' && this.dockMailBadge ? `<sup class="mail-app-badge">${this.dockMailBadge}</sup>` : ''}</button>`;
    }).join('');
    const trayOn = this.placement()?.trayOn !== false;
    const clockOn = trayOn && !this.compactSetupBar();
    this.nativeBar.innerHTML = `<div class="bar-leading"><button type="button" class="bar-start" data-action="start" aria-label="${a('startMenu')}">${icon('grid')}</button>${leading}</div><div class="bar-spacer"></div>
      <div class="bar-trailing">${trayOn && this.joinVisible() && !['tray','placement'].includes(this.name) && !sceneBars[this.name] ? this.joinFace() : ''}${this.availableMore().length ? this.face('more') : ''}
      ${this.visibleFaces().map(id => this.face(id)).join('')}${clockOn ? this.face('calendar') : ''}
      <button class="desktop-edge" type="button" data-action="desktop" aria-label="${a('showDesktop')}"></button></div>`;
    this.updateClock();
    this.fitBar();
  }
  meetingTitle() {
    const title = t('v12.content.meeting');
    return esc(title.length > 22 ? title.slice(0,21) + '…' : title);
  }
  get meeting() { return this.events[0].start; }
  set meeting(start) {
    this.events[0].start = start;
    this.events[0].end = addMinutes(start,30);
  }
  joinVisible() {
    // Phones show no Join capsule; the meeting is later today and Calendar still lists it (brief-v12 §2, D3).
    // Up to 767 px the hero bar has no room for the whole title beside its tray items.
    if (this.name === 'hero' && (this.small || phoneLayout.matches)) return false;
    // Nor does the phone widget sheet beside another widget: the capsule would push the clock out.
    if (this.name === 'widgets' && phoneLayout.matches && this.catalogActive !== 'calendar') return false;
    const {start,end,url} = this.events[0];
    const clock = Date.now();
    return this.placement()?.trayOn !== false && Boolean(url) && +start - clock <= 300_000 && clock < +end && +start !== this.hiddenMeeting;
  }
  joinFace() {
    return `<button type="button" class="tray-face join-pill" data-face="join" tabindex="${'0'}">${icon('video')} <span>${a('join')}
      <small>${this.meetingTitle()} · ${minutesUntil(this.meeting) > 0 ? label('inMinutes',{count:minutesUntil(this.meeting)}) : a('nowBar')}</small></span></button>`;
  }
  updateFaces() {
    this.root.querySelectorAll('[data-face]').forEach(button => {
      if (['join','calendar'].includes(button.dataset.face)) return;
      button.innerHTML = this.faceBody(button.dataset.face);
      if (button.dataset.face === 'weather') button.setAttribute('aria-label',this.faceLabel('weather'));
    });
  }
  updateClock() {
    const date = new Date(Date.now());
    for (const [attr,value] of [
      ['clock',time(date)], ['short-date',format(date,{day:'numeric',month:'short',year:'numeric'})],
      ['clock-seconds',calendarFormat(date,calendarTimeOptions(true))]
    ]) this.root.querySelectorAll(`[data-${attr}]`).forEach(element => { element.textContent = value; });
    this.refreshReadings();
    this.refreshJoin();
  }
  refreshJoin(force = false) {
    if (!force && Date.now() < (this.nextJoinUpdate || 0)) return;
    this.nextJoinUpdate = Date.now() + uiTiming.joinRefresh;
    const join = this.nativeBar.querySelector('[data-face=join]');
    if (!['tray','placement'].includes(this.name) && !sceneBars[this.name] && Boolean(join) !== this.joinVisible()) {
      if (this.small) { this.renderBar(); return; }
      join?.remove();
      if (!join) this.nativeBar.querySelector('.bar-trailing')?.insertAdjacentHTML('afterbegin',this.joinFace());
    } else if (join) {
      join.querySelector('small').innerHTML = this.meetingTitle() + ' · ' + (minutesUntil(this.meeting) > 0 ? label('inMinutes',{count:minutesUntil(this.meeting)}) : a('nowBar'));
    }
    this.fitBar();
  }
  refreshReadings() {
    this.flyout.querySelectorAll('[data-quota-age]').forEach(node => {
      node.textContent = quotaAge(this.sample.quota.observed[+node.dataset.quotaAge]);
    });
    this.flyout.querySelectorAll('[data-reset]').forEach(node => {
      node.innerHTML = quotaReset(this.sample.quota.resets[+node.dataset.reset]);
    });
    this.flyout.querySelectorAll('.quota-refresh').forEach((button,index) => {
      button.disabled = this.sample.quota.pending[index];
      button.lastElementChild.textContent = app(button.disabled ? 'refreshing' : 'refresh');
    });
    const agenda = this.flyout.querySelector('.calendar-agenda');
    if (agenda && Date.now() >= this.nextAgendaUpdate) {
      this.nextAgendaUpdate = Date.now() + uiTiming.agendaRefresh;
      const markup = calendarAgenda(this,new Date(Date.now()));
      if (markup !== this.agendaMarkup) { this.agendaMarkup = markup; agenda.innerHTML = markup; }
    }
  }
  fitBar() {
    const bar = this.nativeBar;
    const optional = [...bar.querySelectorAll('.bar-app')].reverse();
    for (const appButton of optional) appButton.hidden = false;
    for (const appButton of optional) {
      if (bar.scrollWidth <= bar.clientWidth) break;
      appButton.hidden = true;
    }
  }
  sampleMarkup(window,clone) {
    const title = this.windowTitle(window,true);
    const buttons = ['close','minimize','maximize'].map((action,i) =>
      `<button type="button" data-window-action="${action}" aria-label="${esc(fill(t('demo.window-'+action),{window:title}))}"><span aria-hidden="true">${['×','−','+'][i]}</span></button>`).join('');
    const titlebar = `<div class="sample-title" ${clone ? '' : 'tabindex="0"'}><span class="traffic" ${clone ? 'aria-hidden="true"' : ''}>${clone ? '<i></i><i></i><i></i>' : buttons}</span><span class="ellipsis">${esc(title)}</span></div>`;
    // v12 (brief §3): playful, Cala-themed sample content (v12.content.*). Claims map to INVENTORY V12-02.
    const c = key => esc(t('v12.content.' + key));
    const lines = widths => widths.map(width => `<i style="width:${width}%"></i>`).join('');
    if (window.app === 'terminal') return titlebar + `<pre><span>$ npm run dev</span>\n${c('terminal.ready')}\n<em>${c('terminal.comment')}</em></pre>`;
    if (window.app === 'files') return titlebar + `<div class="sample-files"><aside>${esc(t('documents'))}</aside><ul>${['files.desk','files.zones','files.weekend','dmg','files.coffee'].map(key => `<li>${icon(key === 'files.weekend' ? 'chart' : 'file')} <span class="ellipsis">${key === 'dmg' ? 'Cala.dmg' : c(key)}</span></li>`).join('')}</ul></div>`;
    if (window.app === 'browser' && window.title === 'library') return titlebar + `<div class="safari-chrome"><span>${c('safari2.url')}</span></div>
      <article class="sample-page safari-page library-page"><h4>${c('safari2.heading')}</h4>
      <div class="theme-swatches">${themes.map(id => `<span data-swatch="${id}"><b></b><small>${esc(t('theme-' + id))}</small></span>`).join('')}</div></article>`;
    if (window.app === 'browser') return titlebar + `<div class="safari-chrome"><span>${c('safari1.url')}</span></div>
      <article class="sample-page safari-page"><small>${c('safari1.kicker')}</small><h4>${c('safari1.heading')}</h4>
      <ul><li>${c('safari1.item1')}</li><li>${c('safari1.item2')}</li><li>${c('safari1.item3')}</li></ul></article>`;
    if (window.app === 'mailApp') {
      const [sender,,clock,color] = sampleMessages[0];
      return titlebar + `<div class="sample-mail"><aside><b>${icon('envelope')}<span class="ellipsis">${esc(title)}</span><em>3</em></b></aside>
        <ul>${sampleMessages.slice(0,3).map(([name,key,time],index) => `<li ${index ? '' : 'data-selected'}>${index < 3 ? '<i></i>' : ''}<b class="ellipsis">${esc(name)}</b><time>${time}</time></li>`).join('')}</ul>
        <article><header><span class="mail-avatar" style="--avatar:${color}">L</span><span class="grow"><b>${esc(sender)}</b><small>${c('mail.to')}</small></span><time>${clock}</time></header>
          <h6>${esc(mailText('mail1','subject'))}</h6><p>${esc(mailText('mail1','body'))}</p></article></div>`;
    }
    if (window.app === 'previewApp') return titlebar + `<div class="sample-preview"><aside><span data-current><b></b>${lines([80,60,70])}</span><span>${lines([75,85,55,70])}</span></aside>
      <div class="preview-sheet zones-sketch" aria-hidden="true"><i></i><i></i><i></i></div></div>`;
    return titlebar + `<div class="sample-notes"><aside><span data-selected><b>${c('notes.title')}</b><small>09:41</small></span><span><b>${c('notes.other1')}</b><small>08:15</small></span><span><b>${c('notes.other2')}</b><small>07:50</small></span></aside>
      <div class="sample-page"><h5>${c('notes.title')}</h5><ul class="note-checks">${[1,2,3,4,5].map(n => `<li>✓ ${c('notes.item' + n)}</li>`).join('')}</ul></div></div>`;
  }
  makeWindow(window,clone = false) {
    const el = document.createElement('div');
    el.className = 'sample-window';
    el.dataset.app = window.app;
    el.dataset.window = window.id;
    el.style.setProperty('--sample-color',window.color);
    el.innerHTML = this.sampleMarkup(window,clone);
    el.dataset.language = language;
    if (!clone) this.placeWindow(window,el);
    return el;
  }
  region() {
    return this.layer.getBoundingClientRect();
  }
  // Depicted-display scale s = clamp(0.42, min(screenW / 1512, screenH / 934), 1).
  depictScale() {
    const box = this.name === 'hero' ? this.region() : {width:this.root.clientWidth,height:this.root.clientHeight - 48};
    return Math.max(uiSizes.minScale,Math.min(1,box.width / uiSizes.displayW,box.height / (uiSizes.displayH - 48)));
  }
  regionBox() {
    const region = this.region(), root = this.root.getBoundingClientRect();
    return {left:region.left-root.left,top:region.top-root.top,width:region.width,height:region.height};
  }
  centerOnRegion() {
    if (this.name !== 'hero') return;
    const box = this.regionBox();
    for (const node of [this.zonePicker,this.zonesToast]) node.style.left = box.left+box.width/2+'px';
    // Below the copy band: the strip and its toast sit at the top of the screen, as in the app.
    this.zonePicker.style.top = box.top + 14 + 'px';
    this.zonesToast.style.top = box.top + 52 + 'px';
  }
  clampFrame(frame) {
    const region = this.region();
    const width = Math.min(frame.width,region.width), height = Math.min(frame.height,region.height);
    return {left:Math.max(0,Math.min(region.width-width,frame.left)),top:Math.max(0,Math.min(region.height-height,frame.top)),width,height};
  }
  windowFrame(window) {
    if (this.name !== 'hero') {
      if (this.name==='zones' && window.snapFrame) {
        const frame=this.zoneFrame(window.snapFrame);
        window.frame={...frame};
        return window.frame;
      }
      // Phones: Zones shows one wide Documents window and a strip of Notes above it (v12 fix round #12).
      if (this.name === 'zones' && (this.small || phoneLayout.matches) && !window.frame) {
        const W = this.root.clientWidth, H = this.root.clientHeight - 48, width = W - 16;
        const notesTop = phoneLayout.matches ? 88 : 10;
        if (window.id === 'notes') return {left:8,top:notesTop,width,height:Math.round(H*.5)};
        const top = Math.max(notesTop + 44,Math.round(H*.28));
        return {left:8,top,width,height:Math.max(120,Math.min(Math.round(width*.62),H-top-10))};
      }
      const compact = this.small && phoneLayout.matches && compactFeaturePlaces[this.name]?.[window.id];
      if (compact && !window.frame) {
        const [x,top,fraction,minHeight = 0] = compact;
        const width = this.root.clientWidth * fraction;
        return {left:this.root.clientWidth*x,top,width,height:Math.max(width*.62,minHeight)};
      }
      const [x,y,fraction] = window.place;
      const width = Math.min(560,this.root.clientWidth * (this.small ? Math.max(.62,fraction) : fraction));
      return window.frame || {left:Math.min(this.root.clientWidth-width-8,this.root.clientWidth*x),
        top:this.root.clientHeight*y,width,height:Math.min(width*.62,this.root.clientHeight*.59)};
    }
    const region = this.region();
    const free = window.freeFrame && (window.freeFrame = this.clampFrame(window.freeFrame));
    if (window.zoomed) return {left:0,top:0,width:region.width,height:region.height};
    if (window.snapFrame) return this.zoneFrame(window.snapFrame);
    if (free) return free;
    // v11 hero seeds: x and width as fractions of the screen, y in px from its top (brief-v11 §1.1).
    const seed = (this.small ? heroCompactPlaces : heroPlaces)[window.id] || heroPlaces.studio;
    const width = Math.min(760,region.width*seed[2]);
    const top = typeof seed[1] === 'function' ? seed[1](region) : seed[1];
    // Short screens (1280 × 720 gives 340 px) use a flatter window so Safari keeps a clear gap above the bar.
    const ratio = region.height < 420 ? .55 : .62;
    return this.clampFrame({left:region.width*seed[0],top,width,height:Math.max(80,Math.min(width*ratio,region.height-top-20))});
  }
  // A note never shows half a line: checklist items that do not fit whole are hidden, from the first one that overflows.
  clipLines(el) {
    const page = el.querySelector('.sample-page');
    if (!page) return;
    const items = [...page.querySelectorAll('li')];
    for (const item of items) item.hidden = false;
    const box = page.getBoundingClientRect(), win = el.getBoundingClientRect();
    if (!box.height || !win.height) return;
    const limit = Math.min(box.bottom,win.bottom) - 10 + .5;
    let cut = false;
    for (const item of items) { cut = cut || item.getBoundingClientRect().bottom > limit; item.hidden = cut; }
  }
  placeWindow(window,el) {
    const frame = this.windowFrame(window);
    for (const [key,value] of Object.entries(frame)) el.style[key] = value + 'px';
    if (window.app === 'notes') this.clipLines(el);
    el.style.zIndex = String(this.peekId === window.id ? 27 : window.id === this.front ? 26 : window.z);
    el.toggleAttribute('data-front',this.front === window.id);
    const zoom = el.querySelector('[data-window-action=maximize]');
    if (zoom) {
      zoom.setAttribute('aria-pressed',String(Boolean(window.zoomed)));
      zoom.setAttribute('aria-label',fill(t(window.zoomed ? 'demo.window-restore' : 'demo.window-maximize'),{window:this.windowTitle(window)}));
      zoom.firstElementChild.textContent = window.zoomed ? '−' : '+';
    }
  }
  // Hero prompt chain (brief-v11 §3): Finder → drag → clock. Each step hides once its outcome happens.
  updateHint() {
    // The Setup stage's "Drag icons" prompt also steps aside while a preview or panel is open (v12 fix round #6).
    if (this.setupPrompt !== undefined) {
      this.callout.setPrompt(!this.setupPrompt || !this.previewPanel.hidden || this.panelId ? null : {...this.setupPrompt,title:t(this.setupPrompt.titleKey)});
      return;
    }
    if (!this.hint) return;
    if (this.front === 'files' && !this.finderReached) {
      this.finderReached = true;
      clearTimeout(this.clockTimer);
      this.clockTimer = setTimeout(() => { this.clockDue = true; this.updateHint(); },8000);
    }
    if (this.dragTaught) this.clockDue = true;
    const files = this.windowNodes.get('files');
    const touring = this.root.hasAttribute('data-touring');
    let prompt = null;
    // A prompt steps aside while a preview or a panel is open, and comes back when it closes (v11 red team #2).
    const busy = !this.previewPanel.hidden || Boolean(this.panelId);
    if (touring || busy) prompt = null;
    else if (!this.finderReached) prompt = {title:phoneLayout.matches ? t('v12.tapFinder') : t('v10.finderHint'),anchor:() => this.nativeBar.querySelector('.bar-app[data-app=files]:not([hidden])')};
    else if (!this.clockDue && files && !files.hidden && this.front === 'files')
      prompt = {title:t('v10.dragHint'),anchor:() => this.windowNodes.get('files')?.querySelector('.sample-title'),glyph:icon('pointer')};
    else if (this.clockDue && !this.clockDone) prompt = {title:phoneLayout.matches ? t('v12.tapClock') : t('v11.clockPrompt'),anchor:() => this.nativeBar.querySelector('[data-face=calendar]'),glyph:icon('calendar')};
    this.root.toggleAttribute('data-low-hint',Boolean(prompt) && !this.finderReached);
    this.callout.setPrompt(prompt);
  }
  renderWindows() {
    const shown = {
      hero:sceneSeeds.hero,
      taskbar:['studio','library','notes'],switcher:['studio','files','terminal'],zones:['files','notes'],themes:['studio','library']
    }[this.name] || [];
    for (const window of this.windows) {
      const visible = (shown.includes(window.id) || window.id === this.front || window.id === this.peekId)
        && !window.closed && !window.minimized && !this.desktopOnly
        && !(this.name === 'hero' && this.small && ['notes','terminal'].includes(window.id) && window.id !== this.front && !window.restored);
      let node = this.windowNodes.get(window.id);
      if (visible && !node) {
        node = this.makeWindow(window);
        this.windowNodes.set(window.id,node);
        this.layer.append(node);
      }
      if (!node) continue;
      if (node.dataset.language !== language) {
        node.innerHTML = this.sampleMarkup(window,false);
        node.dataset.language = language;
      }
      node.hidden = !visible;
      if (visible) this.placeWindow(window,node);
    }
    this.updateHint();
  }
  refreshAppIndicators() {
    for (const button of this.nativeBar.querySelectorAll('.bar-app')) {
      const id = button.dataset.app;
      button.toggleAttribute('data-running',this.running.has(id));
      button.toggleAttribute('data-no-windows',this.running.has(id) && !this.windows.some(w => w.app === id && !w.closed));
      button.toggleAttribute('data-active',this.windows.some(w => w.app === id && w.id === this.front && !w.closed && !w.minimized));
    }
  }
  raiseWindows(windows) {
    const behind = this.windows.filter(w => !windows.includes(w)).sort((a,b) => a.z-b.z);
    [...behind,...windows].forEach((w,i) => w.z = 10+i);
  }
  bring(window) {
    if (!window || window.closed) return;
    this.raiseWindows([window]);
    window.minimized = false;
    window.restored = true;
    this.front = window.id;
    this.desktopOnly = false;
    this.closePreview();
    this.renderWindows();
    this.refreshAppIndicators();
  }
  visibleWindow(window) {
    const node = this.windowNodes.get(window.id);
    return !window.minimized && !window.closed && node && !node.hidden;
  }
  focusWindowFallback(app) {
    const icon = this.nativeBar.querySelector(`.bar-app[data-app="${app}"]:not([hidden])`);
    const next = this.windowNodes.get(this.front)?.querySelector('.sample-title');
    (icon || next || this.root).focus({preventScroll:true});
  }
  nextWindow() {
    this.front = this.windows.filter(w => this.visibleWindow(w)).sort((a,b)=>b.z-a.z)[0]?.id;
  }
  minimizeGhost(window) {
    const node = this.windowNodes.get(window.id);
    const icon = this.nativeBar.querySelector(`.bar-app[data-app="${window.app}"]:not([hidden])`);
    if (reduce.matches || !node || !icon || node.hidden) return;
    const from = node.getBoundingClientRect(), to = icon.getBoundingClientRect(), root = this.root.getBoundingClientRect();
    const ghost = this.makeWindow(window,true);
    ghost.classList.add('window-ghost');
    Object.assign(ghost.style,{left:from.left-root.left+'px',top:from.top-root.top+'px',width:from.width+'px',height:from.height+'px'});
    this.root.append(ghost);
    ghost.animate([{transform:'none',opacity:.94},{transform:`translate(${to.x+to.width/2-from.x-from.width/2}px,${to.y+to.height/2-from.y-from.height/2}px) scale(.08,.12)`,opacity:0}],
      {duration:400,easing:'cubic-bezier(.55,.02,.41,1)'}).finished.then(()=>ghost.remove(),()=>ghost.remove());
  }
  changeWindow(window,action,focus = false) {
    if (!window || window.closed || window.minimized) return;
    if (action === 'maximize') {
      window.zoomed = !window.zoomed;
      if (window.zoomed && !window.freeFrame && !window.snapFrame) {
        window.zoomed = false;
        window.freeFrame = this.windowFrame(window);
        window.zoomed = true;
      }
      this.bring(window);
      return;
    }
    if (action === 'minimize') { this.minimizeGhost(window); window.minimized = true; }
    else window.closed = true;
    if (this.front === window.id) this.nextWindow();
    this.renderWindows();
    this.refreshAppIndicators();
    if (focus) this.focusWindowFallback(window.app);
    this.announceFront();
  }
  announceFront() {
    const next = this.windows.find(w=>w.id===this.front);
    announce(next ? fill(t('v10.inFront'),{window:this.windowTitle(next)}) : t('v10.desktopVisible'));
  }
  toggleDesktop() {
    const active = this.windows.filter(w=>this.visibleWindow(w));
    if (active.length) {
      this.desktopSnapshot ??= {windows:new Set(),front:this.front};
      for (const window of active) {
        this.desktopSnapshot.windows.add(window.id);
        this.minimizeGhost(window);
        window.minimized = true;
      }
      this.front = undefined;
    } else if (this.desktopSnapshot) {
      for (const window of this.windows) if (this.desktopSnapshot.windows.has(window.id) && !window.closed) window.minimized = false;
      this.front = this.windows.find(w=>w.id===this.desktopSnapshot.front && !w.closed)?.id
        || this.windows.filter(w=>!w.closed && !w.minimized).sort((a,b)=>b.z-a.z)[0]?.id;
      this.desktopSnapshot = null;
    }
    this.closePanel(); this.closePreview(); this.renderWindows(); this.refreshAppIndicators();
    this.root.focus({preventScroll:true});
  }
  launchWindow(id) {
    const window = this.windows.find(w=>w.app===id);
    if (!window || this.launches?.has(id)) return;
    const open = () => {
      this.launches?.delete(id);
      this.running.add(id);
      window.closed = false;
      this.bring(window);
      this.announceFront();
    };
    if (this.running.has(id) || reduce.matches) { open(); return; }
    this.launches ??= new Map();
    const icon = this.nativeBar.querySelector(`.bar-app[data-app="${id}"]`);
    if (icon && !icon.hidden) {
      const ghost = document.createElement('span');
      ghost.className = 'launch-ghost';
      ghost.innerHTML = appImage(id);
      icon.append(ghost);
      ghost.animate([{transform:'scale(1)',opacity:.55},{transform:'scale(2.6)',opacity:0}],{duration:450}).finished.then(()=>ghost.remove(),()=>ghost.remove());
      icon.setAttribute('data-launching','');
    }
    this.launches.set(id,setTimeout(()=>{ icon?.removeAttribute('data-launching'); open(); },600));
  }
  barApp(id,touch = false) {
    const windows = this.windows.filter(window => window.app === id && !window.closed);
    // The preview hides before the click acts on the app (BarModule.swift:615–622).
    this.closePreview();
    if (this.name === 'hero') {
      if (!windows.length || !this.running.has(id)) { this.launchWindow(id); return; }
      const visible = windows.filter(w=>this.visibleWindow(w)).sort((a,b)=>b.z-a.z);
      if (visible.some(w=>w.id===this.front)) {
        if (visible.length === 1) this.changeWindow(visible[0],'minimize');
        else { this.raiseWindows(visible.reverse()); this.renderWindows(); }
        return;
      }
      this.bring(visible[0] || windows.find(w=>!w.minimized) || windows[0]);
      this.announceFront();
      return;
    }
    const visible = windows.filter(window => !window.minimized);
    if (visible.length === 1 && this.front === visible[0].id) {
      this.changeWindow(visible[0],'minimize');
      return;
    }
    this.bring(visible.sort((a,b)=>b.z-a.z)[0] || windows[0]);
  }
  thumbnail(window,width,heightRatio) {
    const container = document.createElement('div');
    container.className = 'window-thumb';
    container.setAttribute('aria-hidden','true');
    if (window.minimized) container.dataset.minimized = '';
    container.style.setProperty('--thumb-scale',Math.min(width/480,width*heightRatio/298));
    container.style.setProperty('--thumb-height',width*heightRatio+'px');
    container.append(this.makeWindow(window,true));
    return container;
  }
  positionPanel(panel,trigger,width,scale = 1) {
    const display = this.root.getBoundingClientRect();
    const target = trigger?.getBoundingClientRect();
    const mid = target ? target.left + target.width/2 - display.left : display.width/2;
    const inset=8;
    // The hero clamps its panels to the screen below the copy band, not to the full stage.
    const field = this.name === 'hero' ? this.regionBox() : {left:0,width:display.width};
    panel.style.left = Math.max(field.left+inset,Math.min(field.left+field.width - width*scale - inset,mid-width*scale/2)) + 'px';
  }
  preview(id) {
    const anchor = this.nativeBar.querySelector(`[data-app="${id}"]`);
    if (!anchor) return;
    clearTimeout(this.previewClose);
    this.closeMenu();
    this.closePanel();
    this.previewApp = id;
    const list = this.windows.filter(window => window.app === id && !window.closed).slice(0,6);
    const panel = this.previewPanel;
    // Preview.swift:244–245 on the depicted display, thumbnail × s; the 28 px header stays 1:1.
    const n = Math.max(1,list.length), scale = this.depictScale();
    let width = Math.min(this.previewWidth ?? uiSizes.previewWidth,Math.max(1,(uiSizes.displayW - 16) / n - 16)) * scale;
    const scrollable = this.name === 'themes' && phoneLayout.matches;
    if (this.small && !scrollable) width = Math.min(width,(this.root.clientWidth - 16) / n - 16);
    panel.style.setProperty('--thumb-width',width + 'px');
    panel.innerHTML = list.length ? list.map(window => `<div class="peek-card" data-peek="${window.id}" role="group" tabindex="0" aria-label="${this.windowTitle(window)}">
      <div class="peek-title">${appImage(window.app)}<span class="grow ellipsis">${this.windowTitle(window)}</span>
      <button class="peek-close" type="button" data-action="close-window" data-value="${window.id}" aria-label="${a('closeWindow')}">${icon('close')}</button></div></div>`).join('') :
      `<div class="peek-empty">${appImage(id)} ${esc(appName(id))}</div>`;
    list.forEach((window,index) => panel.children[index].append(this.thumbnail(window,width,.62)));
    panel.hidden = false;
    if (this.name === 'taskbar' && id === 'browser') this.outcome();
    this.updateHint();
    this.positionPanel(panel,anchor,list.length && !scrollable ? (width+16)*list.length : panel.offsetWidth);
  }
  windowTitle(window,raw = false) {
    const keys = {studio:'v12.content.safari1.title',library:'v12.content.safari2.title',console:'v12.content.terminal.title',previewDoc:'v12.content.preview.title'};
    const text = window.title === 'documents' ? t('documents') : keys[window.title] ? t(keys[window.title]) : t('v9.window.' + window.title);
    return raw ? text : esc(text);
  }
  closePreview() {
    const was = !this.previewPanel.hidden;
    this.previewApp = '';
    this.previewPanel.hidden = true;
    clearTimeout(this.previewOpen);
    clearTimeout(this.previewClose);
    clearTimeout(this.peekTimer);
    this.peek('');
    if (was) this.updateHint();
  }
  peek(id) {
    if (this.peekId === id) return;
    this.peekId = id;
    if (id && !this.root.querySelector(`.desktop-windows [data-window="${id}"]`)) this.renderWindows();
    this.root.querySelectorAll('.desktop-windows [data-window]').forEach(element => {
      const window = this.windows.find(window => window.id === element.dataset.window);
      element.style.zIndex = String(id === window.id ? 27 : window.id === this.front ? 26 : window.z);
    });
  }
  schedulePreview(id) {
    clearTimeout(this.previewOpen);
    if (!this.nativeMenu.hidden) return; // An open context menu wins over hover previews.
    // The Setup stage follows its own Preview delay slider (0–600 ms, Config previewDelay).
    if (this.previewDelay !== undefined) { this.previewOpen = setTimeout(() => this.preview(id),this.previewDelay); return; }
    this.previewOpen = setTimeout(() => this.preview(id),uiTiming.previewOpen);
  }
  delayPeek(id) {
    clearTimeout(this.peekTimer);
    this.peekTimer = setTimeout(() => this.peek(id),id ? uiTiming.peek : uiTiming.peekRestore);
  }
  closeWindow(id,wholeApp = false) {
    const target = this.windows.find(window => window.id === id);
    for (const window of this.windows) if (window === target || wholeApp && window.app === target?.app) window.closed = true;
    if (wholeApp && target) this.running.delete(target.app);
    if (target?.id === this.front) this.front = this.windows.find(window => !window.closed && !window.minimized)?.id;
    this.renderWindows();
    this.renderBar();
    this.closePreview();
  }
  openPanel(id,anchor = id,options = {}) {
    this.closePreview();
    this.closeSwitcher();
    this.closeMenu();
    if (this.hint && !this.clockDone && !this.root.hasAttribute('data-touring')) { this.clockDone = true; this.updateHint(); }
    this.panelId = id;
    this.anchor = anchor;
    this.fromMore = Boolean(options.fromMore);
    this.renderPanel();
    if (options.focus) {
      (this.flyout.querySelector('input[type=range]') || this.flyout.querySelector('button') || this.flyout).focus({preventScroll:true});
    }
  }
  renderPanel() {
    const id = this.panelId;
    if (!id) return;
    const panel = this.flyout;
    const oldScroll = this.renderedId === id ? (panel.querySelector('.neon-projects') || panel).scrollTop : 0;
    this.renderedId = id;
    if (id === 'calendar' || id === 'join') {
      this.nextAgendaUpdate = Date.now() + uiTiming.agendaRefresh;
      this.agendaMarkup = calendarAgenda(this,new Date(Date.now()));
    }
    const content = id === 'more' ? this.morePanel() : (widgetPanels[id] || smallPanel)(this,id);
    if (content === undefined) return;
    const width = id === 'more' ? this.moreWidth() : id === 'system-details' ? 420 : widgetById[id][2];
    const available = this.root.clientWidth - 16;
    const wantedScale = Math.min(1,available / width);
    const zoom = wantedScale;
    panel.dataset.panel = id;
    panel.innerHTML = (this.fromMore ? `<button type="button" class="native-back" data-action="back-more">${icon('chevron')} ${a('more')}</button>` : '') + content;
    panel.style.width = width + 'px';
    panel.style.maxHeight = Math.min(id.startsWith('system') ? 640 : Infinity,Math.max(300,this.root.clientHeight - (id === 'claude-codex' ? 40 : 90)),(this.root.clientHeight - 62) / zoom) + 'px';
    // Hero: the flyout fits between the bar and the screen top, so it never reaches the CTAs; taller content scrolls.
    if (this.name === 'hero' && !this.small) panel.style.maxHeight = Math.min(parseFloat(panel.style.maxHeight),this.region().height - 6) / zoom + 'px';
    panel.style.transform = `scale(${zoom})`;
    panel.hidden = false;
    let fit = zoom;
    if (id === 'neon' && this.name === 'widgets') {
      panel.style.maxHeight = (this.root.clientHeight - 62) / zoom + 'px';
    } else if (this.name === 'widgets') {
      // Shrink tall panels to 0.8 before scrolling, while respecting the available width.
      panel.style.maxHeight = 'none';
      const natural = panel.scrollHeight, room = this.root.clientHeight - 62;
      fit = Math.min(zoom,Math.max(.8,room / natural));
      panel.style.maxHeight = natural * fit > room ? room / fit + 'px' : 'none';
      panel.style.transform = `scale(${fit})`;
    }
    (panel.querySelector('.neon-projects') || panel).scrollTop = oldScroll;
    this.positionPanel(panel,this.nativeBar.querySelector(`[data-face="${this.anchor}"]`),width,fit);
    this.scheduleWeatherRefresh();
    this.updateClock();
    this.updateHint();
  }
  scheduleWeatherRefresh() {
    clearTimeout(this.weatherRefreshTimer);
    if (this.panelId !== 'weather') return;
    this.weatherRefreshTimer = setTimeout(() => {
      const panel = this.flyout;
      const scroll = panel.scrollTop;
      const {hourly,daily} = weatherForecastRows(this.sample.weatherUnit);
      panel.querySelector('.weather-hours').innerHTML = hourly;
      panel.querySelector('.weather-forecast tbody').innerHTML = daily;
      panel.scrollTop = scroll;
      this.scheduleWeatherRefresh();
    },weatherHourMs - Date.now() % weatherHourMs);
  }
  moreWidth() { return (this.placement()?.columns ?? 6)*42+36; }
  morePanel() {
    const items = this.availableMore();
    return head('more') + (items.length ? `<div class="more-grid" style="--more-cols:${this.placement()?.columns ?? 6}">${items.map((item,index) => this.face(item,true,index)).join('')}</div>` :
      `<small class="subtle">${a('moreEmpty')}</small>`) + divider + row('sliders',a('chooseTray'),'','tray-navigation');
  }
  closePanel() {
    const was = Boolean(this.panelId);
    clearTimeout(this.weatherRefreshTimer);
    this.panelId = '';
    this.flyout.hidden = true;
    this.fromMore = false;
    if (was) this.updateHint();
  }
  rove(node) {
    this.flyout.querySelectorAll('.more-grid .tray-face').forEach(button => { button.tabIndex = button === node ? 0 : -1; });
  }
  pickFace(face,keyboard) {
    const id = face.dataset.face;
    const fromMore = Boolean(face.closest('.more-grid'));
    if (id === 'join') {
      // The capsule leaves the bar, so the callout keeps pointing at where it was.
      const rect = face.getBoundingClientRect();
      const spot = {isConnected:true,getClientRects:() => [rect],getBoundingClientRect:() => rect,querySelector:() => null};
      this.hiddenMeeting = +this.meeting;
      this.refreshJoin(true);
      this.closePanel();
      this.explain({title:t('v11.joinTitle'),body:t('v11.joinBody'),anchor:spot,glyph:icon('video')});
      return;
    }
    if (this.panelId === id && !fromMore) this.closePanel();
    else this.openPanel(id,fromMore ? 'more' : id,{fromMore,focus:keyboard});
    if (this.name === 'widgets' && widgetById[id]) updateWidget(id);
  }
  itemMenu(id,target,event,inMore) {
    const placement = inMore ? 'bar' : 'more';
    this.showMenu(event,target,[
      [inMore ? 'moveBar' : 'moveMore',() => this.placeFace(id,placement)],
      ['hide',() => this.placeFace(id,'hidden')],
      null,
      ['traySettings',openTrayPlacement]
    ]);
  }
  placeFace(id,location) {
    if (this.name === 'tray' && id === 'downloads' && location === 'bar') queueMicrotask(() => this.outcome());
    const placement=this.placement();
    if (placement) {
      placeWidget(placement,id,location);
      if (this.privatePlacement) {this.renderBar();if(this.panelId)this.renderPanel();}
      else publishPlacement();
      return;
    }
    this.moreOrder = this.moreOrder.filter(item => item !== id);
    this.added = this.added.filter(item => item !== id);
    this.movedToMore = (this.movedToMore || []).filter(item => item !== id);
    if (location === 'bar') this.added.push(id);
    else if (location === 'more') { this.moreOrder.push(id); this.movedToMore.push(id); }
    else this.hiddenFaces.push(id);
    this.renderBar();
    if (this.panelId === 'more' && !this.availableMore().length) this.closePanel();
    else if (this.panelId) this.renderPanel();
  }
  showMenu(event,anchor,entries,{child = false} = {}) {
    clearTimeout(this.previewOpen);
    if (!this.previewPanel.hidden) this.closePreview();
    this.closeMenu();
    const menu = this.nativeMenu;
    this.menuTarget = anchor;
    anchor?.setAttribute('data-menu-open','');
    menu.innerHTML = entries.map((entry,index) => !entry ? divider : entry.header ? `<div class="menu-header" role="presentation">${esc(entry.header)}</div>` :
      `<button type="button" role="menuitem" data-menu-index="${index}">${entry[3] ? icon('check') : ''}${entry[2] ? esc(entry[0]) : a(entry[0])}</button>`).join('');
    this.menuActions = entries;
    menu.hidden = false;
    const bounds = this.root.getBoundingClientRect();
    const target = anchor?.getBoundingClientRect();
    const x = event?.clientX || target?.left || bounds.left + bounds.width/2;
    const y = event?.clientY || target?.top || bounds.top + bounds.height - 48;
    menu.style.left = Math.max(8,Math.min(bounds.width-menu.offsetWidth-8,x-bounds.left+(child ? 30 : 0))) + 'px';
    menu.style.top = Math.max(8,Math.min(bounds.height-menu.offsetHeight-8,y-bounds.top-menu.offsetHeight)) + 'px';
    if (event?.type === 'keydown') menu.querySelector('button')?.focus({preventScroll:true});
  }
  closeMenu(restore = false) {
    this.nativeMenu.hidden = true;
    if (restore) this.menuTarget?.focus({preventScroll:true});
    this.menuTarget?.removeAttribute('data-menu-open');
    this.menuTarget = null;
  }
  // v12 (brief §10): the app menu with Recent items, profiles, Pin/Unpin and Close all windows (BarModule.swift:833–870).
  appMenu(appButton,event) {
    const id = appButton.dataset.app;
    const windows = this.windows.filter(w => w.app === id && !w.closed);
    const recent = name => [name,() => this.openRecent(appButton,name),true];
    const entries = [];
    if (id === 'files') entries.push({header:app('recentHeader')},...['recent1','recent2','recent3'].map(key => recent(t('v12.content.' + key))),null);
    if (id === 'terminal') entries.push(['newWindowProfile',() => this.showMenu(event,appButton,['Basic','Homebrew','Pro'].map(recent),{child:true})],null);
    entries.push([this.pinned.has(id) ? 'unpin' : 'pin',() => {
      if (this.pinned.has(id)) this.pinned.delete(id); else this.pinned.add(id);
      this.renderBar();
    }]);
    if (id !== 'files') entries.push(['showInFinder',() => this.explain({title:fill(t('v11.opensTitle'),{app:'Finder'}),body:fill(t('v11.opensBody'),{app:'Finder'}),anchor:appButton})]);
    if (windows.length && this.running.has(id)) entries.push(null,['closeAllWindows',() => {
      for (const window of windows) window.closed = true;
      if (windows.some(w => w.id === this.front)) this.nextWindow();
      this.renderWindows(); this.renderBar(); this.announceFront();
    }]);
    this.showMenu(event,appButton,entries);
  }
  openRecent(appButton,name) {
    this.explain({title:fill(t('v11.opensTitle'),{app:name}),body:fill(t('v11.opensBody'),{app:name}),anchor:appButton});
    if (reduce.matches || !appButton.isConnected) return;
    const ghost = document.createElement('span');
    ghost.className = 'launch-ghost';
    ghost.innerHTML = appImage(appButton.dataset.app);
    appButton.append(ghost);
    ghost.animate([{transform:'scale(1)',opacity:.55},{transform:'scale(2.6)',opacity:0}],{duration:450}).finished.then(() => ghost.remove(),() => ghost.remove());
  }
  barMenu(event,target) {
    this.showMenu(event,target,[
      // v12: the demo never hides its bar. The item stays unchecked and explains what it does (BarSettings.swift:197).
      ['autoHide',() => this.explain({title:t('v12.autoHideTitle'),body:t('v12.autoHideBody'),anchor:pointAnchor(event,target),glyph:icon('display')}),false,false],
      ['theme',() => this.showMenu(event,target,themes.map(id => [t('theme-' + id),() => applyTheme(id),true,theme === id]),{child:true})],
      ['transparency',() => this.showMenu(event,target,['transNone','transLight','transMedium','transHigh','transVeryHigh'].map((key,i) => [key,() => setTransparency([0,18,38,58,78][i]),false,transparency === [0,18,38,58,78][i]]),{child:true})],
      null,['settings',() => this.action('external','settings')],['reportProblem',() => this.action('external','reportProblem')]
    ]);
  }
  autoHide(enabled) {
    this.nativeBar.toggleAttribute('data-autohide',enabled);
    this.nativeBar.toggleAttribute('data-bar-hidden',enabled);
    this.barEdge.hidden = !enabled;
    this.edgeInside = 0; this.edgeEngaged = false; this.edgeRevealed = false;
    if (enabled) { this.closePanel(); this.closePreview(); }
  }
  revealBar() {
    this.nativeBar.removeAttribute('data-bar-hidden');
    this.edgeRevealed = true; this.edgeInside = 0; this.edgeEngaged = false;
  }
  openSwitcher(shortcut = false,reverse = false) {
    const items = this.switchWindows();
    if (!items.length) return;
    this.closePreview();
    this.closePanel();
    this.closeMenu();
    this.switchState = {ids:items.map(item=>item.id),shortcut,query:null,index:reverse ? items.length - 1 : items.length > 1 ? 1 : 0};
    this.renderSwitcher();
    if (this.name==='switcher') document.querySelector('[data-keycap=option]')?.setAttribute('aria-pressed','true');
  }
  switchWindows(query = '') {
    const needle = query.trim().toLocaleLowerCase(language);
    const candidates = this.switchState ? this.switchState.ids.map(id => this.windows.find(window => window.id === id)).filter(Boolean) :
      [...this.windows].sort((a,b) => (b.id === this.front) - (a.id === this.front) || Number(a.minimized) - Number(b.minimized) || b.z - a.z);
    return candidates.filter(window => !window.closed && (!needle ||
      (this.windowTitle(window) + ' ' + appName(window.app)).toLocaleLowerCase(language).includes(needle)))
      .slice(0,20);
  }
  renderSwitcher(cap = Infinity) {
    const state = this.switchState;
    if (!state) return;
    const items = this.switchWindows(state.query || '');
    const n = Math.max(1,items.length);
    // In the hero the switcher is centred on the window region, never over the copy column.
    const field = this.name === 'hero' ? this.regionBox() : {left:0,top:0,width:this.root.clientWidth,height:this.root.clientHeight};
    // While the keycap HUD shows, the switcher centres in the screen above it (brief-v11 §5).
    if (this.name === 'hero' && this.hudBand) field.height = Math.max(160,field.height - this.hudBand);
    // The Option + Tab chapter keeps its keycaps in the stage: the switcher centres above them.
    if (this.name === 'switcher') {
      const keys = this.root.parentElement.querySelector('.switch-keys');
      field.height = Math.max(160,field.height - 48 - (keys ? keys.offsetHeight + 20 + 16 : 0));
    }
    // Switcher.swift:68–80 on the depicted display, card and thumbnail × s. On a phone the depicted screen is
    // narrower than 1512 (its width ÷ s), and the app's own layout then picks fewer columns.
    const scale = this.depictScale();
    const layout = switcherLayout(n,Math.min(uiSizes.displayW,field.width / scale));
    const cols = layout.cols;
    let width = layout.width * scale;
    // Never wider than the scene allows (8 px inset on each side).
    width = Math.max(60,Math.min(width,cap,(field.width - 16 - (cols - 1) * 8) / cols - 16));
    const panel = this.switcher;
    if (this.name === 'hero') Object.assign(panel.style,{left:field.left+field.width/2+'px',top:field.top+field.height/2+'px'});
    else if (this.name === 'switcher') panel.style.top = field.height / 2 + 'px';
    panel.style.setProperty('--columns',cols);
    panel.style.setProperty('--thumb-width',width + 'px');
    panel.innerHTML = `<div class="switch-grid" role="listbox" aria-label="${esc(t('switcherTitle'))}">${items.map((item,i) =>
      `<button type="button" class="switch-card" role="option" tabindex="-1" aria-selected="${state.index === i}" data-action="switch" data-value="${item.id}">
        <span class="switch-title">${appImage(item.app)}<span class="ellipsis">${this.windowTitle(item)}</span></span></button>`).join('')}</div>
      <div class="switch-footer"${this.root.hasAttribute('data-touring') ? '' : ' aria-live="polite"'}>${state.query === null ? a('switchHint') :
        `${icon('search')}<strong>${state.query ? esc(state.query) : a('typeSearch')}</strong>${items.length ? '' : ' · ' + a('noMatches')}`}</div>`;
    items.forEach((window,i) => panel.firstElementChild.children[i].append(this.thumbnail(window,width,.625)));
    panel.hidden = false;
    // Like SwitcherLayout's byH: on a short screen the cards shrink until the grid fits above the bar (and the keycaps).
    const avail = field.height - 16, rows = Math.ceil(n / cols);
    if (cap === Infinity && panel.offsetHeight > avail) this.renderSwitcher(Math.max(60,width - (panel.offsetHeight - avail) / (rows * .625)));
  }
  query(value,focus = false) {
    if (!this.switchState) this.openSwitcher();
    if (!this.switchState) return;
    this.switchState.query = value;
    this.switchState.index = 0;
    this.switchInput.value = value || '';
    this.switchInput.hidden = value === null;
    this.renderSwitcher();
    if (focus) this.switchInput.focus({preventScroll:true});
  }
  closeSwitcher() {
    if (this.name==='switcher') document.querySelector('[data-keycap=option]')?.setAttribute('aria-pressed','false');
    this.switchState = null;
    this.switcher.hidden = true;
    this.switchInput.hidden = true;
  }
  commitSwitcher(id) {
    if (!this.switchState) return;
    const active = id ? this.windows.find(window => window.id === id) : this.switchWindows(this.switchState.query || '')[this.switchState.index];
    if (active) this.bring(active);
    if (this.name === 'switcher') this.outcome();
    this.closeSwitcher();
    if (document.activeElement === this.switchInput) this.root.focus({preventScroll:true});
  }
  switchKey(event) {
    const state = this.switchState;
    const key = event.key;
    const physical = event.altKey && /^Key[A-Z]$/.test(event.code) ? event.code.slice(3).toLowerCase() :
      event.altKey && /^Digit[0-9]$/.test(event.code) ? event.code.slice(5) : key;
    const items = this.switchWindows(state.query || '');
    if (key === 'Escape') {
      if (state.query !== null) { this.query(null); this.root.focus({preventScroll:true}); }
      else this.closeSwitcher();
    } else if (key === 'Enter') this.commitSwitcher();
    else if (key === 'Tab' || ['ArrowLeft','ArrowRight','ArrowUp','ArrowDown'].includes(key)) {
      if (items.length) {
        const delta = (key === 'Tab' && event.shiftKey || key === 'ArrowLeft' || key === 'ArrowUp') ? -1 : 1;
        state.index = (state.index + delta + items.length) % items.length;
        this.renderSwitcher();
      }
    } else if (state.query === null && (key === '/' || event.code === 'Slash')) this.query('',true);
    else if (state.query !== null && (key === 'Backspace' || event.altKey && /^[\p{L}\p{N} ]$/u.test(physical))) {
      const query = key === 'Backspace' ? state.query.slice(0,-1) : state.query + physical;
      this.query(query || null,Boolean(query));
      if (!query) this.root.focus({preventScroll:true});
    }
    else if (state.query === null && ['w','q','m'].includes(physical.toLowerCase())) {
      const item = items[state.index];
      if (item && physical.toLowerCase() === 'm') { item.minimized = !item.minimized; this.renderWindows(); this.renderBar(); }
      else if (item) this.closeWindow(item.id,physical.toLowerCase() === 'q');
      const count = this.switchWindows().length;
      if (!count) this.closeSwitcher();
      else { state.index = Math.min(state.index,count - 1); this.renderSwitcher(); }
    } else if (state.query === null && /^[\p{L}\p{N} ]$/u.test(physical) && !event.metaKey && !event.ctrlKey) this.query(physical,true);
    else return false;
    event.preventDefault();
    return true;
  }
  showZones(index = this.zoneLayout, target = null) {
    const changed = index !== this.zoneLayout;
    if (changed) { this.zonePoint = null; this.zoneSpan = null; this.spanOrigin = null; }
    this.zoneLayout = index;
    this.zoneTarget = target;
    this.zoneOverlay.hidden = false;
    this.zonePicker.hidden = false;
    this.centerOnRegion();
    // The drop target matters now: a prompt steps aside while the overlay is up.
    if (this.callout?.prompt && !this.callout.message) this.callout.node.style.visibility = 'hidden';
    this.paintZones(changed);
    if (!this.zonePicker.hasAttribute('data-expanded')) this.collapsePicker();
  }
  zoneDomain() {
    if (this.name === 'hero') return this.region();
    const box = this.root.getBoundingClientRect();
    return {left:box.left,top:box.top,width:box.width,height:box.height-48};
  }
  zoneFrame([x,y,w,h]) {
    const {width,height} = this.zoneDomain();
    const inset = (edge,boundary) => Math.abs(edge-boundary) < .5 ? 8 : 4;
    const left = inset(x*width,0), right = inset((x+w)*width,width);
    const top = inset(y*height,0), bottom = inset((y+h)*height,height);
    const horizontal = Math.min(1,Math.max(0,w*width-40)/(left+right));
    const vertical = Math.min(1,Math.max(0,h*height-40)/(top+bottom));
    return {left:x*width+left*horizontal,top:y*height+top*vertical,
      width:w*width-(left+right)*horizontal,height:h*height-(top+bottom)*vertical};
  }
  zoneRects() {
    return layouts[this.zoneLayout][1].map(rect => this.zoneFrame(rect));
  }
  paintZones(changed = false) {
    if (changed && this.zoneOverlay.children.length && !reduce.matches) {
      const old = this.zoneOverlay.cloneNode(true);
      old.classList.add('zone-retiring');
      this.zoneOverlay.before(old);
      old.animate([{opacity:1},{opacity:0}],{duration:uiTiming.zoneSwap}).onfinish = () => old.remove();
    }
    if (changed || !this.zoneOverlay.querySelector('.zone-cell')) {
      this.zoneOverlay.innerHTML = this.zoneRects().map(() => '<div class="zone-cell"></div>').join('') + '<div class="zone-mark" hidden></div>';
      if (changed) {
        this.zoneOverlay.setAttribute('data-swap','');
        setTimeout(() => this.zoneOverlay.removeAttribute('data-swap'),uiTiming.zoneSwap);
      }
    }
    const rects = this.zoneRects();
    const place = (element,rect) => Object.assign(element.style,{
      left:rect.left+1.5+'px',top:rect.top+1.5+'px',width:rect.width-3+'px',height:rect.height-3+'px'
    });
    this.zoneOverlay.querySelectorAll('.zone-cell').forEach((element,i) => {
      place(element,rects[i]);
      element.toggleAttribute('data-span',this.zoneSpan?.includes(i) || false);
    });
    this.zoneOverlay.toggleAttribute('data-choosing',Boolean(this.zoneChoosing));
    this.zoneOverlay.querySelectorAll('.zone-cell').forEach((cell,i)=>{
      if (this.zoneChoosing) {
        cell.dataset.zoneTarget=i;
        cell.setAttribute('role','button');
        cell.setAttribute('aria-label',fill(t('v10.zoneNumber'),{index:i+1}));
      } else {
        delete cell.dataset.zoneTarget;
        cell.removeAttribute('role');cell.removeAttribute('aria-label');
      }
    });
    const mark = this.zoneOverlay.querySelector('.zone-mark');
    mark.hidden = this.zoneTarget === null;
    if (!mark.hidden) place(mark,this.spanRect() || rects[this.zoneTarget]);
  }
  spanRect() {
    return this.zoneSpan ? this.zoneFrame(this.zoneBounds) : null;
  }
  expandPicker() {
    if (this.zonePicker.hasAttribute('data-expanded')) return;
    const width = this.root.clientWidth - 48;
    const maxTiles = Math.min(layouts.length,Math.max(1,Math.floor((width - 10) / (88 * .6 + 6))));
    const start = Math.max(0,Math.min(layouts.length-maxTiles,this.zoneLayout-Math.floor(maxTiles/2)));
    const scale = Math.min(1,(width - 16 - (maxTiles-1)*6)/(maxTiles*88));
    this.zonePicker.style.setProperty('--tile-width',88*scale + 'px');
    this.zonePicker.style.setProperty('--tile-height',74*scale + 'px');
    this.zonePicker.style.setProperty('--picture-height',50*scale + 'px');
    this.zonePicker.setAttribute('data-expanded','');
    this.zonePicker.innerHTML = layouts.slice(start,start+maxTiles).map(([key],p) =>
      `<button type="button" class="zone-option" data-action="layout" data-value="${p+start}" aria-current="${p+start === this.zoneLayout}">
        ${layoutIcon(p+start)}<span class="ellipsis">${a('zone.'+key)}</span></button>`).join('');
  }
  collapsePicker() {
    clearTimeout(this.dwell);
    this.zonePicker.removeAttribute('data-expanded');
    this.zonePicker.innerHTML = `<button type="button" class="zone-pill" data-action="expand-layouts">${layoutIcon(this.zoneLayout)}<span class="ellipsis">
      <strong>${a('zone.'+layouts[this.zoneLayout][0])}</strong><span class="subtle">${a('changeLayout')}</span></span>${icon('chevron')}</button>`;
  }
  chooseLayout(index) {
    if (this.zoneLayout === index) return;
    this.showZones(index,null);
    this.zonePicker.querySelectorAll('.zone-option').forEach(button => button.setAttribute('aria-current',String(+button.dataset.value === index)));
    this.zonesToast.textContent = app('zone.'+layouts[index][0]);
    this.zonesToast.hidden = false;
    clearTimeout(this.toastTimer);
    this.toastTimer = setTimeout(() => { this.zonesToast.hidden = true; },uiTiming.zoneToast);
  }
  pickZone(x,y,spanning) {
    this.zonePoint = [x,y];
    const rect = this.zoneDomain();
    const px = (x-rect.left)/rect.width, py = (y-rect.top)/rect.height;
    const zones = layouts[this.zoneLayout][1];
    const next = zones.findIndex(([left,top,w,h]) => px >= left && px < left+w && py >= top && py < top+h);
    const chosen = next < 0 ? null : next;
    const previousSpan = this.zoneSpan?.join();
    this.zoneSpan = null;
    if (!spanning) this.spanOrigin = null;
    else if (chosen !== null) {
      this.spanOrigin ??= chosen;
      if (this.spanOrigin !== chosen) {
        const {bounds,members} = connectedSpan(zones,this.spanOrigin,chosen);
        this.zoneBounds = bounds;
        this.zoneSpan = members;
      }
    }
    if (chosen !== this.zoneTarget || previousSpan !== this.zoneSpan?.join()) {
      this.zoneTarget = chosen;
      this.paintZones();
    }
  }
  snap(window,{immediate = false} = {}) {
    if (!window || this.zoneTarget === null) return this.hideZones();
    const zone = this.zoneSpan ? this.zoneBounds : layouts[this.zoneLayout][1][this.zoneTarget];
    const frame = this.zoneFrame(zone);
    this.hideZones();
    const commit = () => {
      if (this.name === 'hero') { window.snapFrame = zone; window.zoomed = false; }
      else { window.snapFrame = zone; window.frame = {...frame}; }
      this.bring(window);
      if (this.name === 'zones' && window.id === 'files') this.outcome();
    };
    if (immediate || reduce.matches) commit();
    else setTimeout(commit,uiTiming.zoneSnap);
  }
  hideZones() {
    if (this.callout) this.callout.node.style.visibility = '';
    this.zonePoint = null;
    this.zoneOverlay.hidden = true;
    this.zoneChoosing = false;
    this.zonePicker.hidden = true;
    this.zoneOverlay.replaceChildren();
    this.zoneSpan = null;
    this.spanOrigin = null;
    this.zoneTarget = null;
    this.collapsePicker();
  }
  over(event) {
    const enter = selector => {
      const node = event.target.closest(selector);
      return node && !node.contains(event.relatedTarget) ? node : null;
    };
    if (event.pointerType === 'touch' || this.drag || this.guideRunning || this.root.hasAttribute('data-touring')) return;
    const bar = enter('.native-bar,.preview-panel');
    if (bar) { clearTimeout(this.previewClose); clearTimeout(this.hideTimer); }
    if (enter('.native-bar')) this.enteredBarAt = performance.now();
    const icon = enter('.bar-app');
    // v11: every bar with app icons shows window previews on hover, as the app does (BarModule.swift:565–571).
    if (icon) this.schedulePreview(icon.dataset.app);
    const card = enter('.peek-card');
    if (card) {
      const window = this.windows.find(window => window.id === card.dataset.peek);
      if (window && !window.minimized) this.delayPeek(window.id);
    }
    if (enter('.bar-edge') && this.nativeBar.hasAttribute('data-bar-hidden')) {
      if (event.buttons) this.disarmEdge();
      else if (!this.edgeDisarmed) {
        this.edgeEntry = {x:event.clientX,started:null,last:null,down:0,along:0};
        clearTimeout(this.edgeTimer);
        this.edgeTimer = setTimeout(() => this.revealBar(),uiTiming.edgeDwell);
      }
    }
    if (enter('.zone-pill')) this.expandPicker();
    const option = enter('.zone-option');
    if (option) this.startDwell(option);
  }
  startDwell(option) {
    clearTimeout(this.dwell);
    this.zonePicker.querySelectorAll('[data-dwelling]').forEach(item => {
      item.removeAttribute('data-dwelling');
      item.querySelector('.dwell-ring')?.remove();
    });
    option.setAttribute('data-dwelling','');
    if (+option.dataset.value !== this.zoneLayout) {
      option.insertAdjacentHTML('beforeend','<svg class="dwell-ring" viewBox="0 0 18 18" aria-hidden="true"><circle cx="9" cy="9" r="7" fill="none" stroke="currentColor" opacity=".3"/><circle cx="9" cy="9" r="7" fill="none" transform="rotate(-90 9 9)"/></svg>');
      this.dwell = setTimeout(() => this.chooseLayout(+option.dataset.value),uiTiming.zoneDwell);
    }
  }
  out(event) {
    // A finger leaving the Setup preview can be the start of a native scroll.
    if (event.pointerType === 'touch' && this.name === 'themes' && phoneLayout.matches) return;
    if (this.root.hasAttribute('data-touring')) return;
    const leave = selector => {
      const node = event.target.closest(selector);
      return node && !node.contains(event.relatedTarget) ? node : null;
    };
    if (leave('.bar-app')) {
      clearTimeout(this.previewOpen);
      // Leaving the icon starts the 0.3 s close, unless the pointer goes into the preview or onto another app.
      if (this.previewApp && !event.relatedTarget?.closest?.('.preview-panel,.bar-app')) {
        clearTimeout(this.previewClose);
        this.previewClose = setTimeout(() => this.closePreview(),uiTiming.previewClose);
      }
    }
    if (leave('.peek-card')) this.delayPeek('');
    if (leave('.native-bar,.preview-panel') && !event.relatedTarget?.closest?.('.native-bar,.preview-panel')) {
      clearTimeout(this.previewClose);
      this.previewClose = setTimeout(() => this.closePreview(),uiTiming.previewClose);
      if (this.nativeBar.hasAttribute('data-autohide') && !this.panelId) {
        if (this.enteredBarAt) this.edgeInside += performance.now()-this.enteredBarAt;
        this.enteredBarAt = null;
        this.hideTimer = setTimeout(() => this.nativeBar.setAttribute('data-bar-hidden',''),
          !this.edgeRevealed || this.edgeEngaged || this.edgeInside >= uiTiming.engage ? uiTiming.hide : uiTiming.quickHide);
      }
    }
    if (leave('.bar-edge')) { clearTimeout(this.edgeTimer); this.edgeEntry = null; this.edgeDisarmed = false; }
    const option = leave('.zone-option');
    if (option) { clearTimeout(this.dwell); option.removeAttribute('data-dwelling'); option.querySelector('.dwell-ring')?.remove(); }
    if (leave('.zone-picker')) this.collapsePicker();
  }
  disarmEdge() {
    this.edgeDisarmed = true;
    clearTimeout(this.edgeTimer);
    this.edgeEntry = null;
  }
  down(event) {
    // WebKit's click is a MouseEvent without pointerType; remember the gesture's pointer for the click that follows.
    this.lastPointerType = event.pointerType;
    this.lastPointerAt = performance.now();
    // A new gesture: a long-press that suppressed its own click must not swallow this one.
    if (!this.drag) this.suppress = false;
    if (this.root.hasAttribute('data-touring')) return;
    if (event.target.closest('.bar-edge')) this.disarmEdge();
    if (event.button !== 0) return;
    if (event.target.closest('.native-bar')) this.edgeEngaged = true;
    if (this.name === 'hero') {
      const node = event.target.closest('.desktop-windows .sample-window');
      const title = event.target.closest('.sample-title');
      if (node && !event.target.closest('[data-window-action]')) {
        const model = this.windows.find(window => window.id === node.dataset.window);
        this.bring(model);
        if (title) {
          this.drag = {node,model,window:true,hero:true,id:event.pointerId,x:event.clientX,y:event.clientY,initialFrame:this.windowFrame(model)};
          capturePointer(title,event.pointerId);
        }
        return;
      }
    }
    const bar = event.target.closest('.bar-app');
    const face = event.target.closest('.tray-face:not([data-face=calendar],[data-face=more],[data-face=join])');
    const grid = face?.closest('.more-grid');
    const title = this.name === 'zones' ? event.target.closest('.desktop-windows .sample-title') : null;
    if (bar || face || title) this.drag = {
      node:bar || face || title.closest('.sample-window'), bar:Boolean(bar), grid:Boolean(grid), tray:Boolean(face && !grid), window:Boolean(title),
      x:event.clientX,y:event.clientY,id:event.pointerId,button:event.target,startAt:Date.now()
    };
    // v12 touch model (brief §2): long-press an app 450 ms for its preview (the phone's hover); keep holding 600 ms more for its menu.
    if (event.pointerType === 'touch' && bar) {
      clearTimeout(this.menuPress);
      this.longPress = setTimeout(() => {
        this.suppress = true;
        if (this.drag) this.drag.held = true;
        this.preview(bar.dataset.app);
        this.menuPress = setTimeout(() => { this.closePreview(); this.appMenu(bar,null); },600);
      },450);
    }
    if (event.pointerType === 'touch' && face) this.longPress = setTimeout(() => {
      this.suppress = true;
      this.itemMenu(face.dataset.face,face,event,Boolean(grid));
    },500);
  }
  move(event) {
    const drag = this.drag;
    if (event.target.closest('.bar-edge') && this.edgeEntry && !event.buttons) {
      const edge = this.edgeEntry;
      const now = performance.now();
      if (edge.last == null || now-edge.last > uiTiming.edgeGap) { edge.started = now; edge.down = 0; edge.along = 0; }
      edge.last = now;
      edge.down += Math.min(uiTiming.edgeStep,Math.max(0,event.movementY));
      edge.along += Math.abs(event.movementX);
      if (Math.atan2(edge.along,edge.down)*180/Math.PI > uiTiming.edgeAngle) { edge.started = now; edge.down = 0; edge.along = 0; }
      if (now-edge.started >= uiTiming.edgePush && edge.down >= uiTiming.edgeTravel) this.revealBar();
      if (Math.abs(event.clientX-edge.x) > uiTiming.edgeAnchor) { clearTimeout(this.edgeTimer); this.edgeTimer = setTimeout(() => this.revealBar(),uiTiming.edgeDwell); edge.x = event.clientX; }
    }
    if (!drag || event.pointerId !== drag.id) return;
    const dx = event.clientX - drag.x, dy = event.clientY - drag.y;
    if (!drag.started && Math.hypot(dx,dy) >= (drag.grid ? 3 : 5)) {
      clearTimeout(this.longPress);
      clearTimeout(this.menuPress);
      this.closePreview();
      this.closeMenu();
      drag.started = true;
      if (!drag.hero) capturePointer(drag.node,event.pointerId);
      drag.node.setAttribute('data-lift','');
      drag.rect = drag.node.getBoundingClientRect();
      drag.before = drag.node.getBoundingClientRect();
      drag.scale = drag.grid ? drag.rect.width / 42 : 1;
      if (drag.window) {
        drag.model = this.windows.find(window => window.id === drag.node.dataset.window);
        drag.node.style.zIndex = 27;
      }
    }
    if (!drag.started) return;
    if (drag.hero) {
      drag.model.zoomed = false;
      drag.model.snapFrame = null;
      drag.model.freeFrame = this.clampFrame({...drag.initialFrame,left:drag.initialFrame.left+dx,top:drag.initialFrame.top+dy});
      this.placeWindow(drag.model,drag.node);
      if (Math.hypot(dx,dy) >= 24) { this.dragTaught = true; this.updateHint(); }
      if (event.shiftKey || drag.right) {
        if (this.zoneOverlay.hidden) this.showZones(this.zoneLayout,null);
        this.pickZone(event.clientX,event.clientY,event.metaKey);
      } else if (!this.zoneOverlay.hidden) this.hideZones();
      return;
    }
    if (drag.window) {
      drag.node.style.translate = `${dx}px ${dy}px`;
      if ((event.shiftKey || drag.right) && this.zoneOverlay.hidden) this.showZones(this.zoneLayout,null);
      if (!event.shiftKey && !drag.right && !this.zoneOverlay.hidden) this.hideZones();
      if (!this.zoneOverlay.hidden) {
        const hit = document.elementFromPoint(event.clientX,event.clientY);
        if (hit?.closest('.zone-pill')) this.expandPicker();
        const option = hit?.closest('.zone-option');
        if (option && option !== drag.zoneOption) {
          drag.zoneOption?.querySelector('.dwell-ring')?.remove();
          this.startDwell(option);
        }
        if (!option && drag.zoneOption) { clearTimeout(this.dwell); drag.zoneOption.removeAttribute('data-dwelling'); drag.zoneOption.querySelector('.dwell-ring')?.remove(); }
        drag.zoneOption = option;
        if (!hit?.closest('.zone-picker') && this.zonePicker.hasAttribute('data-expanded')) this.collapsePicker();
        if (hit?.closest('.zone-picker[data-expanded]')) { this.zonePoint = null; this.zoneTarget = null; this.zoneSpan = null; this.paintZones(); }
        else this.pickZone(event.clientX,event.clientY,event.metaKey);
      }
      return;
    }
    const group = drag.node.parentElement;
    const peers = [...group.children].filter(node => node !== drag.node && node.matches(drag.grid || drag.tray ? '.tray-face:not([data-face=calendar],[data-face=more],[data-face=join])' : '.bar-app'));
    const target = peers.find(node => {
      const rect = node.getBoundingClientRect();
      return event.clientX >= rect.left && event.clientX <= rect.right && event.clientY >= rect.top && event.clientY <= rect.bottom;
    });
    if (target) {
      const oldRects = peers.map(node => node.getBoundingClientRect());
      const insertAfter = [...group.children].indexOf(target) > [...group.children].indexOf(drag.node);
      target.insertAdjacentElement(insertAfter ? 'afterend' : 'beforebegin',drag.node);
      if (!drag.node.hasPointerCapture(event.pointerId)) capturePointer(drag.node,event.pointerId);
      if (!reduce.matches) peers.forEach((node,index) => {
        const rect = node.getBoundingClientRect();
        node.animate([{transform:`translate(${(oldRects[index].left-rect.left)/drag.scale}px,${(oldRects[index].top-rect.top)/drag.scale}px)`},{transform:'none'}],
          {duration:drag.grid ? uiTiming.moreReflow : uiTiming.barReflow,easing:drag.grid ? 'ease-out' : 'ease-in-out'});
      });
    }
    drag.node.style.translate = 'none';
    const baseline = drag.node.getBoundingClientRect();
    drag.node.style.translate = `${(drag.rect.left+dx-baseline.left)/drag.scale}px ${drag.grid ? (drag.rect.top+dy-baseline.top)/drag.scale : 0}px`;
  }
  up(event,cancel = false) {
    clearTimeout(this.longPress);
    clearTimeout(this.menuPress);
    const drag = this.drag;
    this.drag = null;
    if (!drag?.started) return;
    this.suppress = true;
    setTimeout(() => { this.suppress = false; },0);
    if (drag.window || reduce.matches) drag.node.removeAttribute('data-lift');
    else setTimeout(() => drag.node.removeAttribute('data-lift'),drag.grid ? uiTiming.moreReflow : uiTiming.retire);
    if (drag.hero) {
      if (!cancel && !this.zoneOverlay.hidden && this.zoneTarget !== null) this.snap(drag.model);
      else this.hideZones();
      return;
    }
    if (drag.window) {
      const picker = document.elementFromPoint(event.clientX,event.clientY)?.closest('.zone-picker[data-expanded]');
      if (!cancel && !picker && !this.zoneOverlay.hidden && this.zoneTarget !== null) this.snap(drag.model);
      else {
        this.hideZones();
        const box = this.root.getBoundingClientRect();
        drag.model.snapFrame = null;
        drag.model.frame = {left:Math.max(0,Math.min(box.width-60,drag.rect.left-box.left+event.clientX-drag.x)),
          top:Math.max(0,Math.min(box.height-76,drag.rect.top-box.top+event.clientY-drag.y)),width:drag.rect.width,height:drag.rect.height};
        this.bring(drag.model);
      }
      drag.node.style.translate = '';
      return;
    }
    if (!reduce.matches) drag.node.animate([{translate:drag.node.style.translate},{translate:'none'}],{duration:drag.grid ? uiTiming.moreReflow : uiTiming.settle,easing:'ease-out'});
    drag.node.style.translate = '';
    if (drag.grid || drag.tray) this.saveFaceOrder(drag.node,drag.grid?'more':'bar');
    else {
      this.saveAppOrder();
    }
  }
  saveFaceOrder(node,group) {
    const ids=[...node.parentElement.children].map(button=>button.dataset.face).filter(id=>widgetById[id] && !['calendar','join'].includes(id));
    const placement=this.placement();
    if(placement){placement[group]=[...ids,...placement[group].filter(id=>!ids.includes(id))];if(!this.privatePlacement)persistPlacement();}
    else if(group==='more')this.moreOrder=ids;
    else this.faceOrder=ids;
  }
  saveAppOrder() {
    const visible = [...this.nativeBar.querySelectorAll('.bar-app')].map(button => button.dataset.app);
    this.order = [...visible,...this.order.filter(id => !visible.includes(id))];
  }
  context(event) {
    if (this.drag?.window && this.drag.started) {
      event.preventDefault();
      this.drag.right = !this.drag.right;
      if (this.drag.right) this.showZones(this.zoneLayout,null);
      else this.hideZones();
      return;
    }
    const appButton = event.target.closest('.bar-app');
    if (appButton) {
      event.preventDefault();
      this.appMenu(appButton,event);
      return;
    }
    const join = event.target.closest('[data-face=join]');
    if (join) {
      event.preventDefault();
      this.showMenu(event,join,[['hideMeeting',() => { this.hiddenMeeting = +this.meeting; this.refreshJoin(true); }],null,['calendarSettings',() => this.action('external','calendarSettings')]]);
      return;
    }
    const face = event.target.closest('.tray-face:not([data-face=more],[data-face=calendar],[data-face=join])');
    const bar = event.target.closest('.native-bar');
    if (face) {
      event.preventDefault();
      this.itemMenu(face.dataset.face,face,event,Boolean(face.closest('.more-grid')));
    } else if (bar && !event.target.closest('button')) {
      event.preventDefault();
      this.barMenu(event,bar);
    }
  }
  key(event) {
    if (event.target.closest('.trash-dialog')) return;
    const key = event.key;
    if (this.name === 'taskbar') {
      const icon = event.target.closest('.bar-app');
      if (icon && key === 'ArrowDown' && !event.altKey) { event.preventDefault(); this.preview(icon.dataset.app); this.previewPanel.querySelector('.peek-card')?.focus({preventScroll:true}); return; }
      if (icon && event.altKey && ['ArrowLeft','ArrowRight'].includes(key)) {
        event.preventDefault();
        const peer=key==='ArrowLeft' ? icon.previousElementSibling : icon.nextElementSibling;
        if(peer?.matches('.bar-app')) {
          peer.insertAdjacentElement(key==='ArrowLeft'?'beforebegin':'afterend',icon);
          this.saveAppOrder();
          icon.focus({preventScroll:true});
        }
        return;
      }
    }
    if (this.name === 'zones') {
      if(key==='Escape'&&!this.zoneOverlay.hidden){event.preventDefault();this.hideZones();return;}
      const title=event.target.closest('[data-window=files] .sample-title');
      if(title&&['Enter','ArrowLeft','ArrowRight','ArrowUp','ArrowDown'].includes(key)){
        const model=this.windows.find(w=>w.id==='files');
        event.preventDefault();
        if(this.zoneOverlay.hidden) {this.zoneChoosing=true;this.showZones(this.zoneLayout,0);}
        else if(key==='Enter')this.snap(model);
        else {
          const length=layouts[this.zoneLayout][1].length;
          this.zoneTarget=((this.zoneTarget ?? 0)+(key==='ArrowLeft'||key==='ArrowUp'?-1:1)+length)%length;
          this.paintZones();
        }
        return;
      }
    }
    if (this.panelId === 'tasks' && this.flyout.contains(event.target)) {
      if (event.metaKey && key.toLowerCase() === 'n') { event.preventDefault(); this.action('task-add'); return; }
      if (key === 'Escape' && (this.sample.taskAdding || this.sample.taskEditing !== null)) {
        event.preventDefault(); this.action('task-cancel'); return;
      }
    }
    if (this.drag?.window && this.drag.started && key === 'Shift') this.showZones(this.zoneLayout,null);
    if (key === 'Escape' && !this.nativeMenu.hidden) { this.closeMenu(true); event.preventDefault(); return; }
    if (this.switchState && this.switchKey(event)) return;
    if (event.target.matches('[data-peek]') && ['Enter',' '].includes(key)) {
      event.preventDefault();
      this.bring(this.windows.find(window => window.id === event.target.dataset.peek));
      return;
    }
    const face = event.target.closest('.tray-face');
    const grid = face?.closest('.more-grid');
    if (face && (key === 'ContextMenu' || key === 'F10' && event.shiftKey) && !['more','calendar','join'].includes(face.dataset.face)) {
      this.itemMenu(face.dataset.face,face,event,Boolean(grid));
      event.preventDefault();
      return;
    }
    if (grid && ['ArrowLeft','ArrowRight','ArrowUp','ArrowDown'].includes(key)) {
      const buttons = [...grid.children];
      const index = buttons.indexOf(face);
      const columns = this.placement()?.columns || 6;
      const offset = {ArrowLeft:-1,ArrowRight:1,ArrowUp:-columns,ArrowDown:columns}[key];
      const next = buttons[Math.max(0,Math.min(buttons.length-1,index+offset))];
      if (event.altKey && next !== face) {
        next.insertAdjacentElement(offset < 0 ? 'beforebegin' : 'afterend',face);
        this.saveFaceOrder(face,'more');
        face.focus({preventScroll:true});
      } else next.focus({preventScroll:true});
      event.preventDefault();
      return;
    }
    if (event.target.closest('.native-menu') && ['ArrowUp','ArrowDown'].includes(key)) {
      const items = [...this.nativeMenu.querySelectorAll('button')];
      items[(items.indexOf(event.target) + (key === 'ArrowDown' ? 1 : items.length - 1)) % items.length].focus({preventScroll:true});
      event.preventDefault();
    } else if (key === 'Tab' && event.altKey && ['hero','switcher','taskbar'].includes(this.name)) {
      event.preventDefault();
      this.openSwitcher(true,event.shiftKey);
    } else if (key === 'Escape') {
      if (this.previewApp) { event.preventDefault(); this.closePreview(); }
      else if (this.panelId) {
        event.preventDefault();
        const anchor = this.anchor;
        this.closePanel();
        if (this.name === 'widgets') document.querySelector('[role=tab][aria-selected=true]')?.focus({preventScroll:true});
        else this.nativeBar.querySelector(`[data-face="${anchor}"]`)?.focus({preventScroll:true});
      }
    }
  }
  input(event) {
    if (event.target === this.switchInput) {
      if (event.target.value === '') { this.query(null); this.root.focus({preventScroll:true}); }
      else this.query(event.target.value);
    }
    const key = event.target.dataset.range;
    if (key) {
      this.sample[key === 'sound' ? 'volume' : key] = +event.target.value;
      event.target.style.setProperty('--fill',event.target.value + '%');
      this.updateFaces();
    }
  }
  // A click comes from a finger when its gesture started with a touch pointer (WebKit reports such clicks as mouse).
  touchClick(event) {
    return Boolean(event.detail) && (event.pointerType === 'touch' || this.lastPointerType === 'touch' && performance.now() - this.lastPointerAt < 1000);
  }
  click(event) {
    if (event.target.closest('.trash-dialog')) return;
    // Any click on the bar outside an app icon closes the preview (the icon applies its own click model).
    if (this.previewApp && event.target.closest('.native-bar') && !event.target.closest('.bar-app')) this.closePreview();
    if (this.suppress) { this.suppress = false; return; }
    const zone = event.target.closest('[data-zone-target]');
    if (zone) {
      this.zoneTarget=+zone.dataset.zoneTarget;
      this.snap(this.windows.find(w=>w.id==='files'));
      return;
    }
    const menuItem = event.target.closest('[data-menu-index]');
    if (menuItem) {
      const run = this.menuActions[+menuItem.dataset.menuIndex][1];
      this.closeMenu();
      run();
      return;
    }
    if (!this.nativeMenu.hidden) { this.closeMenu(); return; }
    const button = event.target.closest('button');
    const id = button?.dataset.action;
    const value = button?.dataset.value;
    if (button?.dataset.windowAction) {
      this.changeWindow(this.windows.find(w=>w.id===button.closest('[data-window]').dataset.window),button.dataset.windowAction,true);
      return;
    }
    if (button?.dataset.face) { this.pickFace(button,event.detail === 0); return; }
    if (button?.dataset.app) {
      if(this.pickedApp?.isConnected){
        if(this.pickedApp!==button)button.insertAdjacentElement('beforebegin',this.pickedApp);
        this.pickedApp.removeAttribute('data-lift');this.pickedApp=null;this.saveAppOrder();return;
      }
      // Safari does not focus a button on click; focus it here so the clicked app keeps focus in every engine.
      if (this.name === 'hero' && document.activeElement !== button) button.focus({preventScroll:true});
      this.barApp(button.dataset.app,this.touchClick(event)); return;
    }
    if (id) { this.action(id,value,button); return; }
    // Zones on touch: tap Documents' title, then a zone (single-pointer path).
    const touch = this.touchClick(event);
    if (this.name === 'zones' && touch && event.target.closest('.desktop-windows [data-window=files] .sample-title') && !event.target.closest('[data-window-action]')) {
      this.zoneChoosing = true; this.showZones(this.zoneLayout,null); return;
    }
    if (event.target.closest('.desktop-windows .sample-window')) return;
    const card = event.target.closest('[data-peek]');
    if (card) { this.bring(this.windows.find(window => window.id === card.dataset.peek)); return; }
    if (!event.target.closest('.flyout,.switcher,.zone-picker')) {
      this.closePreview(); this.closePanel(); this.closeSwitcher();
      if (this.name === 'hero') this.root.focus({preventScroll:true});
    }
  }
  explain(options) { this.callout.show(options); }
  // A chapter's outcome happened (Features prompts listen for this).
  outcome() { this.root.dispatchEvent(new CustomEvent('cala:outcome',{detail:this.name})); }
  action(action,value,button) {
    const s = this.sample;
    const update = () => {
      const focus = document.activeElement === button;
      this.updateFaces();
      this.renderPanel();
      if (focus) {
        const replacement = Array.from(this.flyout.querySelectorAll('[data-action]')).find(candidate => candidate.dataset.action === action && candidate.dataset.value === value);
        (replacement || this.flyout).focus({preventScroll:true});
      }
    };
    switch (action) {
      case 'external':
        if (value === 'musicSignIn') {
          this.explain({title:app(value),body:t('v9.widget.music.needs'),anchor:button,row:true});
          return;
        }
        if (value === 'join') { this.explain({title:t('v11.joinTitle'),body:t('v11.joinBody'),anchor:button,glyph:icon('video')}); return; }
        {
          const name = app(value).replace(/…$/,'');
          this.explain({title:/^(Open|Abrir|Abre)\b/.test(name) ? name : fill(t('v11.opensTitle'),{app:name}),body:fill(t('v11.opensBody'),{app:name}),anchor:button,row:Boolean(button?.closest('.flyout'))});
        }
        return;
      case 'download-open': announce(fill(t('v9.download-open'),{name:value})); return;
      case 'download-reveal': announce(fill(t('v9.download-reveal'),{name:value})); return;
      case 'download-folder': announce(t('v9.download-folder')); return;
      case 'close-window': this.closeWindow(value); return;
      case 'switch': this.commitSwitcher(value); return;
      case 'start': this.explain({title:t('v11.startTitle'),body:t('v11.startBody'),anchor:button,glyph:icon('grid')}); return;
      case 'desktop': this.toggleDesktop(); return;
      case 'tray-navigation': openTrayPlacement(); return;
      case 'back-more': this.openPanel('more','more',{focus:true}); return;
      case 'panel': this.openPanel(value,this.anchor,{fromMore:this.fromMore,focus:true}); return;
      case 'toggle': s[value] = !s[value]; update(); return;
      case 'system-expand': s.systemExpanded = !s.systemExpanded; break;
      case 'segment': {
        const [key,option] = value.split(':');
        s[key] = option;
        if (key === 'metric') s.systemExpanded = false;
        update();
        if (key === 'weatherUnit' && this.name === 'widgets') {
          updateWidget('weather');
          widgetGrid.querySelector('[data-widget=weather] .tile-face').innerHTML=tileFace('weather');
        }
        return;
      }
      case 'network': s.network = value; break;
      case 'device': s.devices = s.devices.includes(value) ? s.devices.filter(device => device !== value) : [...s.devices,value]; break;
      case 'keyboard': s.keyboard = value; break;
      case 'profile': s.profile = value; break;
      case 'trash-confirm': {
        if (!finderAllowed || !s.trash) return;
        const dialog = document.createElement('dialog');
        dialog.className = 'trash-dialog native-shell';
        const form = document.createElement('form');
        form.method = 'dialog';
        form.innerHTML = `<strong>${a('emptyTrashQuestion')}</strong><p>${label('trashPermanent',{count:s.trash})} ${a('cannotUndo')}</p>
          <div><button value="cancel" autofocus>${a('cancel')}</button><button value="empty">${a('emptyTrashConfirm')}</button></div>`;
        dialog.append(form);
        this.root.append(dialog);
        form.addEventListener('submit',event => {
          if (event.submitter?.value === 'empty' && finderAllowed) { s.trash = 0; update(); }
        });
        dialog.addEventListener('close',() => dialog.remove(),{once:true});
        dialog.showModal();
        return;
      }
      case 'month': s.month = value === 'reset' ? 0 : s.month + Number(value); break;
      case 'neon-refresh':
        s.neonReadAt = new Date(Date.now());
        announce(app('neonRefreshed'));
        break;
      case 'neon-settings':
        this.explain({title:app('neonSettings'),body:t('v9.widget.neon.needs'),anchor:button,row:true});
        return;
      case 'neon-project':
        this.explain({title:app('neonOpenProject'),body:value,anchor:button,row:true});
        return;
      case 'refresh':
        if (this.panelId === 'claude-codex') {
          const provider = value === 'Codex' ? 1 : 0;
          if (s.quota.pending[provider]) return;
          s.quota.pending[provider] = true;
          this.refreshReadings();
          setTimeout(() => {
            s.quota.observed[provider] = Date.now();
            s.quota.pending[provider] = false;
            this.refreshReadings();
          },700);
        }
        else announce(t('v9.refreshed'));
        return;
      case 'measure-disk': announce(t('v9.measured')); return;
      case 'copy-port': announce(t('v9.portCopy')); return;

      case 'stop-server': s.stopped.push(value); break;
      case 'stop-all': s.stopAll = true; break;
      case 'stop-cancel': s.stopAll = false; break;
      case 'stop-confirm': s.stopAll = false; s.stopped = ['component-library','studio-web','studio-data']; break;
      case 'docker-menu': {
        const running = visibleContainers(s).find(([name]) => name === value)[2];
        this.showMenu(null,button,(s.dockerChanges[value] ?? running) ?
          [['restartContainer',() => { announce(app('restartContainer')); }]] :
          [['removeContainer',() => { s.dockerConfirm = value; update(); }]]);
        return;
      }
      case 'docker-cancel': s.dockerConfirm = null; break;
      case 'docker-remove': s.dockerRemoved.add(value); s.dockerConfirm = null; break;
      case 'docker-change': {
        const running = dockerGroups.flatMap(([,items]) => items).find(([name]) => name === value)[2];
        s.dockerChanges[value] = !(s.dockerChanges[value] ?? running);
        break;
      }
      case 'docker-group': s.dockerCollapsed = s.dockerCollapsed.includes(value) ? s.dockerCollapsed.filter(name => name !== value) : [...s.dockerCollapsed,value]; break;
      case 'project': s.projectOpen = s.projectOpen === value ? null : value; break;
      case 'mail-select':
        s.mailSelected = s.mailSelected.includes(+value) ? s.mailSelected.filter(i => i !== +value) : [...s.mailSelected,+value];
        break;
      case 'mail-open': s.mailOpen = +value; if (!s.mailRead.includes(+value)) s.mailRead.push(+value); break;
      case 'mail-back': s.mailOpen = null; break;
      case 'mail-read': s.mailRead = sampleMessages.map((_,i)=>i); break;
      case 'mail-mark': s.mailRead = [...new Set([...s.mailRead,...s.mailSelected])]; break;
      case 'mail-clear': s.mailSelected = []; break;
      case 'mail-unread':
        s.mailUnread = [...new Set([...s.mailUnread,...s.mailSelected])];
        s.mailRead = s.mailRead.filter(i => !s.mailSelected.includes(i));
        break;
      case 'mail-remove': s.mailRemoved.push(...s.mailSelected); s.mailSelected = []; break;
      case 'task-list':
        this.showMenu(null,button,['Studio','Personal'].map(name => [name,() => {
          const keys = ['taskDone','taskEdits','taskDetails','taskDates','customTasks'];
          this.taskLists.set(s.taskList,Object.fromEntries(keys.map(key=>[key,s[key]])));
          const next = this.taskLists.get(name) || {...samples(),taskDates:fixtureTaskDates(name)};
          for (const key of keys) s[key] = next[key];
          s.taskList = name; s.taskAdding = false; s.taskEditing = null; update();
        },true,s.taskList === name]));
        return;
      case 'task-cancel': s.taskAdding = false; s.taskEditing = null; break;
      case 'task-details':
        button.nextElementSibling.hidden = false; button.hidden = true;
        button.nextElementSibling.querySelector('textarea').focus({preventScroll:true}); return;
      case 'task-date':
        button.nextElementSibling.hidden = false; button.hidden = true;
        button.nextElementSibling.showPicker?.(); return;
      case 'task-add':
        s.taskEditing = null;
        s.taskAdding = !s.taskAdding;
        this.renderPanel();
        this.flyout.querySelector('form input')?.focus({preventScroll:true});
        return;
      case 'task-edit':
        s.taskAdding = false;
        s.taskEditing = s.taskEditing === +value ? null : +value;
        this.renderPanel();
        this.flyout.querySelector('form input')?.focus({preventScroll:true});
        return;
      case 'task-subtasks': s.subtasksOpen = !s.subtasksOpen; break;
      case 'task-toggle': s.taskDone = s.taskDone.includes(+value) ? s.taskDone.filter(index => index !== +value) : [...s.taskDone,+value]; break;
      case 'expand-layouts': this.expandPicker(); return;
      case 'layout':
        if (!this.drag?.window || reduce.matches) this.chooseLayout(+value);
        return;
      default:return;
    }
    update();
  }
}

const displayRoots = Object.fromEntries([...document.querySelectorAll('[data-scene]')].map(root=>[root.dataset.scene,root]));
const mountedDisplays={};
let displaysReady=false;
const displays = new Proxy(mountedDisplays,{
  get(mounted,name){
    if (!displayRoots[name]) return Reflect.get(mounted,name);
    if (mounted[name]) return mounted[name];
    const scene=new Display(displayRoots[name]);
    mounted[name]=scene;
    if(displaysReady)initializeDisplay(scene);
    return scene;
  }
});
function initializeDisplay(scene){
  scene.applyTheme();
  scene.switchInput.setAttribute('aria-label',app('typeSearch'));
  scene.resize();
  if (['taskbar','switcher','zones'].includes(scene.name)) prepareChapter(scene.name);
  if (scene.name === 'themes') prepareSetup(scene);
  if (scene.name === 'placement') scene.initialSnapshot=true;
  if(scene.name==='widgets'&&document.querySelector('#widget-sheet').open)selectWidget(currentWidget,false,false);
}
function startDisplays(){
  displaysReady=true;
  initializeDisplay(displays.hero);
  // Scenes touched before start-up (a deep link opening a sheet) get the same theme, sizing and set-up.
  for(const scene of Object.values(mountedDisplays))if(scene.name!=='hero')initializeDisplay(scene);
  const lazy = new IntersectionObserver(entries=>{
    for(const entry of entries)if(entry.isIntersecting){
      lazy.unobserve(entry.target);
      void displays[entry.target.dataset.scene];
    }
  },{rootMargin:'100% 0px'});
  for(const [name,root] of Object.entries(displayRoots))if(name!=='hero'){
    lazy.observe(root);
    const chapter=root.closest('.v9-chapter,#widgets-catalog,.cala-sheet,#setup');
    chapter?.addEventListener('focusin',()=>{void displays[name];},{once:true});
  }
  const tick=()=>{
    for(const scene of Object.values(mountedDisplays)){
      const r=scene.root.getBoundingClientRect();
      if(r.bottom>0 && r.top<innerHeight)scene.updateClock();
    }
  };
  setInterval(tick,1000);
}
const picker = document.querySelector('.theme-picker');
// v12 "Set up Cala your way" (brief §8): a replica of Settings → Taskbar style and previews driving a live stage.
const setupDefaults = Object.freeze({icon:28,width:uiSizes.previewWidth,delay:uiTiming.previewOpen,transparency:0,theme:'system',align:'left'});
const setupInputs = {icon:document.querySelector('#setup-icon'),width:document.querySelector('#setup-width'),delay:document.querySelector('#setup-delay')};
const setupUnits = {icon:' pt',width:' pt',delay:' ms'};
function setupValue(key,value) {
  const input = setupInputs[key];
  input.value = value;
  input.style.setProperty('--fill',100*(value-input.min)/(input.max-input.min)+'%');
  input.nextElementSibling.textContent = key === 'delay' && +value < 10 ? app('delayNone') : value + setupUnits[key];
  const scene = mountedDisplays.themes;
  if (!scene) return;
  if (key === 'icon') { scene.root.style.setProperty('--icon-size',value+'px'); scene.root.style.setProperty('--bar-height',(+value+20)+'px'); requestAnimationFrame(() => scene.fitBar()); }
  if (key === 'width') { scene.previewWidth = +value; if (scene.previewApp) scene.preview(scene.previewApp); }
  if (key === 'delay') scene.previewDelay = +value;
}
for (const [key,input] of Object.entries(setupInputs)) input.addEventListener('input',() => {
  setupValue(key,input.value);
  const scene = mountedDisplays.themes;
  if (!scene || !phoneLayout.matches) return;
  // A touch user cannot hover Safari while adjusting a preview slider.
  if (key === 'width') {
    clearTimeout(scene.previewOpen);
    if (!scene.previewApp) scene.preview('browser');
  }
  if (key === 'delay') {
    scene.closePreview();
    scene.schedulePreview('browser');
  }
});
function setupAlign(mode) {
  for (const button of document.querySelectorAll('[data-align]')) button.setAttribute('aria-checked',String(button.dataset.align === mode));
  mountedDisplays.themes?.nativeBar.setAttribute('data-align',mode);
}
document.querySelector('.setup-segmented').addEventListener('click',event => { const b = event.target.closest('[data-align]'); if (b) setupAlign(b.dataset.align); });
const themePopover = document.querySelector('#setup-theme-popover'), themeButton = document.querySelector('#setup-theme');
themeButton.addEventListener('click',() => { themePopover.hidden = !themePopover.hidden; themeButton.setAttribute('aria-expanded',String(!themePopover.hidden)); });
// Like an NSPopover: Esc or a click outside closes it.
const closeThemePopover = (focus = false) => { if (themePopover.hidden) return; themePopover.hidden = true; themeButton.setAttribute('aria-expanded','false'); if (focus) themeButton.focus({preventScroll:true}); };
const closeThemePopoverOutside = event => {
  // Closing the inline picker can move a phone's target while the finger is still down.
  if (phoneLayout.matches !== (event.type === 'click')) return;
  if (!themePopover.contains(event.target) && !themeButton.contains(event.target)) closeThemePopover();
};
document.addEventListener('pointerdown',closeThemePopoverOutside);
document.addEventListener('click',closeThemePopoverOutside);
document.addEventListener('keydown',event => { if (event.key === 'Escape' && !themePopover.hidden) { event.preventDefault(); closeThemePopover(themePopover.contains(document.activeElement)); } });
const resetDialog = document.querySelector('#setup-reset-dialog');
// Safari doesn't focus a clicked button. Focus it first, so closing the dialog returns there
// instead of <main>, whose focus ring would then frame the whole page.
document.querySelector('#setup-reset').addEventListener('click',event => {
  event.currentTarget.focus({preventScroll:true});
  resetDialog.showModal();
});
resetDialog.addEventListener('close',() => {
  if (resetDialog.returnValue !== 'reset') return;
  setupValue('icon',setupDefaults.icon); setupValue('width',setupDefaults.width); setupValue('delay',setupDefaults.delay);
  setTransparency(setupDefaults.transparency); applyTheme(setupDefaults.theme); setupAlign(setupDefaults.align);
});
const setupSection = document.querySelector('#setup');
const setupCallout = new Callout(setupSection);
setupSection.querySelector('.setup-more').addEventListener('click',event => {
  const button = event.target.closest('[data-setup-more]');
  const captions = {hideDock:'hideDockCaption',alsoCmdTab:'alsoCmdTabCaption',hideMenuBar:'hideMenuBarCaption'};
  if (button) setupCallout.show({title:app(button.dataset.setupMore),body:app(captions[button.dataset.setupMore]),anchor:button,glyph:icon('gear')});
});
function prepareSetup(scene) {
  scene.closePanel();
  for (const key of Object.keys(setupInputs)) setupValue(key,setupInputs[key].value);
  setupAlign(document.querySelector('[data-align][aria-checked=true]').dataset.align);
  // One compact prompt over the icons; it leaves after the first reorder.
  const save = scene.saveAppOrder.bind(scene);
  scene.saveAppOrder = () => { save(); scene.setupPrompt = null; scene.updateHint(); scene.reordered = true; };
  scene.setupPrompt = {titleKey:'v12.dragIcons',anchor:() => scene.nativeBar.querySelector('.bar-leading'),glyph:icon('arrows'),compact:true};
  scene.updateHint();
}
function createPicker() {
  picker.innerHTML = themes.map(id => `<label><input type="radio" name="cala-theme" value="${id}">
    <span class="theme-swatch" data-theme="${id}"><i></i><b></b><em></em>${icon('check-circle-fill')}</span><span>${esc(t('theme-' + id))}</span></label>`).join('');
}
function applyTheme(id,remember = true) {
  theme = id;
  for (const scene of Object.values(displays)) scene.applyTheme();
  picker.dataset.theme = id;
  picker.dataset.appearance = displays.hero.root.dataset.appearance;
  // The Settings card replica follows the page scheme, like the app's Settings window follows macOS.
  document.querySelector('#setup-card').dataset.appearance = scheme.matches ? 'light' : 'dark';
  document.querySelector('#setup-theme-popover').dataset.appearance = scheme.matches ? 'light' : 'dark';
  // So do the permission demos and the Settings → Tray pane.
  for (const node of document.querySelectorAll('#perm-demo,#tray-settings')) node.dataset.appearance = scheme.matches ? 'light' : 'dark';
  for (const input of picker.querySelectorAll('input')) input.checked = input.value === id;
  if (remember) setPreference('cala-website-theme',id);
}
const transparencyControl = document.querySelector('#replica-transparency');
function setTransparency(value) {
  transparency = +value;
  transparencyControl.value = value;
  transparencyControl.style.setProperty('--fill',100*value/80+'%');
  transparencyControl.nextElementSibling.textContent = value + ' %';
  for (const scene of Object.values(displays)) scene.applyTheme();
}
transparencyControl.addEventListener('input',() => setTransparency(transparencyControl.value));
picker.addEventListener('change',event => applyTheme(event.target.value));
picker.addEventListener('keydown',event => {
  const delta = {ArrowLeft:-1,ArrowRight:1,ArrowUp:-3,ArrowDown:3}[event.key];
  if (!delta) return;
  event.preventDefault();
  const id = themes[(themes.indexOf(theme)+delta+themes.length) % themes.length];
  applyTheme(id);
  picker.querySelector(`[value="${id}"]`).focus({preventScroll:true});
});
scheme.addEventListener('change',() => applyTheme(theme,false));
createPicker();
applyTheme(theme,false);
setTransparency(0);

document.addEventListener('click',event => {
  const path = event.composedPath();
  if (path.some(node => node instanceof Element && node.matches('[data-guide-control],.scene-controls,.chapter-demo,.switch-keys,.widget-grid,.widget-filter,.cala-sheet,.setup-grid,.themes-grid,#tray-settings,#weather-demo-link'))) return;
  for (const scene of Object.values(displays)) {
    if (path.includes(scene.root)) continue;
    if (scene.root.hasAttribute('data-touring')) continue;
    if (scene.name !== 'themes' && !scene.initialSnapshot) scene.closePanel();
    scene.closeMenu();
  }
});

const oldHashes = {
  'feature-thumbnails':'feature-taskbar', 'feature-ai-usage':'widgets?w=claude-codex',
  'feature-slow-mac':'widgets?w=system', 'feature-disk':'widgets?w=disk',
  'feature-calendar':'widgets?w=calendar', 'feature-developer-tools':'widgets?w=servers',
  'feature-themes':'setup', 'feature-smart-zones':'feature-zones', 'feature-tray':'widgets', 'themes':'setup'
};
function pageNavigate(target,{focus,hash,instant=false}={}) {
  if (!target) return;
  const scene = target.querySelector('[data-scene]');
  if(scene)void displays[scene.dataset.scene];
  const heading = focus && (target.querySelector('h2,h3') || target);
  if (heading) {
    if (!heading.hasAttribute('tabindex')) heading.tabIndex = -1;
    heading.focus({preventScroll:true});
  }
  if (hash) history.pushState(null,'','#'+hash);
  target.scrollIntoView({block:'start',behavior:instant || reduce.matches ? 'instant' : 'smooth'});
}
function followHash(initial = false) {
  const current = location.hash.slice(1);
  const hash = (oldHashes[current] || current).replace(/^widgets\?w=join$/,'widgets?w=calendar');
  const previous=history.state?.calaHash;
  const [id,query] = hash.split('?');
  if (id === 'widgets' && query) {
    const widget = new URLSearchParams(query).get('w');
    if(initial || previous!==hash || hash!==current){
      history.replaceState({calaHash:hash},'','#'+hash);
      pageNavigate(document.getElementById('widgets'),{instant:true});
    }
    // v12: a widget deep link opens that widget's sheet.
    if (widgetById[widget]) selectWidget(widget,false,initial);
  } else if (id === 'widgets-placement') {
    history.replaceState({calaHash:hash},'','#'+hash);
    pageNavigate(document.getElementById('widgets'),{instant:true});
    openTrayPlacement();
  } else if (id === 'unlock') {
    selectInstallRoute('15');
    pageNavigate(document.getElementById('unlock'), {instant: true});
  } else if (hash && hash !== current) {
    history.replaceState({calaHash:hash},'','#'+hash);
    pageNavigate(document.getElementById(id),{instant:initial});
  }
}
window.addEventListener('hashchange',()=>followHash());
// v11 hero: the screen starts 16 px below the centred copy band, measured so a wrapped line can never push the CTAs under a window.
const heroStage = document.querySelector('.hero-stage'), heroCopy = document.querySelector('.hero-copy');
const wideHero = matchMedia('(min-width: 1024px)');
function syncScreen() {
  if (!wideHero.matches) { heroStage.style.removeProperty('--screen-top'); return; }
  const top = heroCopy.getBoundingClientRect().bottom - heroStage.getBoundingClientRect().top + 16;
  heroStage.style.setProperty('--screen-top',Math.round(top * 100) / 100 + 'px');
}
syncScreen();
new ResizeObserver(syncScreen).observe(heroCopy);
wideHero.addEventListener('change',syncScreen);
// v12 phone header: a Menu button opens a top sheet with the four section links.
const menuButton = document.querySelector('#menu-button'), menuSheet = document.querySelector('#menu-sheet');
function setMenu(open,restore = true) {
  menuSheet.hidden = !open;
  menuButton.setAttribute('aria-expanded',String(open));
  if (open) menuSheet.querySelector('a').focus({preventScroll:true});
  else if (restore) menuButton.focus({preventScroll:true});
}
menuButton.addEventListener('click',() => setMenu(menuSheet.hidden));
menuSheet.addEventListener('click',event => { if (event.target.closest('a')) setMenu(false,false); });
document.addEventListener('keydown',event => { if (event.key === 'Escape' && !menuSheet.hidden) setMenu(false); });
document.addEventListener('pointerdown',event => { if (!menuSheet.hidden && !menuSheet.contains(event.target) && !menuButton.contains(event.target)) setMenu(false,false); });
// Phones show the language as a short code, so the header stays one uncrowded row.
const compactHeader = matchMedia('(max-width: 767px)');
function compactLanguage() {
  for (const option of languageSelect.options) option.textContent = compactHeader.matches ? option.value.toUpperCase() : option.value === 'es' ? 'Español' : 'English';
}
compactLanguage();
compactHeader.addEventListener('change',compactLanguage);
const hero = displays.hero;
const tourStart = document.querySelector('#tour-start');
const tourButtons = document.querySelector('#tour-buttons');
const tourContent = tourButtons.querySelector('.tour-coach-content');
const tourClickShield = tourButtons.querySelector('.tour-click-shield');
const pointer = document.querySelector('.tour-pointer');
const tourHighlight = document.querySelector('.tour-highlight');
const tourSteps = [
  ['tour.finderTitle','v10.tourFinder'],
  ['tour.switchTitle','v10.tourSwitch'],
  ['tour.zonesTitle','v10.tourZones'],
  ['tour.widgetsTitle','v11.tourWidgets'],
];
const tourControl = id => document.querySelector('#tour-'+id);
const tourAnnouncement = tourControl('announcement');
const tourPrimary = tourControl('next');
let tour;

function setTourStartLabel(active) {
  const label = tourStart.querySelector('span');
  label.dataset.i18n = active ? 'v10.endTour' : 'demo.start';
  label.textContent = t(label.dataset.i18n);
  tourStart.querySelector('use').setAttribute('href',active ? '#i-close' : '#i-play');
}
function renderTourCopy() {
  const [titleKey,descriptionKey] = tourSteps[tour.step];
  const count = fill(t('tour.count'),{n:tour.step+1,total:tourSteps.length});
  const title = t(titleKey);
  const description = t(tour.fallback ? 'v10.tourFallback' : descriptionKey);
  tourControl('count').textContent = count;
  tourControl('title').textContent = title;
  tourControl('progress').textContent = description;
  tourPrimary.firstElementChild.textContent = t(tour.step === tourSteps.length-1 ? 'tour.finish' : 'demo.next');
  tourControl('back').disabled = tour.step === 0;
  for (const [index,dot] of [...tourButtons.querySelector('.tour-dots').children].entries()) {
    dot.toggleAttribute('data-visited',index<=tour.step);
    dot.toggleAttribute('data-current',index===tour.step);
  }
  return count+'. '+title+'. '+description;
}

function placeTourCoach() {
  if (!tour?.ready) return;
  const result = tour.step === 3 ? hero.flyout : hero.windowNodes.get(hero.front);
  const stage = heroStage.getBoundingClientRect(), mark = tour.anchorBox();
  Object.assign(tourHighlight.style,{
    left:mark.left-stage.left+'px',top:mark.top-stage.top+'px',width:mark.width+'px',height:mark.height+'px',
  });
  tourHighlight.hidden = !mark.width || !mark.height;

  const clamp = (value,min,max) => Math.min(Math.max(value,min),max);
  const anchorX = mark.left+mark.width/2, anchorY = mark.top+mark.height/2;
  // A keyboard result has no mouse target, and the compact tray replaces CPU with More.
  if (tour.step === 1 || tour.step === 3 && !tour.systemFace()) pointer.hidden = true;
  else if (!pointer.hidden) tour.paint(anchorX,anchorY);
  const aimTip = (x,y) => {
    const panel = tourButtons.getBoundingClientRect();
    const angle = Math.atan2(anchorY-panel.top-y,anchorX-panel.left-x);
    tourButtons.style.setProperty('--tour-tip-x',x-1+'px');
    tourButtons.style.setProperty('--tour-tip-y',y-1+'px');
    tourButtons.style.setProperty('--tour-tip-angle',angle+'rad');
  };
  const dock = () => {
    delete tourButtons.dataset.side;
    const panel = tourButtons.getBoundingClientRect();
    aimTip(clamp(anchorX-panel.left,16,panel.width-16),0);
  };
  if (!wideHero.matches) {
    dock();
    return;
  }

  // Fit the coach in the workspace, leave the full result clear, and point at the action.
  tourButtons.dataset.side ||= 'right';
  const bounds = hero.region(), target = result.getBoundingClientRect();
  const {offsetWidth:width,offsetHeight:height} = tourButtons;
  const left = Math.max(bounds.left,0)+12, right = Math.min(bounds.right,innerWidth)-12;
  const top = Math.max(bounds.top,0)+12, bottom = Math.min(bounds.bottom,innerHeight)-12;
  const gap = 16;
  const centerX = clamp(anchorX-width/2,left,right-width);
  const centerY = clamp(anchorY-height/2,top,bottom-height);
  const onLeft = x => ({side:'left',x:x-gap-width,y:centerY});
  const onRight = x => ({side:'right',x:x+gap,y:centerY});
  const above = y => ({side:'above',x:centerX,y:Math.min(y-gap-height,bottom-height)});
  const below = y => ({side:'below',x:centerX,y:y+gap});
  const positions = [
    onLeft(mark.left),onRight(mark.right),above(mark.top),below(mark.bottom),
    onLeft(Math.min(mark.left,target.left)),onRight(Math.max(mark.right,target.right)),
    above(Math.min(mark.top,target.top)),below(Math.max(mark.bottom,target.bottom)),
  ].filter(({x,y}) => x>=left && x+width<=right && y>=top && y+height<=bottom &&
    (x+width+gap<=target.left || x-gap>=target.right || y+height+gap<=target.top || y-gap>=target.bottom));
  if (!positions.length) {
    dock();
    return;
  }
  const distance = ({x,y}) => Math.hypot(anchorX-clamp(anchorX,x,x+width),anchorY-clamp(anchorY,y,y+height));
  const {side,x,y} = positions.reduce((best,position) => distance(position)<distance(best) ? position : best);
  tourButtons.dataset.side = side;
  tourButtons.style.setProperty('--tour-x',x-stage.left+'px');
  tourButtons.style.setProperty('--tour-y',y-stage.top+'px');
  const tipX = side === 'left' ? width : side === 'right' ? 0 : clamp(anchorX-x,16,width-16);
  const tipY = side === 'above' ? height : side === 'below' ? 0 : clamp(anchorY-y,16,height-16);
  aimTip(tipX,tipY);
}
new ResizeObserver(placeTourCoach).observe(hero.layer);

// v12 global pointer pacing (brief-v12 §6), shared by the hero tour and every Show demo.
// Travel: clamp(650, 400 + 0.8·d, 1500) ms, lengthened when needed so the pointer never tops 1000 px/s
// with this easing (its peak speed is 2.625 × the average).
const travel = Object.freeze({min:650,base:400,perPx:0.8,max:1500,topSpeed:1,easePeak:2.625,hardCap:0.7});
const travelEasing = 'cubic-bezier(.45,0,.25,1)';
// A CSS cubic-bezier() as a function of progress, so the pointer can be painted per frame with the same curve.
function easeFrom(curve) {
  const [x1,y1,x2,y2]=curve.match(/[\d.]+/g).map(Number);
  const bx=3*x1,cx=3*(x2-x1)-bx,ax=1-bx-cx,by=3*y1,cy=3*(y2-y1)-by,ay=1-by-cy;
  const X=t=>((ax*t+cx)*t+bx)*t,Y=t=>((ay*t+cy)*t+by)*t;
  return f=>{if(f<=0)return 0;if(f>=1)return 1;let lo=0,hi=1;for(let i=0;i<24;i++){const m=(lo+hi)/2;if(X(m)<f)lo=m;else hi=m;}return Y((lo+hi)/2);};
}
const tourPace = Object.freeze({appear:400,settle:400,press:140,observeSurface:1400,previewPeek:450,
  optionToTab:600,tabInterval:1000,holdRelease:700,keyTap:160,grabDwell:450,pull:500,overlayPause:800,glide:1400,dragSpeed:450,targetHold:1000,
  peekSweep:900,typing:220,stripMove:1000,stripOption:600,layoutHold:900,stripGlide:1200});
const keyHud = document.querySelector('.key-hud');
// v11 keycap HUD (brief §5): light keys with labels, centred on the hero screen, 20 px above the bar, at every width.
// It fades in with the first key and stays until 500 ms after the last key goes up.
const hudTiming = Object.freeze({linger:500,fade:120});
let hudTimer = 0;
function placeKeyHud() {
  const stage = heroStage.getBoundingClientRect(), screen = hero.region(), bar = hero.nativeBar.getBoundingClientRect();
  keyHud.style.left = screen.left + screen.width / 2 - stage.left + 'px';
  keyHud.style.top = bar.top - 20 - keyHud.offsetHeight - stage.top + 'px';
}
function showKeys(keys,down = []) {
  for (const key of keyHud.querySelectorAll('[data-key]')) {
    key.hidden = !keys.includes(key.dataset.key);
    key.toggleAttribute('data-down',down.includes(key.dataset.key));
  }
  clearTimeout(hudTimer);
  if (keys.length) {
    const appearing = keyHud.hidden;
    keyHud.hidden = false;
    placeKeyHud();
    hero.hudBand = keyHud.offsetHeight + 36;
    if (appearing) { keyHud.removeAttribute('data-shown'); requestAnimationFrame(() => keyHud.setAttribute('data-shown','')); }
    if (hero.switchState) hero.renderSwitcher();
  } else if (!keyHud.hidden) {
    hudTimer = setTimeout(() => { keyHud.hidden = true; keyHud.removeAttribute('data-shown'); hero.hudBand = 0; if (hero.switchState) hero.renderSwitcher(); },hudTiming.linger);
  }
}
addEventListener('resize',() => { if (!keyHud.hidden) placeKeyHud(); });
const travelTime = distance => Math.max(Math.max(travel.min,Math.min(travel.max,travel.base+travel.perPx*distance)),Math.ceil(distance*travel.easePeak/travel.topSpeed));
// A guided drag segment: its peak speed stays at or under tourPace.dragSpeed px/s and it never lasts less than the floor.
// Drags ease in over the first fifth, glide at a steady speed and ease out over the last fifth, so the peak is 1.25 × the average.
const dragRamp = 0.2, dragPeak = 1/(1-dragRamp);
const dragEase = f => f<dragRamp ? dragPeak*f*f/(2*dragRamp) : f>1-dragRamp ? 1-dragPeak*(1-f)**2/(2*dragRamp) : dragPeak*(dragRamp/2+f-dragRamp);
const dragTime = (distance,floor) => Math.max(floor,Math.ceil(distance*dragPeak/tourPace.dragSpeed*1000));
const frame = () => new Promise(resolve=>requestAnimationFrame(resolve));
class Tour {
  constructor(scene,cursor) {
    this.scene=scene;
    this.cursor=cursor;
    this.stage=cursor.parentElement;
    this.abort=new AbortController();
    this.step=0;
    this.pausedAt=null;
    this.pausedTotal=0;
  }
  // Tour time is wall-clock time minus paused time, so the tour keeps its length at any frame rate.
  get paused() { return this.pausedAt!==null; }
  set paused(value) {
    const now=performance.now();
    if(value && this.pausedAt===null) this.pausedAt=now;
    else if(!value && this.pausedAt!==null){ this.pausedTotal+=now-this.pausedAt; this.pausedAt=null; }
    if(this.animation) value ? this.animation.pause() : this.animation.play();
  }
  clock() { return (this.pausedAt ?? performance.now())-this.pausedTotal; }
  sleep(ms) {
    const signal=this.abort.signal;
    return new Promise(resolve=>{
      const done=()=>{clearTimeout(id);signal.removeEventListener('abort',done);resolve();};
      const id=setTimeout(done,Math.max(0,ms));
      signal.addEventListener('abort',done);
    });
  }
  async progress(duration,update) {
    const start=this.clock();
    for(;;){
      this.abort.signal.throwIfAborted();
      const elapsed=this.clock()-start;
      if(elapsed>=duration)break;
      if(!this.paused)update(elapsed/duration);
      // Next frame or the deadline, whichever comes first: a slow frame rate cannot stretch a wait.
      await Promise.race([frame(),this.sleep(this.paused?100:duration-elapsed)]);
    }
    this.abort.signal.throwIfAborted();
    update(1);
  }
  wait(ms) { return this.progress(ms,()=>{}); }
  paint(x,y,art) {
    this.x=x;this.y=y;
    const stage=this.stage.getBoundingClientRect();
    Object.assign(this.cursor.style,{
      left:x-stage.left-this.stage.clientLeft-2+'px',
      top:y-stage.top-this.stage.clientTop-1+'px',
    });
    if (art && art !== this.art) {
      this.cursor.firstElementChild.innerHTML = art === 'arrow' ? pointerArt.slice(pointerArt.indexOf('<path'),pointerArt.indexOf('</svg>')) : handArt;
      this.art=art;
    }
  }
  target(node) {
    if(!node)return null;
    const r=node.getBoundingClientRect(), clip=this.scene.root.getBoundingClientRect();
    const l=Math.max(r.left,clip.left,0),t=Math.max(r.top,clip.top,0);
    const b=Math.min(r.bottom,clip.bottom,innerHeight),rgt=Math.min(r.right,clip.right,innerWidth);
    if(rgt-l<8 || b-t<8)return null;
    return {x:l+(rgt-l)*.5,y:t+(b-t)*.5};
  }
  async move(resolve,art,onMove) {
    let aim=resolve();
    if(!aim)return;
    // Start from where the pointer is drawn: if the page scrolled since the last paint, it moved with its stage.
    if(!this.cursor.hidden){const drawn=this.cursor.getBoundingClientRect();if(drawn.width){this.x=drawn.x+2;this.y=drawn.y+1;}}
    // One leg: the travel curve sampled every 16 ms, each sample slowed if needed so no segment tops travel.hardCap
    // (700 px/s), then played by the compositor with linear steps. Position stays a function of frame time.
    const legTo=to=>{
      const from={x:this.x,y:this.y},aim=to;
      const duration=travelTime(Math.hypot(aim.x-from.x,aim.y-from.y));
      const leg={duration,easing:travelEasing,from,aim};
      const ease=easeFrom(leg.easing),count=Math.max(2,Math.ceil(duration/16)),points=[{x:0,y:0,t:0}];
      for(let i=1;i<=count;i++){
        const e=ease(i/count),x=(aim.x-from.x)*e,y=(aim.y-from.y)*e,prev=points[i-1];
        points.push({x,y,t:prev.t+Math.max(duration/count,Math.hypot(x-prev.x,y-prev.y)/travel.hardCap)});
      }
      const total=points.at(-1).t;
      this.paint(from.x,from.y,art);
      leg.animation=this.cursor.animate(points.map(p=>({translate:`${p.x}px ${p.y}px`,offset:p.t/total})),{duration:total,easing:'linear',fill:'forwards'});
      this.animation=leg.animation;
      return leg;
    };
    let leg=legTo(aim);
    this.cursor.dataset.travel='';
    try {
      for(;;){
        this.abort.signal.throwIfAborted();
        if(this.paused){ if(leg.animation.playState!=='paused')leg.animation.pause(); }
        else if(leg.animation.playState==='paused')leg.animation.play();
        const visual=this.cursor.getBoundingClientRect();
        onMove?.(visual.x+2,visual.y+1);
        const next=resolve();
        if(!this.paused && next && Math.hypot(next.x-leg.aim.x,next.y-leg.aim.y)>1){
          this.x=visual.x+2;this.y=visual.y+1;
          leg.animation.cancel();
          leg=legTo(next);
        } else if(leg.animation.playState==='finished'){
          break;
        }
        await Promise.race([frame(),leg.animation.finished.catch(()=>{}),this.sleep(this.paused?100:250)]);
      }
    } finally {
      leg.animation.cancel();
      this.animation=null;
      delete this.cursor.dataset.travel;
    }
    this.paint(leg.aim.x,leg.aim.y,art);onMove?.(leg.aim.x,leg.aim.y);
  }
  async dragTo(aim,floor,follow) {
    if (!aim) return;
    if (reduce.matches) { follow(aim.x,aim.y); return; }
    const cursor = this.cursor.getBoundingClientRect();
    const from = {x:cursor.x+2,y:cursor.y+1};
    const dx = aim.x-from.x, dy = aim.y-from.y;
    const duration = dragTime(Math.hypot(dx,dy),floor);
    const steps = Math.ceil(duration/16);
    const points = Array.from({length:steps+1},(_,index) => {
      const offset = index/steps, progress = dragEase(offset);
      return {offset,translate:`${dx*progress}px ${dy*progress}px`};
    });
    this.paint(from.x,from.y,'hand');
    // Sample the cursor on the browser's animation timeline, just like travel.
    // Writing its position in a frame callback leaves an earlier observer
    // reading the previous frame, which can report a jump after a missed frame.
    const animation = this.cursor.animate(points,{duration,easing:'linear',fill:'forwards'});
    this.animation = animation;
    try {
      for (;;) {
        this.abort.signal.throwIfAborted();
        const visual = this.cursor.getBoundingClientRect();
        this.x = visual.x+2;
        this.y = visual.y+1;
        if (!this.paused) follow(this.x,this.y);
        if (animation.playState === 'finished') {
          this.paint(this.x,this.y,'hand');
          break;
        }
        await Promise.race([frame(),animation.finished]);
      }
    } finally {
      animation.cancel();
      this.animation = null;
    }
  }
  rememberAnchor(resolve,box=resolve()?.getBoundingClientRect()) {
    const stage=this.stage.getBoundingClientRect();
    this.anchor={resolve,x:(box.left-stage.left)/stage.width,y:(box.top-stage.top)/stage.height,width:box.width,height:box.height};
  }
  anchorBox() {
    const node=this.anchor.resolve();
    if(node?.getClientRects().length)return node.getBoundingClientRect();
    const stage=this.stage.getBoundingClientRect(), {x,y,width,height}=this.anchor;
    return new DOMRect(stage.left+x*stage.width,stage.top+y*stage.height,width,height);
  }
  async press(node,action) {
    // The target is resolved again at press time: the bar may have re-rendered its buttons meanwhile.
    const resolve=typeof node==='function'?node:()=>node;
    const inside=()=>{const target=resolve(),hit=document.elementFromPoint(this.x,this.y);return Boolean(target&&hit&&target.contains(hit));};
    if (!inside()) return false;
    await this.wait(tourPace.settle);
    if (!inside()) return false;
    this.cursor.dataset.pressed='';
    await this.wait(tourPace.press);
    delete this.cursor.dataset.pressed;
    if (!inside()) return false;
    this.rememberAnchor(resolve);
    action();
    return true;
  }
  keys(keys,down=[]) { showKeys(keys,down); }
  async tap(key,held) {
    this.keys(held,[...held.filter(item=>item!=='tab'),key]);
    await this.wait(tourPace.keyTap);
    this.keys(held,held.filter(item=>item!=='tab'));
  }
  snapshot() {
    return {windows:structuredClone(this.scene.windows),front:this.scene.front};
  }
  restore(snapshot) {
    this.scene.windows=structuredClone(snapshot.windows);
    this.scene.front=snapshot.front;
    this.scene.closeSwitcher();this.scene.hideZones();this.scene.closePanel();this.scene.closePreview();
    this.scene.renderWindows();this.scene.refreshAppIndicators();
  }
  reset() {
    const s=this.scene;
    for(const id of s.launches?.values()||[])clearTimeout(id);
    s.launches?.clear();
    s.running.delete('mailApp');
    s.desktopSnapshot=null;
    s.windows=s.seedWindows();
    s.front='studio';
    s.autoHide(false);s.closePanel();s.closePreview();s.closeSwitcher();s.closeMenu();s.hideZones();s.renderBar();s.renderWindows();
  }
  filesIcon() { return this.scene.nativeBar.querySelector('.bar-app[data-app=files]:not([hidden])'); }
  systemFace() {
    return this.scene.nativeBar.querySelector('.bar-trailing > [data-face=system]') ||
      this.scene.flyout.querySelector('.more-grid [data-face=system]');
  }
  frontTitle() { return this.scene.windowNodes.get(this.scene.front).querySelector('.sample-title'); }
  bringDocuments(files) {
    this.scene.bring(files);
    if(!this.anchor)this.rememberAnchor(()=>this.fallback ? this.frontTitle() : this.filesIcon() || this.frontTitle());
  }
  snapDocuments(files) {
    const s=this.scene;
    // A resize can move the zone out from under the scripted drag. Release in the current right half.
    if(s.zoneLayout!==0 || s.zoneTarget!==1)s.showZones(0,1);
    const region=s.region(), x=region.left+region.width*.75, y=region.top+region.height*.5;
    s.snap(files,{immediate:true});
    if(files.snapFrame !== layouts[0][1][1])throw new Error('Tour did not snap Documents into the right half');
    this.rememberAnchor(()=>null,new DOMRect(x-14,y-14,28,28));
    if(!this.cursor.hidden)this.paint(x,y,'hand');
  }
  markSystem() {
    const s=this.scene;
    // The CPU button in More disappears when System opens. Keep its visible tray entry as the anchor.
    this.rememberAnchor(()=>this.systemFace() || s.nativeBar.querySelector('[data-face=more]') || s.nativeBar);
    if(s.fromMore)this.cursor.hidden=true;
  }
  apply(index) {
    const s=this.scene, files=s.windows.find(w=>w.id==='files');
    if(index===0)this.bringDocuments(files);
    else if(index===1){
      s.openSwitcher();
      if(s.switchState){s.switchState.index=(s.switchState.index+1)%s.switchWindows().length;s.commitSwitcher();}
      this.rememberAnchor(()=>this.frontTitle());
    } else if(index===2){
      this.snapDocuments(files);
    } else {
      const inMore=!s.visibleFaces().includes('system');
      s.openPanel('system',inMore?'more':'system',{fromMore:inMore});
      this.markSystem();
    }
  }
  async runStep(index) {
    const s=this.scene, file=()=>s.windowNodes.get('files').querySelector('.sample-title');
    if(index===0){
      const icon=()=>this.filesIcon();
      const aim=this.target(icon()) || this.target(file());
      if(aim){
        this.paint(Math.min(innerWidth-20,aim.x+Math.min(180,innerWidth*.3)),aim.y-Math.min(150,s.region().height*.3),'arrow');
        this.cursor.hidden=false;
        await this.wait(tourPace.appear);
      }
      const click=()=>this.bringDocuments(s.windows.find(w=>w.id==='files'));
      if(this.target(icon())){
        await this.move(()=>this.target(icon()),'hand');
        s.schedulePreview('files');
        await this.wait(tourPace.previewPeek);
        if(await this.press(icon,click))return;
      }
      this.fallback=true;
      await this.move(()=>this.target(file()),'arrow');
      if(!await this.press(file,click))click();
    } else if(index===1){
      this.keys(['option','tab'],['option']);
      await this.wait(tourPace.optionToTab);
      await this.tap('tab',['option','tab']);
      s.openSwitcher();
      await this.wait(tourPace.tabInterval);
      await this.tap('tab',['option','tab']);
      if(s.switchState){
        s.switchState.index=(s.switchState.index+1)%s.switchWindows().length;
        s.renderSwitcher();
      }
      await this.wait(tourPace.holdRelease);
      this.keys(['option','tab']);
      s.commitSwitcher();
      this.keys([]);
      this.rememberAnchor(()=>this.frontTitle());
    } else if(index===2){
      await this.move(()=>this.target(file()),'arrow');
      const node=s.windowNodes.get('files'), model=s.windows.find(w=>w.id==='files');
      if(!await this.press(file,()=>{
        s.bring(model);
        s.drag={guided:true,window:true,hero:true,node,model};
      })){ this.apply(2); return; }
      const initial=s.windowFrame(model), origin={x:this.x,y:this.y};
      await this.wait(tourPace.grabDwell);
      const follow = (x,y) => {
        model.freeFrame=s.clampFrame({...initial,left:initial.left+x-origin.x,top:initial.top+y-origin.y});
        s.placeWindow(model,node);
      };
      await this.dragTo({x:origin.x+40,y:origin.y},tourPace.pull,follow);
      this.keys(['shift'],['shift']);
      s.showZones(0,null);
      await this.wait(tourPace.overlayPause);
      const region=s.region();
      await this.dragTo({x:region.x+region.width*.75,y:region.y+region.height*.5},tourPace.glide,(x,y)=>{
        follow(x,y);
        s.pickZone(x,y,false);
      });
      await this.wait(tourPace.targetHold);
      s.drag=null;
      this.keys([]);
      this.snapDocuments(model);
    } else {
      // Open Calendar, then CPU and memory. On a compact bar, CPU lives in More.
      const clock=()=>s.nativeBar.querySelector('[data-face=calendar]');
      await this.move(()=>this.target(clock()),'hand');
      if(await this.press(clock,()=>s.pickFace(clock(),false)))await this.wait(tourPace.observeSurface);
      const barFace=()=>s.nativeBar.querySelector('.bar-trailing > [data-face=system]');
      if(!barFace()){
        const more=()=>s.nativeBar.querySelector('[data-face=more]');
        await this.move(()=>this.target(more()),'hand');
        if(await this.press(more,()=>s.pickFace(more(),false)))await this.wait(tourPace.observeSurface);
      }
      const cpu=()=>this.systemFace();
      await this.move(()=>this.target(cpu()),'hand');
      if(await this.press(cpu,()=>s.pickFace(cpu(),false)))this.markSystem();
      else this.apply(3);
    }
  }
}

function stopTourAction(active) {
  active.abort.abort();
  clearTimeout(active.shieldTimer);
  tourClickShield.hidden=true;
  active.animation?.cancel();
  if(hero.drag?.guided)hero.drag=null;
  clearTimeout(hudTimer);
  keyHud.hidden=true;
  keyHud.removeAttribute('data-shown');
  hero.hudBand=0;
  pointer.hidden=true;
  delete pointer.dataset.pressed;
}
function revealTourBottom() {
  const docked = !tourButtons.dataset.side;
  const bottom = docked ? tourButtons.getBoundingClientRect().bottom+12 : hero.root.getBoundingClientRect().bottom;
  if(docked || bottom>innerHeight+1){
    const top=Math.max(0,scrollY+bottom-innerHeight);
    if(Math.abs(top-scrollY)>1)scrollTo({top,behavior:'instant'});
  }
}
function showTourResult(active) {
  active.ready=true;
  // Only an uninterrupted keyboard step parks a visible pointer for the following drag.
  active.parkedStage=active.step===1 && !pointer.hidden ? heroStage.getBoundingClientRect() : null;
  active.results[active.step]={scene:active.snapshot(),fallback:active.fallback,anchor:active.anchor};
  const message=renderTourCopy();
  placeTourCoach();
  revealTourBottom();
  placeTourCoach();
  tourContent.inert=false;
  tourButtons.removeAttribute('data-playing');
  tourPrimary.focus({preventScroll:true});
  tourAnnouncement.textContent=message;
}
function playTourStep(active,index) {
  active.ready=false;
  active.step=index;
  active.fallback=false;
  active.before=active.snapshot();
  tourContent.inert=true;
  tourButtons.setAttribute('data-playing','');
  tourHighlight.hidden=true;
  if(index===0)renderTourCopy();
  revealTourBottom();
  if (!reduce.matches && pointer.hidden && index>0) {
    const stage=heroStage.getBoundingClientRect(), parked=active.parkedStage;
    const resumeParked=index===2 && parked && ['x','y','width','height'].every(key=>parked[key]===stage[key]);
    if (!resumeParked) {
      const from=active.anchor ? active.anchorBox() : hero.nativeBar.getBoundingClientRect();
      active.paint(from.left+from.width/2,from.top+from.height/2,'arrow');
    }
    pointer.hidden=false;
  }
  active.anchor=null;
  if (reduce.matches) {
    active.apply(index);
    showTourResult(active);
    return;
  }
  const action=active.abort;
  active.runStep(index).then(()=>{
    if(tour===active && !action.signal.aborted)showTourResult(active);
  }).catch(error=>{
    if(!action.signal.aborted){
      console.error(error);
      finishTour();
    }
  });
}
function finishTour({handoffTarget}={}) {
  if(!tour)return;
  const active=tour;
  stopTourAction(active);
  // Pointerup may already have cleared drag by the time the takeover click arrives.
  if(!active.ready && (!handoffTarget || active.step===2))active.restore(active.before);
  if(handoffTarget && !active.ready){
    // A click on a switcher option commits it and closes the switcher in the replica's click handler.
    if(!handoffTarget.closest('.switch-card'))hero.closeSwitcher();
    hero.closePreview();
  }
  if(!handoffTarget)hero.closePanel();
  if(active.results[2])hero.dragTaught=true;
  if(active.results[3])hero.clockDone=true;
  hero.root.removeAttribute('data-touring');
  hero.updateHint();
  tour=null;
  tourHighlight.hidden=true;
  tourButtons.hidden=true;
  tourAnnouncement.textContent='';
  setTourStartLabel(false);
  if(!handoffTarget){
    tourStart.focus({preventScroll:true});
    tourStart.scrollIntoView({block:'nearest',behavior:'instant'});
  }
}
// Arrival hint: once, after a short rest, the pointer glides toward Finder (about 1.5 s) and fades.
// It never clicks, never loops and is skipped with reduced motion; the tour still starts only on request.
const idleHint={state:'waiting',animation:null,timer:0};
function stopIdleHint() {
  clearTimeout(idleHint.timer);
  if(idleHint.state==='playing'){ idleHint.animation?.cancel(); if(!tour)pointer.hidden=true; }
  idleHint.state='done';
}
function playIdleHint() {
  if(idleHint.state!=='waiting')return;
  idleHint.state='done';
  if(tour || reduce.matches || document.hidden || scrollY>40)return;
  const icon=hero.nativeBar.querySelector('.bar-app[data-app=files]:not([hidden])');
  const guide=new Tour(hero,pointer);
  const aim=icon&&guide.target(icon);
  if(!aim)return;
  const region=hero.region();
  const from={x:Math.min(region.right-48,aim.x+Math.max(180,region.width*.32)),y:Math.max(region.top+48,aim.y-Math.min(240,region.height*.42))};
  guide.paint(from.x,from.y,'arrow');
  pointer.hidden=false;
  idleHint.state='playing';
  const glide=`${aim.x-from.x}px ${aim.y-from.y}px`;
  idleHint.animation=pointer.animate([
    {translate:'0 0',opacity:0},{translate:'0 0',opacity:1,offset:.1,easing:'cubic-bezier(.3,0,.2,1)'},
    {translate:glide,opacity:1,offset:.72},{translate:glide,opacity:0}
  ],{duration:Math.max(2400,Math.ceil(Math.hypot(aim.x-from.x,aim.y-from.y)*2.565/travel.hardCap/.62)),easing:'linear'}); // glide (62 %, curve peak 2.565×) ≤ hardCap
  idleHint.animation.finished.then(()=>{ if(idleHint.state==='playing'){ idleHint.state='done'; if(!tour)pointer.hidden=true; } },()=>{});
}
idleHint.timer=setTimeout(playIdleHint,1400);
for(const type of ['pointerdown','keydown','wheel','touchstart'])addEventListener(type,stopIdleHint,{capture:true,passive:true});
addEventListener('scroll',()=>{ if(scrollY>40)stopIdleHint(); },{passive:true});

function startTour() {
  stopIdleHint();
  const active=new Tour(hero,pointer);
  tour=active;
  active.results=[];
  active.reset();
  hero.root.setAttribute('data-touring','');
  hero.updateHint();
  setTourStartLabel(true);
  tourButtons.setAttribute('data-playing','');
  if(wideHero.matches)tourButtons.dataset.side='right';
  else delete tourButtons.dataset.side;
  tourButtons.hidden=false;
  playTourStep(active,0);
}
function nextTourStep(event) {
  if(!tour?.ready)return;
  if(tour.step===tourSteps.length-1){finishTour();return;}
  const active=tour;
  clearTimeout(active.shieldTimer);
  active.lastActivation=event?.detail ? {x:event.clientX,y:event.clientY} : null;
  tourClickShield.hidden=!active.lastActivation;
  if(active.lastActivation){
    tourClickShield.style.left=event.clientX+'px';
    tourClickShield.style.top=event.clientY+'px';
    active.shieldTimer=setTimeout(()=>{
      active.lastActivation=null;
      tourClickShield.hidden=true;
    },650);
  }
  playTourStep(active,active.step+1);
}
function previousTourStep() {
  if(!tour?.ready || tour.step===0)return;
  const previous=tour.results[--tour.step];
  tour.restore(previous.scene);
  tour.fallback=previous.fallback;
  tour.anchor=previous.anchor;
  tourContent.inert=true;
  tourButtons.setAttribute('data-playing','');
  tourButtons.getAnimations();
  pointer.hidden=true;
  tourHighlight.hidden=true;
  showTourResult(tour);
}

tourStart.addEventListener('click',()=>tour ? finishTour() : startTour());
tourPrimary.addEventListener('click',nextTourStep);
tourControl('back').addEventListener('click',previousTourStep);
tourControl('close').addEventListener('click',finishTour);
document.addEventListener('click',event=>{
  const last=tour?.lastActivation;
  if(event.detail>1 && last && Math.hypot(event.clientX-last.x,event.clientY-last.y)<=4){
    event.preventDefault();
    event.stopPropagation();
  }
},true);
hero.root.addEventListener('click',event=>{
  if(!tour)return;
  const clickedWindow=event.target.closest('.desktop-windows .sample-window');
  finishTour({handoffTarget:event.target});
  if(clickedWindow && !event.target.closest('[data-window-action]')){
    hero.bring(hero.windows.find(model=>model.id===clickedWindow.dataset.window));
  }
},true);
function overlayHandlesEscape() {
  if (!themePopover.hidden || !menuSheet.hidden || document.querySelector('dialog[open]')) return true;
  const overlays=document.querySelectorAll('.settings-menu:not([hidden]), .cala-callout[data-kind="message"]:not([hidden])');
  return Array.from(overlays).some(node=>node.getClientRects().length);
}
document.addEventListener('keydown',event=>{
  if(tour && event.key==='Escape' && !overlayHandlesEscape()){
    event.preventDefault();
    event.stopPropagation();
    finishTour();
  }
},true);

// The replica must receive both Tab and the eventual Option release, even if the shortcut hides the focused panel.
hero.root.addEventListener('keydown',event=>{
  if(tour && event.altKey && event.key==='Tab'){
    finishTour({handoffTarget:event.target});
    hero.closeSwitcher();
    hero.root.focus({preventScroll:true});
  }
},true);

// The HUD mirrors the visitor's own Option + Tab outside the tour.
hero.root.addEventListener('keydown',event=>{
  if(tour)return;
  if(event.key==='Alt')showKeys(['option','tab'],['option']);
  else if(event.key==='Tab'&&event.altKey){showKeys(['option','tab'],['option','tab']);setTimeout(()=>{if(!tour&&!keyHud.hidden)showKeys(['option','tab'],['option']);},160);}
});
hero.root.addEventListener('keyup',event=>{if(!tour&&event.key==='Alt')showKeys([]);});
document.addEventListener('keydown',event=>{
  if(!tour || event.defaultPrevented)return;
  if(!event.altKey && !event.ctrlKey && !event.metaKey &&
    (tourButtons.contains(event.target) || event.target===tourStart) &&
    (event.key==='ArrowLeft' || event.key==='ArrowRight')){
    event.preventDefault();
    if(event.repeat)return;
    if(event.key==='ArrowLeft')previousTourStep();
    else if(tour.step<tourSteps.length-1)nextTourStep();
  }
});

reduce.addEventListener('change',()=>{
  if(!tour || !reduce.matches)return;
  pointer.hidden=true;
  if(tour.ready)return;
  const previous=tour;
  stopTourAction(previous);
  previous.restore(previous.before);
  tour=new Tour(hero,pointer);
  tour.results=previous.results;
  playTourStep(tour,previous.step);
});
// Site buttons keep their glyph; only the label span changes.
function setButtonLabel(button,text,glyph) {
  const span=button.querySelector('span[data-i18n],span[data-label]');
  if(span){span.textContent=text;if(span.dataset.i18n){delete span.dataset.i18n;span.dataset.label='';}}
  else button.textContent=text;
  if(glyph)button.querySelector('use')?.setAttribute('href','#i-'+glyph);
}
const coarse=matchMedia('(pointer:coarse)');
// v11 Features (brief §6): one outcome per chapter, prompted by one callout anchored to the object to act on.
// The prompt hides when the outcome happens and returns only after a reload or a Show demo.
const chapterDone=new Set();
const chapterPrompts={
  taskbar:()=>({title:coarse.matches?t('v12.holdSafari'):t('v11.trySafari'),anchor:()=>displays.taskbar.nativeBar.querySelector('.bar-app[data-app=browser]')}),
  switcher:()=>({title:t('v11.promptOptionTab'),anchor:()=>document.querySelector('.feature-switcher .switch-keys'),glyph:icon('grid')}),
  zones:()=>({title:coarse.matches?t('v11.promptZonesTouch'):t('v11.promptZones'),anchor:()=>displays.zones.windowNodes.get('files')?.querySelector('.sample-title'),
    glyph:icon('layers'),top:()=>phoneLayout.matches ? 12 : undefined})
};
const keycapFigure=document.querySelector('.feature-switcher figure');
const switcherCallout=new Callout(keycapFigure);
function chapterCallout(name){ return name==='switcher' ? switcherCallout : displays[name].callout; }
function refreshPrompt(name){
  if(!mountedDisplays[name])return;
  chapterCallout(name).setPrompt(chapterDone.has(name)||chapterRuns.has(name) ? null : chapterPrompts[name]());
}
function chapterOutcome(name){ chapterDone.add(name); refreshPrompt(name); }
function refreshFeatureLabels() {
  for(const button of document.querySelectorAll('[data-demo]')) {
    const running=chapterRuns.has(button.dataset.demo);
    setButtonLabel(button,running?t('v10.stopDemo'):t('v10.showDemo'),running?'stop':'play');
  }
  for(const name of Object.keys(chapterPrompts)) refreshPrompt(name);
}
coarse.addEventListener('change',refreshFeatureLabels);
function prepareChapter(name) {
  const scene=displays[name];
  // Desktop: Notes rests snapped to the left half. Phones keep it as a strip above a wide Documents (v12 fix round #12).
  if (name==='zones' && !scene.small && !phoneLayout.matches) {
    const notes=scene.windows.find(w=>w.id==='notes');
    notes.snapFrame=[0,0,.5,1];
    const frame=scene.zoneFrame(notes.snapFrame);
    notes.frame={...frame};
    scene.renderWindows();
  }
  if (chapterPrompts[name]) {
    scene.root.addEventListener('cala:outcome',event=>{ if(!chapterRuns.has(name) && event.detail===name) chapterOutcome(name); });
    requestAnimationFrame(()=>refreshPrompt(name));
  }
}
function keycapState(down){
  for(const key of document.querySelectorAll('.feature-switcher .cala-key'))key.toggleAttribute('data-down',down.includes(key.dataset.key));
}
document.querySelector('[data-keycap=tab]').addEventListener('click',()=>{
  const scene=displays.switcher;
  if(!scene.switchState)scene.openSwitcher();
  else {
    const state=scene.switchState;
    state.index=(state.index+1)%scene.switchWindows(state.query||'').length;
    scene.renderSwitcher();
  }
});
document.querySelector('[data-keycap=option]').addEventListener('click',()=>{
  const scene=displays.switcher;
  if(scene.switchState)scene.commitSwitcher();
  else scene.openSwitcher();
});
const chapterRuns=new Map();
// Controls sit above their stage: before showing a result, bring the stage fully into view (one smooth scroll).
function revealChapter(stage,signal) {
  const box=stage.getBoundingClientRect();
  if(box.top>=8 && box.bottom<=innerHeight-8)return Promise.resolve();
  const chapter=stage.closest('.v9-chapter')||stage;
  const whole=chapter.getBoundingClientRect();
  const top=whole.height<=innerHeight-16 ? whole.top+scrollY-Math.max(8,(innerHeight-whole.height)/2) : box.bottom+scrollY-innerHeight+12;
  const behavior=reduce.matches?'instant':'smooth';
  return new Promise(resolve=>{
    if(behavior==='instant'){scrollTo({top,behavior});resolve();return;}
    const done=()=>{clearTimeout(timer);resolve();};
    const timer=setTimeout(done,700);
    addEventListener('scrollend',done,{once:true,signal});
    scrollTo({top,behavior});
  });
}
async function startChapter(name,button) {
  const scene=displays[name];
  if(chapterRuns.has(name)){chapterRuns.get(name).abort.abort();return;}
  const cursor=scene.root.querySelector('.tour-pointer');
  const demo=new Tour(scene,cursor);
  const snapshot=demo.snapshot();
  const saved={order:[...scene.order],anchor:scene.anchor,panelId:scene.panelId,layout:scene.zoneLayout};
  demo.accepted=false;
  if(scene.placement())scene.privatePlacement=structuredClone(scene.placement());
  chapterRuns.set(name,demo);
  chapterDone.delete(name);
  refreshPrompt(name);
  setButtonLabel(button,t('v10.stopDemo'),'stop');
  const handoff=()=>{demo.accepted=true;scene.privatePlacement=null;demo.abort.abort();};
  scene.root.addEventListener('pointerdown',handoff,{signal:demo.abort.signal});
  scene.root.addEventListener('keydown',handoff,{signal:demo.abort.signal});
  const toward=async(resolve,art='arrow')=>{
    if(reduce.matches)return;
    await demo.move(()=>{const node=resolve();return node&&demo.target(node);},art);
  };
  await revealChapter(scene.root,demo.abort.signal);
  // A long smooth scroll can outlast revealChapter's timeout: start only once the page is still.
  for(let still=0,last=scrollY,i=0;still<2&&i<90;i++){await frame();still=scrollY===last?still+1:0;last=scrollY;}
  const rect=scene.root.getBoundingClientRect();
  demo.paint(rect.x+50,Math.min(innerHeight-20,rect.bottom-70),'arrow');
  cursor.hidden=reduce.matches;
  try{
    // v12 pacing (brief §6): the same travel, settle, press and observe beats as the hero tour.
    const settlePress=async()=>{ if(reduce.matches)return; await demo.wait(tourPace.settle); cursor.dataset.pressed=''; await demo.wait(tourPace.press); delete cursor.dataset.pressed; };
    if(name==='taskbar'){
      const safari=()=>scene.nativeBar.querySelector('[data-app=browser]');
      await toward(safari,'hand');
      scene.preview('browser');
      await demo.wait(tourPace.observeSurface);
      // Sweep both cards (each window peeks forward), then click the second one.
      const ids=scene.windows.filter(w=>w.app==='browser'&&!w.closed).map(w=>w.id);
      for(const id of ids){
        const card=()=>scene.previewPanel.querySelector(`[data-peek=${id}]`);
        await toward(card);
        if(!reduce.matches)scene.peek(id);
        await demo.wait(tourPace.peekSweep);
      }
      await settlePress();
      scene.bring(scene.windows.find(w=>w.id===ids.at(-1)));
    }else if(name==='switcher'){
      // ⌥ down → Tab → Tab → release, shown on the keycaps inside the stage.
      keycapState(['option']);await demo.wait(tourPace.optionToTab);
      keycapState(['option','tab']);scene.openSwitcher();await demo.wait(tourPace.keyTap);keycapState(['option']);
      await demo.wait(tourPace.tabInterval);
      keycapState(['option','tab']);scene.switchState.index=(scene.switchState.index+1)%scene.switchWindows().length;scene.renderSwitcher();await demo.wait(tourPace.keyTap);keycapState(['option']);
      await demo.wait(tourPace.holdRelease);
      keycapState([]);
      scene.commitSwitcher();
    }else if(name==='zones'){
      const model=scene.windows.find(w=>w.id==='files');
      const title=()=>scene.windowNodes.get('files')?.querySelector('.sample-title');
      scene.bring(model);
      await toward(title);
      await settlePress();
      const initial=scene.windowFrame(model), start={x:demo.x,y:demo.y}, node=scene.windowNodes.get(model.id);
      const follow=(x,y)=>{
        const domain=scene.zoneDomain();
        model.snapFrame=null;
        model.frame={...initial,left:Math.max(0,Math.min(domain.width-initial.width,initial.left+x-start.x)),
          top:Math.max(0,Math.min(domain.height-initial.height,initial.top+y-start.y))};
        scene.placeWindow(model,node);
      };
      // Grab, pull 40 px, overlay, pause.
      await demo.wait(tourPace.grabDwell);
      await demo.dragTo({x:start.x+40,y:start.y},tourPace.pull,follow);
      scene.showZones(scene.zoneLayout,null);
      await demo.wait(tourPace.overlayPause);
      // To the strip (≥ 1 s), onto Three columns (600 ms), dwell, hold with the toast, leave.
      const visible=node=>node&&demo.target(node);
      await demo.dragTo(visible(scene.zonePicker.querySelector('.zone-pill')),tourPace.stripMove,follow);
      scene.expandPicker();
      const option=()=>scene.zonePicker.querySelector('[data-value="1"]');
      await demo.dragTo(visible(option()),tourPace.stripOption,follow);
      if(visible(option())){scene.startDwell(option());await demo.wait(uiTiming.zoneDwell+10);}
      else scene.chooseLayout(1);
      await demo.wait(tourPace.layoutHold);
      scene.collapsePicker();
      // Glide to the right column (≥ 1.2 s), hold 1 s on it, release.
      const field=scene.zoneDomain();
      const goal={x:field.left+field.width*5/6,y:Math.min(innerHeight-8,field.top+field.height*.5)};
      await demo.dragTo(goal,tourPace.stripGlide,(x,y)=>{follow(x,y);if(!scene.zonePicker.contains(document.elementFromPoint(x,y)))scene.pickZone(x,y,false);});
      scene.zoneTarget=2;
      scene.paintZones();
      await demo.wait(tourPace.targetHold);
      scene.snap(model);
    }
    await demo.wait(tourPace.observeSurface);
  }catch(error){if(error.name!=='AbortError')throw error;}
  finally{
    demo.abort.abort();
    cursor.hidden=true;
    scene.privatePlacement=null;
    if(!demo.accepted){
      demo.restore(snapshot);
      scene.zoneLayout=saved.layout;
      scene.order=saved.order;
      scene.demoPlacement=false;
      scene.renderBar();
      scene.closeMenu();scene.closePreview();
      if(saved.panelId)scene.openPanel(saved.panelId,saved.anchor);
      else scene.closePanel();
    }
    if(demo.accepted && name==='tray'){scene.renderBar();if(scene.panelId)scene.renderPanel();}
    chapterRuns.delete(name);
    if(name==='switcher')keycapState([]);
    refreshPrompt(name);
    setButtonLabel(button,t('v10.showDemo'),'play');
  }
}
for(const button of document.querySelectorAll('[data-demo]'))button.addEventListener('click',()=>startChapter(button.dataset.demo,button).catch(console.error));
const groups = [
  ['day',()=>t('v10.groupDay'),['calendar','weather','mail','tasks','music']],
  ['dev',()=>t('v10.groupDev'),['claude-codex','projects','neon','docker','servers']],
  ['mac',()=>t('v10.groupMac'),['system','disk','battery','downloads','trash']],
  ['quick',()=>t('v10.groupQuick'),['wifi','bluetooth','volume','brightness','keyboard','user']]
];
const widgetOrder=groups.flatMap(([, ,ids])=>ids);
const tags={
  mail:()=>t('v10.tagMail'),tasks:()=>t('v10.tagTasks'),projects:()=>t('v10.tagProjects'),
  docker:()=>t('v10.tagDocker'),battery:()=>t('v10.tagBattery'),brightness:()=>t('v10.tagBrightness')
};
const placementKeys=['bar','more','hidden'];
const optionalWidgets=['weather','music'];
const shippedOrder=()=>({bar:[...barDefaults],more:[...moreDefaults],hidden:[...optionalWidgets]});
const initialPlacement=()=>{
  try{
    const saved=JSON.parse(preference('cala-website-tray'));
    if(!placementKeys.every(key=>Array.isArray(saved?.[key])))throw new Error('Invalid tray placement');
    const ids=placementKeys.flatMap(key=>saved[key]);
    if(new Set(ids).size===ids.length && ids.every(id=>widgetOrder.includes(id)&&id!=='calendar')
        && Number.isInteger(saved.columns) && saved.columns>=3 && saved.columns<=10 && typeof saved.trayOn==='boolean'){
      const missing=widgetOrder.filter(id=>id!=='calendar'&&!ids.includes(id));
      if(missing.every(id=>optionalWidgets.includes(id)||id==='neon'))return {...saved,hidden:[...saved.hidden,...missing]};
    }
  }catch{}
  return {
    bar:['wifi','volume','claude-codex','system','servers','projects','battery'],
    more:['keyboard','bluetooth','brightness','disk','docker','neon','tasks','user','downloads','trash'],
    hidden:['mail',...optionalWidgets],columns:6,trayOn:true
  };
};
const trayPlacement=initialPlacement();
function placeWidget(placement,id,group,index=Infinity){
  if(!placementKeys.includes(group) || id==='calendar' || id==='join' || !widgetById[id])return;
  for(const key of placementKeys)placement[key]=placement[key].filter(item=>item!==id);
  placement[group].splice(index,0,id);
}
function persistPlacement(){setPreference('cala-website-tray',JSON.stringify(trayPlacement));}
function publishPlacement(){
  persistPlacement();
  for(const scene of Object.values(displays)){
    if(scene.placement()!==trayPlacement)continue;
    scene.renderBar();
    if(!trayPlacement.trayOn || scene.panelId==='more'&&!scene.availableMore().length)scene.closePanel();
    else if(scene.panelId)scene.renderPanel();
  }
  if(widgetSheet.open)selectWidget(currentWidget,false,false);
  renderTraySettings();
}
let currentWidget='calendar';
// v12 Widgets (brief §7): a grid of real tray faces, a purpose filter and one sheet per widget.
const widgetGrid=document.querySelector('#widget-grid');
const widgetFilter=document.querySelector('.widget-filter');
const widgetSheet=document.querySelector('#widget-sheet');
const traySheet=document.querySelector('#tray-sheet');
const settings=document.querySelector('#tray-settings');
const settingsCallout=new Callout(settings);
const catalogMode=matchMedia('(max-width:1023px)');
let widgetGroup='all', sheetOpener=null;
const groupOf=id=>groups.find(([, ,ids])=>ids.includes(id));
const filtered=()=>widgetGroup==='all'?widgetOrder:groupOf(widgetOrder.find(id=>groupOf(id)[0]===widgetGroup))[2];
function widgetBenefit(id){
  return id==='calendar'?esc(t('v10.calendarLead')):caption('widget.'+id+'.benefit');
}
// Sample readings tick every 3 s so the grid reads as live data (frozen with reduced motion).
const tickerValues={system:['21%','18%','26%','23%'],'claude-codex':[['63%','31%'],['62%','31%'],['61%','30%']],battery:['72%','72%','71%'],disk:['29%','29%','30%']};
let tick=0,tileTimer=null,catalogVisible=false;
function tileFace(id){
  if(id==='calendar')return `<span class="face-clock"><time data-tile-clock>${esc(time(new Date(Date.now())))}</time></span>`;
  return displays.widgets.faceBody(id);
}
// Every grid tile has the same three lines: symbol, reading and name. In the bar the clock and the keyboard are text alone, so here
// their text becomes the reading under their symbol.
function gridFace(id){
  const reading={calendar:()=>`<time data-tile-clock>${esc(time(new Date(Date.now())))}</time>`,keyboard:()=>esc(displays.widgets.sample.keyboard),neon:()=>esc(neonSummary())}[id];
  return reading?`<span class="face-stack">${icon(widgetById[id][1])}<span class="face-reading">${reading()}</span></span>`:tileFace(id);
}
function createWidgetList(){
  const focusId=document.activeElement?.dataset?.widget;
  widgetGrid.innerHTML=widgetOrder.map(id=>{
    const tag=tags[id]?tags[id]():'';
    const description=id==='neon'?neonSummary():tag;
    return `<button type="button" class="widget-tile" data-widget="${id}" data-group="${groupOf(id)[0]}"
      ${description?`aria-description="${esc(description)}"`:''} ${tag?`title="${esc(tag)}"`:''}><span class="tile-face" aria-hidden="true">${gridFace(id)}</span>
      <span class="tile-name">${widgetName(id)}</span>${tag?'<span class="tile-tag" aria-hidden="true">ⓘ</span>':''}</button>`;}).join('');
  applyFilter(false);
  if(focusId)widgetGrid.querySelector(`[data-widget="${focusId}"]`)?.focus({preventScroll:true});
}
function refreshTiles(){
  tick++;
  for(const [id,values] of Object.entries(tickerValues)){
    const face=widgetGrid.querySelector(`[data-widget="${id}"]:not([hidden]) .tile-face`);if(!face)continue;
    const value=values[tick%values.length], readings=face.querySelectorAll('.face-reading');
    (Array.isArray(value)?value:[value]).forEach((text,i)=>{if(readings[i])readings[i].textContent=text;});
  }
  const clock=widgetGrid.querySelector('[data-widget=calendar]:not([hidden]) [data-tile-clock]');if(clock)clock.textContent=time(new Date(Date.now()));
}
function syncTileTicker(){
  if(catalogVisible&&document.visibilityState==='visible'&&!reduce.matches){
    if(tileTimer!==null)return;
    refreshTiles();
    tileTimer=setInterval(refreshTiles,3000);
  }else{
    clearInterval(tileTimer);
    tileTimer=null;
  }
}
new IntersectionObserver(([entry])=>{
  catalogVisible=entry.isIntersecting;
  syncTileTicker();
}).observe(widgetGrid);
document.addEventListener('visibilitychange',syncTileTicker);
reduce.addEventListener('change',syncTileTicker);
function applyFilter(animate=true){
  for(const tab of widgetFilter.querySelectorAll('[data-filter]')){
    const on=tab.dataset.filter===widgetGroup;tab.setAttribute('aria-selected',String(on));tab.tabIndex=on?0:-1;
  }
  for(const tile of widgetGrid.querySelectorAll('[data-widget]')){
    const show=widgetGroup==='all'||tile.dataset.group===widgetGroup;
    tile.hidden=!show;
    if(show&&animate&&!reduce.matches)tile.animate([{opacity:0},{opacity:1}],{duration:160});
  }
}
widgetFilter.addEventListener('click',event=>{const tab=event.target.closest('[data-filter]');if(tab){widgetGroup=tab.dataset.filter;applyFilter();}});
widgetFilter.addEventListener('keydown',event=>{
  if(!['ArrowLeft','ArrowRight','Home','End'].includes(event.key))return;
  event.preventDefault();
  const tabs=[...widgetFilter.querySelectorAll('[data-filter]')],i=tabs.findIndex(tab=>tab.dataset.filter===widgetGroup);
  const next={ArrowLeft:(i+tabs.length-1)%tabs.length,ArrowRight:(i+1)%tabs.length,Home:0,End:tabs.length-1}[event.key];
  widgetGroup=tabs[next].dataset.filter;applyFilter();tabs[next].focus({preventScroll:true});
});
function updateWidget(id){
  currentWidget=id;
  widgetSheet.dataset.catalogWidget=id;
  widgetSheet.querySelector('.sheet-face').innerHTML=tileFace(id);
  document.querySelector('#sheet-title').textContent=t('v9.widget.'+id+'.name');
  widgetSheet.querySelector('.sheet-benefit').innerHTML=widgetBenefit(id);
  const needs=t('v9.widget.'+id+'.needs'),tag=tags[id]?tags[id]():'';
  widgetSheet.querySelector('.sheet-needs').textContent=needs?'ⓘ '+needs:tag?'ⓘ '+tag:'';
  widgetSheet.querySelector('.sheet-group').textContent=groupOf(id)[1]();
}
function updateFullSize(){}
function selectWidget(id,opener=null,reseed=true){
  if(id==='join')id='calendar';
  if(!widgetOrder.includes(id))return;
  if(!widgetSheet.open){
    sheetOpener=opener||widgetGrid.querySelector(`[data-widget="${id}"]`);
    widgetSheet.showModal();
    if(!reduce.matches)widgetSheet.animate([{opacity:0,translate:'0 12px'},{opacity:1,translate:'0 0'}],{duration:180,easing:'ease-out'});
  }
  updateWidget(id);
  const scene=displays.widgets;
  scene.catalogActive=id;
  if(id==='calendar' && reseed){
    scene.meeting=dayMeeting(new Date(Date.now()),-5);
    scene.hiddenMeeting=null;
  }
  scene.resize();
  scene.renderBar();
  // The sheet is about this one widget: its face sits on the strip and its panel is always open,
  // wherever the page's sample placement keeps it (Mail is hidden there).
  scene.openPanel(id,id);
  document.querySelector('#sheet-title').focus({preventScroll:true});
}
function stepWidget(delta){
  const list=filtered(),i=list.indexOf(currentWidget);
  selectWidget(list[(i+delta+list.length)%list.length]);
}
widgetGrid.addEventListener('click',event=>{
  const tile=event.target.closest('[data-widget]');
  if(tile)selectWidget(tile.dataset.widget,tile);
});
document.querySelector('#weather-demo-link').addEventListener('click',event=>{
  if(event.button!==0||event.metaKey||event.ctrlKey||event.shiftKey||event.altKey)return;
  event.preventDefault();
  widgetGroup=groupOf('weather')[0];
  applyFilter(false);
  selectWidget('weather',event.currentTarget);
});
document.querySelector('#sheet-prev').addEventListener('click',()=>stepWidget(-1));
document.querySelector('#sheet-next').addEventListener('click',()=>stepWidget(1));
document.querySelector('#sheet-close').addEventListener('click',()=>widgetSheet.close());
widgetSheet.addEventListener('keydown',event=>{
  if(event.target.closest('.display'))return;
  if(event.key==='ArrowLeft'){event.preventDefault();stepWidget(-1);}
  if(event.key==='ArrowRight'){event.preventDefault();stepWidget(1);}
});
widgetSheet.addEventListener('click',event=>{ if(event.target===widgetSheet)widgetSheet.close(); });
// Let the scene dismiss its menu or cancel a Tasks edit before closing the sheet.
widgetSheet.addEventListener('keydown',event=>{
  if(event.key!=='Escape')return;
  const scene=displays.widgets;
  if(!scene.nativeMenu.hidden)return;
  if(scene.panelId==='tasks'&&scene.flyout.contains(event.target)&&(scene.sample.taskAdding||scene.sample.taskEditing!==null))return;
  event.preventDefault();event.stopPropagation();widgetSheet.close();
},true);
widgetSheet.addEventListener('close',()=>{
  // The event arrives late: a sheet already reopened keeps its new panel.
  if(widgetSheet.open)return;
  displays.widgets.closePanel();
  if(location.hash.startsWith('#widgets?'))history.replaceState({calaHash:'widgets'},'','#widgets');
  (sheetOpener?.isConnected?sheetOpener:widgetGrid.querySelector(`[data-widget="${currentWidget}"]`))?.focus({preventScroll:true});
});
catalogMode.addEventListener('change',()=>{if(widgetSheet.open)selectWidget(currentWidget,false,false);});
// The Settings → Tray sheet: the page's only placement interaction, with a live mini bar.
let traySheetOpener=null;
function openTrayPlacement(){
  traySheetOpener=document.activeElement;
  if(widgetSheet.open)widgetSheet.close();
  if(!traySheet.open){traySheet.showModal();if(!reduce.matches)traySheet.animate([{opacity:0,translate:'0 12px'},{opacity:1,translate:'0 0'}],{duration:180,easing:'ease-out'});}
  renderTraySettings();
  displays.placement.resize();displays.placement.renderBar();
  document.querySelector('#tray-sheet-title').focus({preventScroll:true});
}
document.querySelector('#tray-sheet-open').addEventListener('click',event=>{
  event.currentTarget.focus({preventScroll:true}); // Safari: same as the Reset button.
  openTrayPlacement();
});
document.querySelector('#tray-sheet-close').addEventListener('click',()=>traySheet.close());
traySheet.addEventListener('click',event=>{ if(event.target===traySheet)traySheet.close(); });
traySheet.addEventListener('close',()=>{
  if(location.hash==='#widgets-placement')history.replaceState({calaHash:'widgets'},'','#widgets');
  (traySheetOpener?.isConnected?traySheetOpener:document.querySelector('#tray-sheet-open')).focus({preventScroll:true});
});

const slotHeading={bar:'slotBar',more:'slotMore',hidden:'slotHidden'};
const slotMove={bar:'slotToBar',more:'slotToMore',hidden:'slotToHidden'};
const details=new Set(['claude-codex','system','projects','neon','disk','mail','tasks','weather']);
let pickedSlot,slotDrag,slotPress,slotSuppress=false,slotMenuSource;
const handleArt='<svg class="icon" viewBox="0 0 24 24" aria-hidden="true"><path d="M5 7h14M5 12h14M5 17h14"/></svg>';
function renderTraySettings(){
  const active=document.activeElement;
  const activeRow=active?.closest('[data-slot-row]')?.dataset.slotRow;
  const menu=settings.querySelector('.settings-menu');
  const previousMenu=menu && !menu.hidden ? slotMenuSource:null;
  settings.dataset.appearance=displays.hero.root.dataset.appearance;
  settings.innerHTML=`
    <header class="tray-setting-head"><span class="tray-setting-icon">${icon('grid')}</span>
      <div class="grow"><h4>${a('trayPane')}</h4><p>${a('trayCaption')}</p><small>${a(trayPlacement.trayOn?'trayOn':'trayOff')}</small></div>
      ${toggle('trayPane',trayPlacement.trayOn,'tray-enabled')}
    </header>
    <p class="tray-setting-label">${a('trayOrder')}</p><p class="tray-setting-copy">${a('trayDrag')}</p>
    <div class="settings-list">${placementKeys.map(place=>`<section data-slot-group="${place}">
      <h4>${a(slotHeading[place])} <small>${trayPlacement[place].length}</small></h4>
      ${trayPlacement[place].length?trayPlacement[place].map(id=>`<div class="settings-item" data-slot-row="${id}" ${pickedSlot===id?'data-lifted':''}>
        <button type="button" class="settings-handle" aria-label="${a('slotHandle')} · ${widgetName(id)}">${handleArt}</button>
        ${icon(widgetById[id][1])}<span class="grow"><strong>${widgetName(id)}</strong>
        ${place==='hidden' && (id==='mail'||id==='tasks')?`<small>${a(id==='mail'?'mailPaused':'tasksPaused')}</small>`:''}</span>
        ${details.has(id)?`<button class="settings-detail" type="button" data-slot-detail="${id}" aria-label="${widgetName(id)}">${icon('right')}</button>`:''}
      </div>`).join(''):`<p class="settings-empty">${a('slotEmpty')}</p>`}</section>`).join('')}</div>
    <footer class="tray-setting-head tray-stepper">
      <div class="grow"><strong>${a('trayColumns')}</strong><p>${a('trayWidth')}</p></div>
      <output aria-label="${a('trayColumns')}">${trayPlacement.columns}</output>
      <div><button type="button" data-columns="1" aria-label="${a('slotUp')}" ${trayPlacement.columns>=10?'disabled':''}>⌃</button><button type="button" data-columns="-1" aria-label="${a('slotDown')}" ${trayPlacement.columns<=3?'disabled':''}>⌄</button></div>
    </footer>
    <button type="button" class="settings-reset" data-slot-reset>${a('trayReset')}</button>
    <div class="settings-menu native-menu" role="menu" hidden></div>
    <dialog class="settings-reset-dialog native-shell"><form method="dialog"><strong>${a('trayResetTitle')}</strong>
      <p>${a('trayResetMessage')}</p><div class="native-line">
        <button class="button" value="cancel" autofocus>${a('cancel')}</button><button class="button" value="reset">${a('trayResetConfirm')}</button>
      </div></form></dialog>`;
  if(activeRow)settings.querySelector(`[data-slot-row="${activeRow}"] .settings-handle`)?.focus({preventScroll:true});
  if(previousMenu)showSlotMenu(previousMenu);
  const alert=settings.querySelector('dialog');
  alert.addEventListener('close',()=>{
    if(alert.returnValue==='reset'){
      Object.assign(trayPlacement,shippedOrder());
      publishPlacement();
    }
    settings.querySelector('[data-slot-reset]')?.focus({preventScroll:true});
  });
}
function showSlotMenu(id){
  const row=settings.querySelector(`[data-slot-row="${id}"]`);
  if(!row)return;
  const group=row.closest('[data-slot-group]').dataset.slotGroup;
  const i=trayPlacement[group].indexOf(id);
  const menu=settings.querySelector('.settings-menu');
  slotMenuSource=id;
  menu.innerHTML=`<button role="menuitem" type="button" data-slot-step="-1" ${i===0?'disabled':''}>${a('slotUp')}</button>
    <button role="menuitem" type="button" data-slot-step="1" ${i===trayPlacement[group].length-1?'disabled':''}>${a('slotDown')}</button>${divider}
    ${placementKeys.filter(key=>key!==group).map(key=>`<button type="button" role="menuitem" data-slot-to="${key}">${a(slotMove[key])}</button>`).join('')}`;
  menu.hidden=false;
  const bounds=row.getBoundingClientRect();
  menu.style.left=Math.min(innerWidth-menu.offsetWidth-8,bounds.left+42)+'px';
  menu.style.top=Math.min(innerHeight-menu.offsetHeight-8,bounds.top+16)+'px';
  menu.querySelector('button:not(:disabled)')?.focus({preventScroll:true});
}
function closeSlotMenu(){
  settings.querySelector('.settings-menu').hidden=true;
  const handle=slotMenuSource&&settings.querySelector(`[data-slot-row="${slotMenuSource}"] .settings-handle`);
  slotMenuSource=null;
  return handle;
}
function dropSlot(target){
  const region=target?.closest('[data-slot-group]');
  if(!region || !pickedSlot)return;
  const place=region.dataset.slotGroup, before=target.closest('[data-slot-row]')?.dataset.slotRow;
  if(before===pickedSlot)return;
  const index=before?trayPlacement[place].filter(id=>id!==pickedSlot).indexOf(before):Infinity;
  const moved=pickedSlot;
  pickedSlot=null;
  placeWidget(trayPlacement,moved,place,index);
  publishPlacement();
}
settings.addEventListener('contextmenu',event=>{
  const row=event.target.closest('[data-slot-row]');
  if(row){event.preventDefault();showSlotMenu(row.dataset.slotRow);}
});
settings.addEventListener('keydown',event=>{
  const row=event.target.closest('[data-slot-row]');
  if(row && (event.key==='ContextMenu'||(event.key==='F10'&&event.shiftKey))){
    event.preventDefault();showSlotMenu(row.dataset.slotRow);
  }else if(event.key==='Escape'&&slotMenuSource){event.preventDefault();closeSlotMenu()?.focus({preventScroll:true});}
  else if(slotMenuSource&&['ArrowDown','ArrowUp'].includes(event.key)){
    event.preventDefault();
    const nodes=[...settings.querySelectorAll('.settings-menu button:not(:disabled)')];
    nodes[(nodes.indexOf(document.activeElement)+(event.key==='ArrowUp'?nodes.length-1:1))%nodes.length]?.focus({preventScroll:true});
  }
});
settings.addEventListener('pointerdown',event=>{
  const row=event.target.closest('[data-slot-row]'), handle=event.target.closest('.settings-handle');
  if(!row || event.button!==0)return;
  if(event.pointerType==='touch')slotPress=setTimeout(()=>{slotDrag=null;slotSuppress=true;showSlotMenu(row.dataset.slotRow);},500);
  if(handle)slotDrag={handle,id:row.dataset.slotRow,x:event.clientX,y:event.clientY,pointer:event.pointerId};
});
settings.addEventListener('pointermove',event=>{
  if(!slotDrag || slotDrag.pointer!==event.pointerId)return;
  if(!slotDrag.moved && Math.hypot(event.clientX-slotDrag.x,event.clientY-slotDrag.y)<5)return;
  clearTimeout(slotPress);
  if(!slotDrag.moved){slotDrag.moved=true;slotDrag.handle.setPointerCapture(event.pointerId);}
  pickedSlot=slotDrag.id;
  const target=document.elementFromPoint(event.clientX,event.clientY)?.closest('[data-slot-row],[data-slot-group]');
  settings.querySelector('[data-insertion]')?.removeAttribute('data-insertion');
  target?.setAttribute('data-insertion','');
});
settings.addEventListener('pointerup',event=>{
  clearTimeout(slotPress);
  if(slotDrag?.moved){
    slotSuppress=true;
    dropSlot(document.elementFromPoint(event.clientX,event.clientY));
    settings.querySelector('[data-insertion]')?.removeAttribute('data-insertion');
    setTimeout(()=>slotSuppress=false,0);
  }
  slotDrag=null;
});
settings.addEventListener('pointercancel',()=>{
  clearTimeout(slotPress);slotDrag=null;pickedSlot=null;slotSuppress=false;
  settings.querySelector('[data-insertion]')?.removeAttribute('data-insertion');
});
settings.addEventListener('click',event=>{
  if(slotSuppress){slotSuppress=false;return;}
  const button=event.target.closest('button');
  if(button?.matches('[data-slot-step],[data-slot-to]')){
    const id=slotMenuSource;
    const group=placementKeys.find(key=>trayPlacement[key].includes(id));
    const index=trayPlacement[group].indexOf(id);
    closeSlotMenu();
    placeWidget(trayPlacement,id,button.dataset.slotTo||group,button.dataset.slotTo?Infinity:index+Number(button.dataset.slotStep));
    publishPlacement();
    settings.querySelector(`[data-slot-row="${id}"] .settings-handle`)?.focus({preventScroll:true});
    return;
  }
  if(slotMenuSource&&!event.target.closest('.settings-menu'))closeSlotMenu();
  if(button?.matches('[data-slot-reset]')){
    settings.querySelector('dialog').showModal();
  } else if(button?.matches('[data-value=tray-enabled]')){
    trayPlacement.trayOn=!trayPlacement.trayOn;publishPlacement();settings.querySelector('[data-value=tray-enabled]').focus({preventScroll:true});
  } else if(button?.matches('[data-columns]')){
    trayPlacement.columns+=+button.dataset.columns;publishPlacement();
    settings.querySelector(`[data-columns="${button.dataset.columns}"]:not(:disabled)`)?.focus({preventScroll:true});
  } else if(button?.matches('[data-slot-detail]')){
    const id=button.dataset.slotDetail;
    settingsCallout.show({title:fill(t('v11.settingsTitle'),{name:t('v9.widget.'+id+'.name')}),body:id==='neon'?t('v9.widget.neon.needs'):undefined,anchor:button,glyph:icon('gear')});
  } else if(pickedSlot){
    const already=button?.closest('[data-slot-row]')?.dataset.slotRow===pickedSlot;
    if(already){pickedSlot=null;renderTraySettings();}
    else dropSlot(event.target);
  } else if(button?.matches('.settings-handle')){
    pickedSlot=button.closest('[data-slot-row]').dataset.slotRow; renderTraySettings();
  }
});

// v12 Permissions (brief §9.1): one chip at a time, one sentence, a With / Without mini demo and a closed disclosure.
const permSentence={access:()=>t('accessPurpose'),record:()=>t('v12.permRecord'),calendar:()=>t('calendarPurpose'),location:()=>t('locationPurpose'),bluetooth:()=>t('bluetoothPurpose'),finder:()=>t('finderPurpose'),notifications:()=>t('v12.permNotifications')};
const permWithout={access:()=>t('v12.accessOff'),record:()=>t('recordWithout'),calendar:()=>t('calendarWithout'),location:()=>t('locationWithout'),bluetooth:()=>t('bluetoothWithout'),finder:()=>t('finderWithout'),notifications:()=>t('notificationsWithout')};
let permCurrent='access',permState='with';
const permPicker=document.querySelector('.perm-picker'),permDemo=document.querySelector('#perm-demo');
function permDemoMarkup(id,on){
  const hint=`<p class="perm-hint">${esc(permWithout[id]())}</p>`;
  switch(id){
    case 'access': return on?`<div class="perm-desk"><i class="perm-zone"></i><i class="perm-zone"></i><span class="perm-window perm-snapped"></span></div>`:`<div class="perm-desk"><span class="perm-window"></span></div><p class="perm-callout"><b>${esc(t('v12.accessOff'))}</b> <em>${esc(t('v11.demoTag'))}</em></p>`;
    case 'record': return `<div class="peek-card perm-peek"><div class="peek-title">${appImage('browser')}<span class="grow ellipsis">${esc(t('v12.content.safari1.title'))}</span></div>${on?'<div class="window-thumb perm-thumb"><span></span></div>':`<div class="perm-thumb-off">${appImage('browser')}</div>`}</div>`+(on?'':hint);
    case 'calendar': return on?`<div class="perm-agenda"><b>${esc(t('v12.content.meeting'))}</b><small>${a('now')}</small></div><div class="perm-agenda"><b>${esc(t('v12.content.notes.other1'))}</b><small>${a('tomorrow')}</small></div>`:`<div class="perm-agenda"><small>${a('noCalendarEvents')}</small></div>`+hint;
    case 'location': return on?`<div class="perm-line">${icon('wifi')}<b>Studio Network</b></div>`:`<div class="perm-line">${icon('wifi')}<b>—</b></div>`+hint;
    case 'bluetooth': return on?`<div class="perm-line">${icon('bluetooth')}<b>Studio Headphones</b></div><div class="perm-line">${icon('bluetooth')}<b>Magic Keyboard</b></div>`:hint;
    case 'finder': return `<div class="perm-line">${icon('trash')}<b>${on?esc(label('trashCount',{count:4})):a('trash')}</b></div>`+(on?'':hint);
    default: return on?`<div class="perm-banner">${icon('bell')}<span><b>Cala</b><small>${esc(t('v12.quotaBanner'))}</small></span><em>${esc(t('v11.demoTag'))}</em></div>`:hint;
  }
}
function renderPermission(){
  for(const chip of permPicker.querySelectorAll('[data-perm]')){const on=chip.dataset.perm===permCurrent;chip.setAttribute('aria-selected',String(on));chip.tabIndex=on?0:-1;}
  document.querySelector('#perm-sentence').textContent=permSentence[permCurrent]();
  for(const b of document.querySelectorAll('[data-perm-state]'))b.setAttribute('aria-checked',String(b.dataset.permState===permState));
  permDemo.innerHTML=permDemoMarkup(permCurrent,permState==='with');
  permDemo.dataset.perm=permCurrent;permDemo.dataset.state=permState;
  // Screen Recording "With": the same live thumbnail the previews draw, from the hero's Safari window.
  const thumbSlot=permDemo.querySelector('.perm-thumb'),safari=displays.hero.windows.find(w=>w.app==='browser');
  if(thumbSlot&&safari){const thumb=displays.hero.thumbnail(safari,140,.62);thumb.classList.add('perm-thumb');thumbSlot.replaceWith(thumb);}
  if(permCurrent==='finder'){finderAllowed=permState==='with';for(const scene of Object.values(mountedDisplays))if(scene.panelId==='trash')scene.renderPanel();}
}
permPicker.addEventListener('click',event=>{const chip=event.target.closest('[data-perm]');if(chip){permCurrent=chip.dataset.perm;permState='with';renderPermission();}});
permPicker.addEventListener('keydown',event=>{
  if(!['ArrowLeft','ArrowRight','Home','End'].includes(event.key))return;event.preventDefault();
  const chips=[...permPicker.querySelectorAll('[data-perm]')],i=chips.findIndex(c=>c.dataset.perm===permCurrent);
  const next={ArrowLeft:(i+chips.length-1)%chips.length,ArrowRight:(i+1)%chips.length,Home:0,End:chips.length-1}[event.key];
  permCurrent=chips[next].dataset.perm;permState='with';renderPermission();chips[next].focus({preventScroll:true});
});
document.querySelector('.perm-toggle').addEventListener('click',event=>{const b=event.target.closest('[data-perm-state]');if(b){permState=b.dataset.permState;renderPermission();}});
document.querySelector('.perm-disclosure').addEventListener('click',event=>{
  const b=event.currentTarget,open=b.getAttribute('aria-expanded')!=='true';
  b.setAttribute('aria-expanded',String(open));document.querySelector('#perm-asks').hidden=!open;
});
// v12 Privacy (brief §9.2): four one-line rows that expand to their "how to turn it off" line.
for(const button of document.querySelectorAll('.privacy-row > button')){
  button.addEventListener('click',()=>{
    const open=button.getAttribute('aria-expanded')!=='true';
    button.setAttribute('aria-expanded',String(open));
    document.getElementById(button.getAttribute('aria-controls')).hidden=!open;
    const glyph=button.querySelector('.icon');
    if(open&&!reduce.matches)glyph.animate([{translate:'0 0'},{translate:'0 -2px'},{translate:'0 0'}],{duration:260,easing:'ease-out'});
  });
}
renderPermission();
// Click with a mouse, tap on a touch screen.
const coarsePointer=matchMedia('(hover: none) and (pointer: coarse)');
function refreshWidgetsIntro(){document.querySelector('#widgets-intro').textContent=t(coarsePointer.matches?'v12.widgetsIntro':'v12.widgetsIntroClick');}
coarsePointer.addEventListener('change',refreshWidgetsIntro);
refreshWidgetsIntro();
const installGuides = {
  en: 'https://github.com/MineiToshio/cala-taskbar/blob/HEAD/README.md#option-2-download-the-file',
  es: 'https://github.com/MineiToshio/cala-taskbar/blob/HEAD/README.es.md#opción-2-descargando-el-archivo'
};
const copyStatus = document.querySelector('#copy-status');
const manualCopy = document.querySelector('[data-manual-copy]');
const manualUrl = manualCopy.querySelector('input');
function fallbackCopy(value) {
  const before = document.activeElement;
  const field = document.createElement('textarea');
  field.className = 'clipboard-fallback';
  field.value = value;
  field.readOnly = true;
  field.tabIndex = -1;
  document.body.append(field);
  try {
    field.select();
    field.setSelectionRange(0, field.value.length);
    return document.execCommand('copy');
  } finally {
    field.remove();
    before?.focus({preventScroll: true});
  }
}

async function copyText(value) {
  try {
    await navigator.clipboard.writeText(value);
    return true;
  } catch {
    try { return fallbackCopy(value); } catch { return false; }
  }
}

const installCommand = document.querySelector('#install-command');
const installVersions = document.querySelector('.install-versions');
const installModern = document.getElementById('install-route-15');
const installSonoma = document.getElementById('install-route-14');
function selectInstallRoute(version) {
  document.getElementById('install-macos-' + version).checked = true;
  installModern.hidden = version !== '15';
  installSonoma.hidden = version !== '14';
}
selectInstallRoute('15');
for (const heading of document.querySelectorAll('.install-fallback')) heading.hidden = true;
installVersions.hidden = false;
installVersions.addEventListener('change', event => selectInstallRoute(event.target.value));
const commandStatus = document.querySelector('#install-copy-status');
const copyCommand = document.querySelector('[data-copy-command]');
copyCommand.hidden = false;
copyCommand.addEventListener('click', async () => {
  commandStatus.textContent = '';
  if (await copyText(installCommand.textContent)) {
    commandStatus.textContent = t('copied');
  } else {
    installCommand.focus({preventScroll: true});
    const range = document.createRange();
    range.selectNodeContents(installCommand);
    const selection = window.getSelection();
    selection.removeAllRanges();
    selection.addRange(range);
    commandStatus.textContent = t('install.copyCommandError');
  }
});

for (const link of document.querySelectorAll('[data-download]')) {
  link.addEventListener('click', event => {
    if (event.button !== 0 || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey) return;
    pageNavigate(document.getElementById('install'), {
      focus: true,
      hash: location.hash === '#install' ? undefined : 'install',
    });
  });
}

for (const button of document.querySelectorAll('[data-mobile-copy]')) {
  button.addEventListener('click', async () => {
    clearTimeout(copyTimer);
    copyStatus.textContent = '';
    const value = manualUrl.value;
    const copied = await copyText(value);
    manualCopy.hidden = copied;
    if (copied) {
      copyStatus.textContent = t('copied');
      button.classList.add('copy-confirmed');
      setTimeout(() => {
        button.classList.remove('copy-confirmed');
      }, 1200);
      copyTimer = setTimeout(() => { copyStatus.textContent = ''; }, 3500);
    } else {
      manualUrl.value = value;
      manualUrl.focus({preventScroll:true});
      manualUrl.select();
    }
  });
}
function closeManualCopy() {
  manualCopy.hidden = true;
  document.querySelector('[data-mobile-copy]').focus({preventScroll:true});
}

manualCopy.querySelector('[data-close-copy]').addEventListener('click',closeManualCopy);
manualUrl.addEventListener('copy',event => {
  if (manualUrl.selectionStart !== 0 || manualUrl.selectionEnd !== manualUrl.value.length) return;
  requestAnimationFrame(() => { if (!event.defaultPrevented) closeManualCopy(); });
});


function syncLocalizedHead() {
  const {title,description,alternates,openGraph,twitter} = localizedHead[language];
  document.title = title;
  document.head.querySelector('link[rel=canonical]').href = alternates.canonical;
  for (const [selector,content] of [
    ['name=description',description],
    ['property="og:title"',openGraph.title],
    ['property="og:description"',openGraph.description],
    ['property="og:url"',openGraph.url],
    ['property="og:locale"',openGraph.locale],
    ['property="og:locale:alternate"',openGraph.alternateLocale],
    ['name="twitter:title"',twitter.title],
    ['name="twitter:description"',twitter.description],
  ]) document.head.querySelector(`meta[${selector}]`)?.setAttribute('content',content);
  applicationData.inLanguage = language;
  applicationScript.textContent = JSON.stringify(applicationData);
}

function setLanguage(code) {
  language = code === 'es' ? 'es' : 'en';
  languageSelect.value = language;
  document.documentElement.lang = language;
  syncLocalizedHead();
  translate(document);
  commandStatus.textContent = '';
  manualUrl.value = `https://cala.pandatrack.app/${language}/`;
  for (const link of document.querySelectorAll('[data-legal-page]')) link.href = link.dataset[language + 'Href'];
  for (const link of document.querySelectorAll('[data-install-guide]')) link.href = installGuides[language];
  announce('');
  createPicker();
  applyTheme(theme,false);
  createWidgetList();
  updateWidget(currentWidget);
  renderTraySettings();
  renderPermission();
  refreshWidgetsIntro();
  refreshFeatureLabels();
  for (const scene of Object.values(displays)) {
    const menu = !scene.nativeMenu.hidden && {
      entries:scene.menuActions,target:scene.menuTarget,
      inMore:Boolean(scene.menuTarget?.closest('.more-grid')),
      focused:scene.nativeMenu.contains(document.activeElement) ? document.activeElement.dataset.menuIndex : null
    };
    const focus=document.activeElement;
    const anchor=focus?.dataset.app || focus?.dataset.face;
    const inBar=anchor && scene.nativeBar.contains(focus);
    scene.switchInput.setAttribute('aria-label',app('typeSearch'));
    scene.renderBar();
    scene.renderWindows();
    if (scene.panelId) scene.renderPanel();
    if (scene.previewApp) scene.preview(scene.previewApp);
    else scene.previewPanel.replaceChildren();
    if (!scene.panelId) scene.flyout.replaceChildren();
    if(menu) {
      let target=menu.target;
      if(menu.target?.dataset.face)target=(menu.inMore?scene.flyout:scene.nativeBar).querySelector(`[data-face="${menu.target.dataset.face}"]`);
      if(menu.target?.dataset.app)target=scene.nativeBar.querySelector(`[data-app="${menu.target.dataset.app}"]`);
      if(menu.target?.classList.contains('bar-spacer'))target=scene.nativeBar.querySelector('.bar-spacer');
      scene.showMenu(null,target,menu.entries);
      if(menu.focused!==null)scene.nativeMenu.querySelector(`[data-menu-index="${menu.focused}"]`)?.focus({preventScroll:true});
    } else if(inBar)scene.nativeBar.querySelector(`[data-app="${anchor}"]:not([hidden]),[data-face="${anchor}"]`)?.focus({preventScroll:true});
    if (scene.switchState) scene.renderSwitcher();
    if (!scene.zoneOverlay.hidden) scene.collapsePicker();
    if (scene.setupPrompt) scene.updateHint();
  }
  if(tour?.ready){
    renderTourCopy();
    placeTourCoach();
  }
}
setLanguage(language);
languageSelect.addEventListener('change',() => {
  setPreference('cala-website-language',languageSelect.value);
  setLanguage(languageSelect.value);
  history.replaceState(history.state, '', `/${language}/${location.search}${location.hash}`);
});
window.addEventListener('popstate',() => {
  const locale = location.pathname.split('/')[1];
  if ((locale === 'en' || locale === 'es') && locale !== language) setLanguage(locale);
});
let copyTimer;
for (const permission of document.querySelectorAll('.lower-switch')) {
  const consequence = document.getElementById(permission.getAttribute('aria-controls')).firstElementChild;
  permission.addEventListener('click', () => {
    const granted = permission.getAttribute('aria-checked') === 'false';
    permission.setAttribute('aria-checked', String(granted));
    consequence.hidden = granted;
    if (permission.getAttribute('aria-labelledby').endsWith('.finder')) {
      finderAllowed = granted;
      for (const scene of Object.values(displays)) if (scene.panelId === 'trash') scene.renderPanel();
    }
  });
}
const platform = navigator.userAgentData?.platform || navigator.userAgent;
const multiTouch = navigator.maxTouchPoints > 1;
const mobileApple = /iPhone|iPad|iPod/.test(navigator.userAgent);
const desktopMac = /Mac/i.test(platform) && !multiTouch && !mobileApple;
const touchDevice = multiTouch || matchMedia('(pointer:coarse)').matches;
document.querySelector('[data-mobile-copy]').hidden = desktopMac || !touchDevice;
startDisplays();
refreshFeatureLabels();
followHash(true);
