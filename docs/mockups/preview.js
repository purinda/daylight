'use strict';

// Everything, including the clipboard examples, lives in this page.
const $ = selector => document.querySelector(selector);
const all = selector => Array.from(document.querySelectorAll(selector));
const paths = {
  display: 'M3.5 3.8h17a1.7 1.7 0 0 1 1.7 1.7v10a1.7 1.7 0 0 1-1.7 1.7h-17a1.7 1.7 0 0 1-1.7-1.7v-10a1.7 1.7 0 0 1 1.7-1.7M12 17.5V21m-4 0h8',
  laptop: 'M4 17V5q0-1 1-1h14q1 0 1 1v12M1.5 18h21l-1 1.8H2.5Z',
  server: 'M4 3h16q1 0 1 1v5q0 1-1 1H4q-1 0-1-1V4q0-1 1-1M4 14h16q1 0 1 1v5q0 1-1 1H4q-1 0-1-1v-5q0-1 1-1M6.5 6.5h.1m-.1 11h.1M15 6.5h2.5M15 17.5h2.5',
  keyboard: 'M3.2 5h17.6q2 0 2 2v10q0 2-2 2H3.2q-2 0-2-2V7q0-2 2-2M5 8.6h.12m3.35 0h.12m3.35 0h.12m3.35 0h.12m3.35 0H19M5 12h.12m3.35 0h.12m3.35 0h.12m3.35 0h.12m3.35 0H19M8.5 15.5h7',
  clipboard: 'M8.5 4H6A2 2 0 0 0 4 6v14q0 2 2 2h12q2 0 2-2V6a2 2 0 0 0-2-2h-2.5M9 6h6q.6 0 .6-.7V3q0-1-1-1H9.4q-1 0-1 1v2.3q0 .7.6.7M8 11h8l-2.1-2.1M16 16H8l2.1 2.1',
  shield: 'M12 2 3.7 5.4v5c0 5.7 3.8 9.6 8.3 11.5 4.5-1.9 8.3-5.8 8.3-11.5v-5ZM8.5 11.8l2.5 2.6 4.8-5.3',
  check: 'M5 12.5l4.5 4.4L19 7',
  circle: 'M22 12a10 10 0 1 1-20 0 10 10 0 0 1 20 0M7.6 12l3 3.1 5.7-6.2',
  plus: 'M22 12a10 10 0 1 1-20 0 10 10 0 0 1 20 0M7.5 12h9M12 7.5v9',
  gear: 'M10 2h4l.6 2.5 2 .9 2.2-1.3 2.6 2.8-1.2 2.2.8 2 2 .5v3l-2.6.6-.8 1.8 1.1 2-2.8 2.4-2-1.1-1.9.6-.6 2h-3.3l-.6-2.4-2-.9-2 1.1L3 18.1l1.2-2-1-2-2.3-.7.1-3.3 2.5-.5.9-1.9-1-2.2L6 3l2.1 1.3L10 3.6ZM15.5 12a3.5 3.5 0 1 0-7 0 3.5 3.5 0 0 0 7 0',
  more: 'M5 12h.05M12 12h.05M19 12h.05',
  choose: 'M6 9l6-6 6 6M6 15l6 6 6-6',
  return: 'M20 5v7q0 2-2 2H4m6-6-6 6 6 6',
  back: 'M15.5 4 7.5 12l8 8',
  down: 'M4 8l8 8 8-8',
  speaker: 'M2 9h4l5-4.8v15.6L6 15H2ZM15 8a5.5 5.5 0 0 1 0 8M18.5 4.7a10 10 0 0 1 0 14.6',
  muted: 'M2 9h4l5-4.8v15.6L6 15H2ZM16 9l6 6m-6 0 6-6',
  stats: 'M2 19V5q0-2 2-2h16q2 0 2 2v14q0 2-2 2H4q-2 0-2-2ZM6.5 16v-4M12 16V7m5.5 9v-6',
  fit: 'M3 9V4h5m8 0h5v5M3 15v5h5m8 0h5v-5M7 8h10v8H7z',
  pointer: 'M4 2.5 20 13l-7 .6 4 6-3 2-4-6L6 21Z',
  power: 'M12 2v9m-5-6a9 9 0 1 0 10 0',
  wifi: 'M2 8Q12-.3 22 8M5.5 12Q12 6.3 18.5 12M9 16q3-2.8 6 0M11.7 19.5h.6',
  new: 'M12 21H4V3h10l4 4v4M13 3v5h5M18 14v8m-4-4h8',
  file: 'M5 3h9l5 5v13H5zM14 3v6h5M9 13h6M9 17h5',
  menu: 'M4 5h16M4 12h16M4 19h16',
  folder: 'M2 6q0-2 2-2h5l3 3h8q2 0 2 2v9q0 2-2 2H4q-2 0-2-2ZM3 10h18',
  close: 'M5 5l14 14M19 5 5 19',
  gauge: 'M4 19a10 10 0 1 1 16 0ZM12 14l4.5-5M12 6v1M6 12h1m10 0h1M8 8l.7.7M13.5 14a1.5 1.5 0 1 1-3 0 1.5 1.5 0 1 1 3 0',
};
const icon = name => `<svg class="icon" aria-hidden="true" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="${name==='more'?3.2:1.7}" stroke-linecap="round" stroke-linejoin="round"><path d="${paths[name]}"/></svg>`;
all('[data-icon]').forEach(el => el.innerHTML = icon(el.dataset.icon));

const hosts = [
  {name:'Studio', type:'display', online:true},
  {name:'Atlas', type:'server', online:true},
  {name:'Fieldbook', type:'laptop', online:false}
];
const profiles = ['Editor','Terminal'];
const modes = ['1920 × 1080','2560 × 1440','3840 × 2160'];
let host = 0, profile = 0, mode = 1, shared = false, connected = false;
let muted = false, released = false, enlarged = false, selected = 4;
let toastTimer;
const picker = $('#hosts'), session = $('#session'), inspector = $('#inspector');
const menu = $('#popup'), modal = $('dialog');
const visible = el => !el.hidden;
const action = key => $('button[data-act="'+key+'"]');
const numbered = i => i+1;

function sizeWindow() {
  const margin = enlarged ? 0 : 40;
  const scale = Math.min(enlarged ? 3 : 1, (innerWidth-margin)/$('main').offsetWidth,
    (innerHeight-margin)/$('main').offsetHeight);
  document.documentElement.style.setProperty('--scale', Math.max(.01, scale));
  $('main').style.borderRadius = enlarged ? '0' : '';
}
window.addEventListener('resize', sizeWindow);

function refresh() {
  const current = hosts[host];
  session.hidden = !connected;
  picker.hidden = connected;
  $('#name').textContent = $('#connectedName').textContent = current.name;
  $('#address').innerHTML = `<i class="dot ${current.online?'online':''}"></i>${current.online?'Online':'Offline'}<em>·</em>`;
  $('#address').append(current.name.toLowerCase().replace(/[^a-z0-9]+/g,'-')+'.local');
  $('#computers').replaceChildren(...hosts.map((item,i)=>{
    const b=document.createElement('button');
    b.innerHTML = icon(item.type);
    b.append(item.name);
    b.insertAdjacentHTML('beforeend', `<i class="dot ${item.online?'online':''}" role="img" aria-label="${item.online?'Online':'Offline'}"></i>`);
    b.setAttribute('aria-pressed', i===host);
    b.onclick = ()=>{ if(host!==i) shared=false; host=i; refresh(); };
    return b;
  }));
  $('#connect').disabled = !current.online;
  $('#mode').textContent = modes[mode]+' · 60 fps';
  all('.profile').forEach(el=> el.textContent = profiles[profile]);
  action('share').setAttribute('aria-checked',shared);
  action('clipboard').classList.toggle('on',shared);
  $('#shareText').textContent = shared?'Shared Clipboard':'Clipboard Off';
  action('stats').setAttribute('aria-expanded', visible(inspector));
  action('audio').innerHTML=icon(muted?'muted':'speaker');
  action('audio').title = muted?'Unmute audio':'Mute audio';
  action('audio').setAttribute('aria-label',action('audio').title);
  $('#recapture').hidden = !released;
  action('release').setAttribute('aria-pressed',released);
  sizeWindow();
}

function dismissToast() { clearTimeout(toastTimer); $('#toast').hidden=true; }
function toast(label) {
  dismissToast();
  $('#toast').innerHTML=icon('circle');
  $('#toast').append(label);
  $('#toast').hidden=false;
  toastTimer=setTimeout(dismissToast,3000);
}

const colours = [['sky','#ffad82'],['sun','#ffe196'],['lake','#25838c'],['pine','#16494d']];
const lines = [
  '<span class="comment">/* Alpine dawn */</span>',
  '<span class="selector">:root</span> {',
  ...colours.map(([name,hex])=> `  <span class="prop">--${name}</span>:${' '.repeat(5-name.length)}<i class="swatch" style="background:${hex}"></i><span class="val">${hex}</span>;`),
  '}', '',
  '<span class="selector">.horizon</span> {',
  '  <span class="prop">background</span>: <span class="fn">linear-gradient</span>(<span class="val">180deg</span>,',
  '    <span class="fn">var</span>(<span class="prop">--sky</span>) <span class="val">0%</span>,',
  '    <span class="fn">var</span>(<span class="prop">--sun</span>) <span class="val">55%</span>,',
  '    <span class="fn">var</span>(<span class="prop">--lake</span>) <span class="val">100%</span>',
  '  );',
  '}'
];
function selectLine(i) {
  selected = i;
  all('#code button').forEach((el,n)=>el.classList.toggle('sel',i===n));
  $('#line').textContent='Ln '+numbered(i)+', Col '+numbered($('#code').children[i].textContent.length);
}
$('#code').replaceChildren(...lines.map((text,i)=>{
  const b=document.createElement('button');
  b.dataset.num=numbered(i);
  b.innerHTML=`<span class="source">${text}</span>`;
  b.setAttribute('aria-label','Select line '+numbered(i));
  b.onclick=()=>releaseOrSelect(i);
  return b;
}));
selectLine(selected);


// A fixed, illustrative series. Derive the headline values from the plotted samples.
function drawChart() {
  const samples = [11,11.7,11.2,12.3,12,12.7,11.7,12.5,13.4,14.1,13.2,11.9,12.2,11.1,12.7,16.4,17.3,13.9,12.3,12.1,11.3,11.8,13.8,12.4,11.7,12.3,12.8,11.4,10.9,12.4,11.8,12.8,13.4,13,14.7,18.2,15,14.3,12.4,12.9,12.3,12.1,11.7,12.7,11.1,11.3,10.6,11.9,12.3,12.8,11.6,13.2,14.5,13.6,12.8,13.4,12.7,12,12.4,12.2,12.8];
  const sorted = samples.slice().sort((a,b)=>a-b);
  const mid = sorted[Math.floor(sorted.length/2)];
  $('#median').textContent=mid.toFixed(1);
  $('#p95').textContent=sorted[Math.ceil(sorted.length*.95)-1].toFixed(1);
  const points = samples.map((y,i)=>[24+i*4.5,87-(y-8)*6.5]);
  const trace = 'M'+points.join(' L');
  $('#plot').innerHTML=`<defs><linearGradient id="fade" x2="0" y2="1"><stop stop-color="#0a84ff" stop-opacity=".34"/><stop offset="1" stop-color="#0a84ff" stop-opacity=".025"/></linearGradient></defs>
    ${[20,16,12,8].map((v,i)=>`<path d="M24 ${9+i*26}h270" stroke="#536073" stroke-opacity=".19" stroke-width=".7" stroke-dasharray="${i===3?'0':'3 3'}"/><text x="0" y="${13+i*26}">${v}</text>`).join('')}
    <path d="${trace} V87H24Z" fill="url(#fade)"/>
    <path d="${trace}" fill="none" stroke="#087bf3" stroke-width="2" stroke-linejoin="round"/>
    <circle cx="294" cy="${points[60][1]}" r="3.7" fill="#087bf3" stroke="white" stroke-width="1.4"/>
    <text x="24" y="106">−30 s</text><text x="159" y="106" text-anchor="middle">−15 s</text><text x="294" y="106" text-anchor="end">Now</text>`;
  const stages = [['Decode queue',.7],['Decode',3.1],['Render queue',1.4],['Presentation',7.2]];
  $('#breakdown').innerHTML=stages.map(([label,ms])=>`<div><label>${label}</label><i style="--portion:${ms/8*100}%"></i><span>${ms.toFixed(1)} ms</span></div>`).join('');
}
drawChart();
refresh();


// Pop-ups are anchored inside the simulated window, even when scaled to fit.
let anchor;
function closeMenu(returnFocus=false) {
  if (menu.hidden) return;
  menu.hidden = true;
  if (returnFocus) anchor.focus({preventScroll:true});
}
function popup(button, items, hint='') {
  closeMenu();
  anchor=button;
  menu.replaceChildren();
  if (hint) {
    const description=document.createElement('small');
    description.textContent=hint;
    menu.append(description);
  }
  for (const [title,callback,checked] of items) {
    const option=document.createElement('button');
    option.textContent=title;
    if (checked) option.insertAdjacentHTML('beforeend',icon('check'));
    option.onclick=()=>{closeMenu(true);callback();};
    menu.append(option);
  }
  menu.hidden=false;
  const base=$('main').getBoundingClientRect();
  const rect=button.getBoundingClientRect();
  const factor=base.width/$('main').offsetWidth;
  const right=(rect.right-base.left)/factor;
  const below=(rect.bottom-base.top)/factor+5;
  const left=Math.min(right-menu.offsetWidth,$('main').offsetWidth-menu.offsetWidth-10);
  menu.style.left=Math.max(10,left)+'px';
  menu.style.top=(below+menu.offsetHeight<base.height/factor-10?below:(rect.top-base.top)/factor-menu.offsetHeight-5)+'px';
  menu.querySelector('button').focus({preventScroll:true});
}
document.addEventListener('pointerdown',e=>{
  if (!menu.contains(e.target) && !anchor?.contains(e.target)) closeMenu();
});
function sheet(title,content,confirm='',accept=()=>{}) {
  $('#modalTitle').textContent=title;
  $('#content').innerHTML=content;
  $('dialog button[value=close]').hidden=!confirm;
  $('dialog button[value=ok]').textContent=confirm||'Done';
  modal.returnValue='';
  modal.onclose=()=>{ if (modal.returnValue==='ok') accept(); };
  modal.showModal();
}
function enterSession() {
  if (!hosts[host].online) return;
  connected=true;
  $('#editor').hidden=false;
  $('#reopen').hidden=true;
  inspector.hidden=true;
  selectLine(4);
  refresh();
  action('back').focus({preventScroll:true});
}
function disconnect() {
  closeMenu(); dismissToast();
  shared=connected=enlarged=released=muted=false;
  localCopy='';
  inspector.hidden=true;
  resetEditor();
  refresh();
  $('#connect').focus({preventScroll:true});
}
function stats() {
  dismissToast();
  inspector.hidden=!inspector.hidden;
  refresh();
  if (!visible(inspector)) action('stats').focus({preventScroll:true});
}
const originalLines = $('#code').innerHTML;
const codeRows = () => all('#code button');
function resetEditor() {
  $('.filename b').textContent='alpine.css';
  $('.filename small').textContent='~/Projects/atlas';
  $('#code').innerHTML=originalLines;
  codeRows().forEach((el,i)=>el.onclick=()=>releaseOrSelect(i));
  selectLine(4);
}
function releaseOrSelect(i) {
  if (released) {released=false; refresh();} else selectLine(i);
}
let localCopy='';
function copyExample() {
  if (released || $('#editor').hidden) return;
  localCopy=codeRows()[selected].innerHTML;
  toast(shared?'Copied to Mac':'Copied on Linux');
}
function pasteExample(fromMac) {
  if (released || $('#editor').hidden) return;
  const sample='<span class="source">  <span class="prop">--lake</span>: <i class="swatch" style="background:#188996"></i><span class="val">#188996</span>;</span>';
  if (!fromMac && !localCopy) {toast('Linux clipboard empty');return;}
  codeRows()[selected].innerHTML=fromMac?sample:localCopy;
  selectLine(selected);
  toast(fromMac?'Pasted from Mac':'Pasted on Linux');
}
function clipboardMenu(button) {
  const items=[];
  if (!released && !$('#editor').hidden) {
    items.push([shared?'Copy to Mac    ⌘C':'Copy on Linux    ⌘C',copyExample]);
    if (shared) items.push(['Paste from Mac    ⌘V',()=>pasteExample(true)]);
    items.push(['Paste Linux Clipboard',()=>pasteExample(false)]);
  }
  items.push([shared?'Turn Sharing Off':'Share for This Session',()=>{
    shared=!shared; refresh(); toast(shared?'Clipboard shared both ways':'Clipboard sharing off');
  }]);
  popup(button,items,shared?'Mac ↔ Linux · This session only. Paste from Mac uses a sample colour.':'Sharing is off. Only fictional clipboard data is used in this preview.');
}

const actions = {
  display: b=>popup(b,modes.map((m,i)=>[m+' · 60 fps',()=>{mode=i; refresh();},mode===i]),'Preferred stream mode'),
  profile: b=>popup(b,profiles.map((p,i)=>[p,()=>{profile=i; refresh();},profile===i]),'Terminal maps ⌘C and ⌘V to Ctrl+Shift+C and Ctrl+Shift+V.'),
  share: ()=> { shared=!shared; refresh(); },
  connect: enterSession, back: disconnect, stats,
  clipboard: clipboardMenu,
  audio: ()=>{muted=!muted;refresh();toast(muted?'Audio muted':'Audio on');},
  fit: b=>popup(b,[['Fit to Window',()=>{enlarged=false;sizeWindow();},!enlarged],
    ['Fill Browser',()=>{enlarged=true;sizeWindow();},enlarged]],modes[mode]+' · 60 fps requested'),
  release: ()=> {dismissToast();released=!released;refresh();},
  info: ()=>sheet('Computer details',`<p>Paired with a Linux desktop running Sunshine. The illustration is saved artwork.</p><p>Display request · ${modes[mode]} at 60 fps</p><p>Shared Clipboard · ${shared?'Both ways for this session':'Off'}</p>`),
  settings: ()=>sheet('Settings',`<label>Keyboard profile <select id="defaultProfile"><option>Editor</option><option>Terminal</option></select></label>
    <p>Shared Clipboard starts off for every session. This preview uses sample data only.</p>`,'Apply',()=>{profile=$('#defaultProfile').selectedIndex;refresh();}),
  add: ()=>sheet('Add Computer','<p>Give a simulated Linux desktop a name. It stays here until you reload the preview.</p><input id="newHost" aria-label="Computer name" required maxlength="16" placeholder="Computer name" autocomplete="off">','Add',()=>{
    hosts.push({name:$('#newHost').value.trim()||'Desktop',type:'display',online:true});
    host=hosts.length-1; shared=false;refresh();
  }),
  benchmark: ()=>sheet('Run Benchmark','<p>Preview a 30-second warm-up and two-minute Daylight run. The sample finishes instantly.</p><p>H.264 · 1920 × 1080 · 60 fps</p>','Preview Result',()=>{
    sheet('Sample result','<p>60 fps presented · 0 dropped frames</p><p>Client video delay<br>12.4 ms median · 15.0 ms p95</p><small>Illustrative data only. No benchmark ran.</small>');
  }),
  open: b=>popup(b,[['alpine.css',resetEditor]],'Sample document'),
  new: ()=>{
    $('.filename b').textContent='Untitled';
    $('.filename small').textContent='Draft';
    codeRows().forEach(el=>el.innerHTML='<span class="source"></span>');
    selectLine(0);
  },
  save: ()=>toast('Saved in preview'),
  editorMenu: b=>popup(b,[['Copy selection',copyExample],['Paste',()=>pasteExample(shared)],['Reset document',resetEditor]]),
  hideEditor: ()=>{$('#editor').hidden=true;$('#reopen').hidden=false;dismissToast();},
  reopen: ()=>{$('#editor').hidden=false;$('#reopen').hidden=true;}
};

all('[data-act]').forEach(button=>button.onclick=()=>{
  if (visible(menu) && anchor===button) return closeMenu(true);
  closeMenu();
  actions[button.dataset.act](button);
  if (button.dataset.act==='settings') $('#defaultProfile').selectedIndex=profile;
});
document.addEventListener('keydown',e=>{
  if(modal.open) return;
  if(visible(menu)) {
    const entries=all('#popup button');
    const index=entries.indexOf(document.activeElement);
    if(e.key==='Escape') closeMenu(true);
    else if(e.key==='ArrowUp'||e.key==='ArrowDown') {
      entries[(index+(e.key==='ArrowUp'?-1:1)+entries.length)%entries.length].focus({preventScroll:true});
      e.preventDefault();
    } else if(e.key==='Tab') closeMenu();
    return;
  }
  if(e.key==='Escape') {
    if(e.ctrlKey && e.altKey && connected) actions.release();
    else if(visible(inspector)) stats();
    else if(enlarged) {enlarged=false;sizeWindow();}
    else if(connected) disconnect();
  } else if(!connected && e.key==='Enter' && !e.target.closest('button')) enterSession();
  else if(connected && !e.metaKey && !e.ctrlKey && e.key.toLowerCase()==='s') stats();
  else if(connected && (e.metaKey||e.ctrlKey) && ['c','v'].includes(e.key.toLowerCase())) {
    e.preventDefault();
    if(!e.repeat) e.key.toLowerCase()==='c'?copyExample():pasteExample(shared);
  }
});
