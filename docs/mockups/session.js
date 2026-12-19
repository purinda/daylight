'use strict';

const session = $('#session');
let selectedLine, clipState, profile, account, remembered, sample;
let full = false, panel = '', bounds, gesture, hideTimer, hoverTimer, sshTimer;
const initialSample = '  --lake:   #147489;';

session.innerHTML = `
    <div id="picture">
      <img draggable="false" src="alpine-dawn.png" alt="">
      <section id="editor" aria-label="Sample Linux text editor">
        <header>
          <svg class="file" viewBox="0 0 24 24" aria-hidden="true">
            <path d="M6 2h8l5 5v14H5V2h1m8 0v6h5M8 12h8M8 16h5"/>
          </svg>
          <div><strong>alpine.css</strong><small>~/Projects/atlas</small></div>
          <button id="undoLine" title="Reset sample text" aria-label="Reset sample text">
            <svg viewBox="0 0 24 24"><path d="M9 4 3 9l6 5M4 9h10a6 6 0 0 1 0 12h-4"/></svg>
          </button>
          <button id="closeEditor" title="Close editor" aria-label="Close editor">
            <svg viewBox="0 0 24 24"><path d="M5 5l14 14M19 5 5 19"/></svg>
          </button>
        </header>
        <div id="code" aria-label="Select a sample line"></div>
        <footer><span>CSS</span><span>Spaces  2</span><span>UTF-8</span><span id="line"></span></footer>
      </section>
      <button id="restoreEditor" hidden>Open Text Editor</button>
    </div>

  ${lights(true)}
  <div id="bar">
    <div class="tools">
      ${tool('keyboard','Keyboard profile','keyboard')}
      ${button('', 'clipboard', 'tool', 'id="clip" aria-label="Clipboard"')}
      ${tool('tune','Adjust sharpening','sharpen')}
      ${tool('pointer','Release input (⌃⌥Esc)','input')}
    </div>
    <div class="tools">
      ${tool('stats','Session statistics','stats')}
      ${tool('expand','Full screen','full')}
      ${tool('power','Disconnect and leave the desktop running','disconnect')}
      ${tool('more','Session controls','overflow')}
    </div>
  </div>
  <button type="button" id="handle" aria-label="Show session controls" aria-expanded="false"></button>
  <section id="popover" class="panel" hidden></section>
  <aside id="metrics" class="panel" hidden></aside>
  <button id="capture" class="panel" hidden></button>`;
const bar = $('#bar'), handle = $('#handle'), pop = $('#popover'), metrics = $('#metrics');
const command = name => $('[data-action="' + name + '"]', bar);

const lines = [
  '<span class="comment">/* Alpine dawn */</span>',
  '<span class="selector">:root</span> {',
  ...[['sky','#ffad82'],['sun','#ffe196'],['lake','#25838c'],['pine','#16494d']].map(([name, hex]) =>
    '  <span class="property">--' + name + '</span>:   <i class="swatch" style="background:' +
    hex + '"></i><span class="value">' + hex + '</span>;'),
  '}', '',
  '<span class="selector">.horizon</span> {',
  '  <span class="property">background</span>: <span class="function">linear-gradient</span>(',
  '    <span class="function">var</span>(<span class="property">--sky</span>) <span class="value">0%</span>,',
  '    <span class="function">var</span>(<span class="property">--sun</span>) <span class="value">55%</span>,',
  '    <span class="function">var</span>(<span class="property">--lake</span>) <span class="value">100%</span>',
  '  );', '}'
];

function selectLine(index) {
  selectedLine = index;
  all('#code button').forEach((button, i) => button.setAttribute('aria-pressed', i === selectedLine));
  element('line').textContent = 'Ln ' + (index + 1) + ', Col ' + (element('code').children[index].textContent.length + 1);
}
function resetEditor() {
  element('code').replaceChildren(...lines.map((html, i) => {
    const button = document.createElement('button');
    button.innerHTML = '<span class="source">' + html + '</span>';
    button.dataset.line = i + 1;
    button.setAttribute('aria-label', 'Select line ' + (i + 1));
    button.onclick = () => selectLine(i);
    return button;
  }));
  selectLine(4);
}

$('#undoLine').onclick = () => { resetEditor(); notice('Sample text restored'); };
function showEditor(open) { $('#editor').hidden = !open; $('#restoreEditor').hidden = open; }
$('#closeEditor').onclick = () => showEditor(false);
$('#restoreEditor').onclick = () => showEditor(true);

function ratio() {
  const {width, height} = pictureMode(selected);
  return width / height;
}
function fitDesktop() {
  const aspect = ratio();
  const w = Math.min(1320, innerWidth * .934, (stage.clientHeight - 46) * aspect);
  const h = w / aspect;
  bounds = {x: (innerWidth - w) / 2, y: (stage.clientHeight - h) / 2, w, h};
  layout();
}
function layout() {
  const {x,y,w,h} = full ? {x:0, y:0, w:innerWidth, h:innerHeight} : bounds;
  Object.assign(session.style, {left:x+'px', top:y+'px', width:w+'px', height:h+'px'});
  const target = ratio();
  const streamWidth = Math.max(1280, 720 * target), streamHeight = Math.max(720, 1280 / target);
  $('#picture').style.width = streamWidth + 'px';
  $('#picture').style.height = streamHeight + 'px';
  session.style.setProperty('--scale', Math.min(w/streamWidth, h/streamHeight));
  session.classList.toggle('compact', w < (full ? 316 : 484));
  session.classList.toggle('full', full);
  if (panel) positionPanel();
}
function openSession(scene) {
  const daylight = scene === 'sharing';
  showWindow(daylight ? 'sharing' : 'desktop');
  if (daylight) startSharingClient();
  $('#editor').setAttribute('aria-label', daylight ? 'Sample Mac text editor' : 'Sample Linux text editor');
  selected ||= computer('Studio', 'studio.local', true);
  profile = 'Editor';
  sample = initialSample;
  remembered = !!selected.account;
  account = selected.account || 'alex';
  clipState = remembered ? 'ready' : 'off';
  full = false;
  fitDesktop();
  showEditor(true);
  resetEditor();
  updateTools();
  capture(true);
  reveal();
  if (!params.has('capture') && scene === 'desktop') scheduleHide(1700);
  if (['stats','debug'].includes(scene)) setStats(true);
  if (['one-way','unavailable','two-way'].includes(scene)) previewClipboard(scene);
}
function resetSession() {
  resetSharingClient();
  clearTimeout(sshTimer);
  full = false;
  session.classList.remove('full');
  gesture = null;
  dismiss();
  hide();
  metrics.hidden = true;
}
function reveal() {
  clearTimeout(hideTimer);
  clearTimeout(hoverTimer);
  session.classList.add('revealed');
  handle.setAttribute('aria-expanded','true');
  bar.inert = false;
}
function hide() {
  clearTimeout(hideTimer);
  clearTimeout(hoverTimer);
  if (panel || gesture) return;
  session.classList.remove('revealed');
  handle.setAttribute('aria-expanded','false');
  bar.inert = true;
}
function scheduleHide(delay = 450) {
  clearTimeout(hideTimer);
  hideTimer = setTimeout(() => {
    if (!bar.matches(':hover') && !handle.matches(':hover') && !bar.querySelector(':focus-visible')) hide();
  }, delay);
}
handle.onpointerenter = () => {
  clearTimeout(hideTimer);
  if (!gesture) hoverTimer = setTimeout(reveal, 500);
};
handle.onpointerleave = () => { clearTimeout(hoverTimer); scheduleHide(); };
handle.onclick = event => {
  reveal();
  if (!event.detail) (session.classList.contains('compact') ? $('#clip') : command('keyboard')).focus({preventScroll:true});
  scheduleHide();
};
bar.onpointerenter = reveal;
bar.onpointerleave = bar.onfocusout = () => scheduleHide();
session.onpointermove = event => { if (gesture) updateGesture(event); };
session.onpointerdown = event => {
  if (!event.target.closest('#popover,#bar,#handle')) dismiss();
  if (event.target.closest('#picture,#capture')) { capture(true); hide(); }
  if (full || event.button !== 0 || !(event.target.dataset.edge || event.target === handle)) return;
  clearTimeout(hoverTimer);
  gesture = { x: event.clientX, y: event.clientY, edge: event.target.dataset.edge, start: bounds, moving: false };
  event.target.setPointerCapture(event.pointerId);
};
function updateGesture(event) {
  const { start, edge } = gesture;
  const dx = event.clientX - gesture.x, dy = event.clientY - gesture.y;
  if (!gesture.moving && Math.hypot(dx, dy) < 4) return;
  gesture.moving = true;
  if (edge) {
    const { x, y, w, h } = start;
    const west = edge.includes('w'), north = edge.includes('n');
    const maxW = west ? x + w : innerWidth - x;
    const maxH = north ? y + h : stage.clientHeight - y;
    const dw = (west ? -dx : dx), dh = (north ? -dy : dy) * ratio();
    const change = edge.length === 2 ? (Math.abs(dw) > Math.abs(dh) ? dw : dh) :
      (edge === 'n' || edge === 's' ? dh : dw);
    const newW = clamp(w + change, 460, Math.min(maxW, maxH * ratio()));
    const newH = newW * (1 / ratio());
    bounds = { x: west ? x + w - newW : x, y: north ? y + h - newH : y, w: newW, h: newH };
  } else {
    document.body.classList.add('dragging');
    const snap = (n, max) => n < 10 ? 0 : n > max - 10 ? max : n;
    bounds = { ...start, x: snap(start.x + dx, innerWidth - start.w),
      y: snap(start.y + dy, stage.clientHeight - start.h) };
  }
  layout();
}
function endGesture(event) {
  if (!gesture) return;
  if (gesture.moving && event.type === 'pointerup') {
    // Suppress just the synthetic click at the end of a drag.
    const target = event.target;
    const suppress = e => e.stopImmediatePropagation();
    target.addEventListener('click', suppress, { capture: true, once: true });
    setTimeout(() => target.removeEventListener('click', suppress, true), 0);
  }
  gesture = null;
  document.body.classList.remove('dragging');
  scheduleHide();
}
session.onpointerup = session.onpointercancel = endGesture;
for (const edge of ['n','e','s','w','nw','ne','sw','se']) {
  const grip = document.createElement('div');
  grip.className = 'edge ' + edge + (edge.length === 2 ? ' corner' : '');
  grip.dataset.edge = edge;
  session.append(grip);
}


function positionPanel() {
  const anchor = command(panel);
  const actual = anchor?.offsetWidth ? anchor : command('overflow');
  const middle = actual.getBoundingClientRect().left - session.getBoundingClientRect().left + actual.offsetWidth / 2;
  const left = clamp(middle - pop.offsetWidth / 2, 6, session.clientWidth - pop.offsetWidth - 6);
  pop.style.left = left + 'px';
  pop.style.setProperty('--arrow', middle - left + 'px');
}
function dismiss() {
  if (panel) command(panel)?.setAttribute('aria-expanded','false');
  panel = '';
  pop.hidden = true;
  pop.replaceChildren();
  scheduleHide();
}
function popover(name, html) {
  dismiss();
  reveal();
  panel = name;
  command(name).setAttribute('aria-expanded','true');
  pop.className = 'panel ' + name;
  pop.innerHTML = html;
  pop.hidden = false;
  positionPanel();
}
function capture(on) {
  const readOnly = !!clientShare?.saved && !host.grants.input;
  if (readOnly) on = false;
  $('#capture').hidden = on;
  $('#capture').textContent = readOnly ? 'View only · Input is off on Harbor' : 'Click to control ' + selected.name;
  command('input').disabled = readOnly;
  command('input').title = readOnly ? 'View only' : on ? 'Release input (⌃⌥Esc)' : 'Capture input';
  command('input').setAttribute('aria-label', command('input').title);
  command('input').setAttribute('aria-pressed', !on);
}
function updateTools() {
  command('keyboard').innerHTML = icon(profile === 'Editor' ? 'keyboard' : 'terminal');
  command('keyboard').title = 'Keyboard profile · ' + profile;
  const clip = $('#clip');
  const out = clientShare ? clientCan('send') : clipState === 'ready' || selected.paste;
  const back = clientShare ? clientCan('receive') : clipState === 'ready';
  const arrow = (enabled, back) => `<svg width="13" height="9" viewBox="0 0 13 9" class="${enabled ? 'active' : ''} ${back ? 'back' : ''}"><path d="M1 4.5H12M9 1.5l3 3-3 3"/></svg>`;
  clip.innerHTML = icon('clipboard',16) + '<span>' + arrow(out,false) + arrow(back,true) +
    '</span>' + (clipState === 'issue' ? icon('alert',12) : clipState === 'busy' ? icon('clock',12) : '');
  clip.title = clientShare ? sharingTitle() : 'Mac → Linux · ' + (clipState === 'ready' ? 'Shared clipboard' : selected.paste ? 'Sunshine keys' : 'Off') +
    '\nLinux → Mac · ' + (clipState === 'ready' ? 'Shared clipboard' : 'Requires SSH') +
    (clipState === 'issue' ? '\nCouldn’t connect over SSH.' : '');
  clip.setAttribute('aria-label', clientShare ? clip.title : 'Clipboard. ' + clip.title);
  command('full').innerHTML = icon(full ? 'shrink' : 'expand');
  command('full').title = full ? 'Exit full screen' : 'Full screen';
  command('full').setAttribute('aria-label', command('full').title);
}
function setStats(show) {
  metrics.hidden = !show;
  command('stats').setAttribute('aria-pressed', show);
  if (!show) return;
  const rows = [['Resolution', pictureMode(selected).size], ['Frame rate', '60 fps'],
    ['Network round trip', selected.name === 'Atlas' ? 'Unavailable' : '4 ms']];
  metrics.innerHTML = rows.map(([label,value]) => `<div class="spread"><span>${label}</span><b>${value}</b></div>`).join('');
  if (typeof debugStats === 'function') debugStats(metrics);
}
metrics.onclick = () => { if (!metrics.classList.contains('debug')) setStats(false); };

function showClipboard() {
  const ready = clipState === 'ready', busy = clipState === 'busy', issue = clipState === 'issue';
  const on = clipState !== 'off';
  capture(false);
  const route = (toLinux, text) => `<div class="route ${toLinux ? '' : 'return'} ${ready || (toLinux && selected.paste) ? 'enabled' : ''}">
    ${icon('arrow',15)}<b>${toLinux ? 'Mac → Linux' : 'Linux → Mac'}</b>
    <span>${ready ? 'Shared clipboard' : text}</span><kbd>${toLinux ? '⌘V' : '⌘C'}</kbd></div>`;
  popover('clipboard', `<div class="spread"><h3>Clipboard</h3>${tool('close','Close','dismiss')}</div>
    <div class="directions">${route(true, selected.paste ? 'Sunshine keys' : 'Off')}${route(false,'Requires SSH')}</div>
    ${ready ? '' : `<label class="spread">Type Mac text when SSH is unavailable ${toggle('paste','Type Mac text',selected.paste)}</label>
      <p>${selected.paste ? 'Types up to 1,024 bytes of printable ASCII using US keys. Use a US layout on Linux. Tabs and line breaks need confirmation.' : '⌘C and ⌘V use the Linux clipboard while SSH is unavailable.'}</p>`}
    <div class="stackrow section">${icon('lock',14)}<b>Two-way SSH</b><p class="push truncate">${escapeHTML(selected.address)}</p></div>
    <label class="spread">Linux username ${ready || busy ? escapeHTML(account) :
      `<input id="user" value="${escapeHTML(account)}" maxlength="32" autocomplete="off">`}</label>
    ${ready ? `<div class="spread"><p>${remembered ? 'Connects automatically.' : 'Only this session.'}</p>
      ${remembered ? '' : button('Remember','remember','btn')}</div>` :
      `<p>Use the Linux desktop account with SSH key login and Python 3.8 or later.</p>
      <p>Use a trusted network. Daylight remembers the first SSH host key and blocks changes.</p>`}
    ${busy ? '<div class="stackrow"><div class="spinner"></div>Connecting…</div>' : ''}
    ${issue ? '<p class="error">Couldn’t connect. Check the Linux username, SSH server and key, then retry.</p>' : ''}
    ${!on ? '<p>Remember the username to connect automatically next time you stream this computer.</p>' : ''}
    <div class="spread">${on ? button('Disable SSH','disableSSH','btn') : button('Just Once','once','btn')}
    ${ready ? button('Get Linux Clipboard','fetch','btn') : busy ? '' :
       button(issue ? 'Retry' : 'Enable &amp; Remember', 'enableSSH','primary')}</div>
    <small>SSH supports up to 32 KiB of Unicode text. Avoid secrets. Clipboard history may retain text.</small>`);
  if ($('#paste')) $('#paste').onchange = e => { selected.paste = e.target.checked; updateTools(); showClipboard(); };
  if ($('#user')) {
    const user = $('#user');
    user.oninput = () => {
      account = user.value;
      for (const b of all('[data-action="once"],[data-action="enableSSH"]')) b.disabled = !/^[\w.-]+$/.test(account);
    };
    user.oninput();
  }
}
function previewClipboard(scene) {
  clearTimeout(sshTimer);
  clipState = {'one-way':'off', 'unavailable':'issue', 'two-way':'ready'}[scene];
  remembered = false;
  selected.account = '';
  updateTools();
  showClipboard();
}
function connectSSH(remember) {
  clipState = 'busy';
  updateTools();
  showClipboard();
  sshTimer = setTimeout(() => {
    clipState = 'ready';
    remembered = remember;
    selected.account = remember ? account : '';
    updateTools();
    if (panel === 'clipboard') showClipboard();
  }, 720);
}
function transfer(paste, manual = false) {
  const source = $('#code').children[selectedLine].firstElementChild;
  if ($('#editor').hidden) return notice('Open the sample editor first.');
  if (clientShare) return remoteShortcut(source, paste);
  if (paste) {
    if (clipState !== 'ready' && !selected.paste) return notice('Paste stays on Linux.');
    source.textContent = sample;
    selectLine(selectedLine);
    notice(clipState === 'ready' ? 'Pasted via SSH' : 'Sent text via Sunshine');
  } else if (clipState !== 'ready') notice('Copied on Linux only. Enable SSH to copy to Mac.');
  else if (!source.textContent) notice('Select a line with text.');
  else {
    sample = source.textContent;
    notice(manual ? 'Fetched sample Linux text' : 'Copied to Mac');
  }
}
function menuItems() {
  return ['Editor','Terminal'].map((name,i) => button(name + (i ? '    Ctrl+Shift+C / Ctrl+Shift+V' : '    Ctrl+C / Ctrl+V'),
    'profile','',`aria-pressed="${name === profile}" data-profile="${name}"`)).join('');
}
Object.assign(actions, {
  dismiss, keyboard: () => popover('keyboard',menuItems() + '<small>Physical Ctrl+C still interrupts.</small>'),
  profile(b) { profile = b.dataset.profile; updateTools(); dismiss(); },
  clipboard: () => clientShare ? showSharing() : showClipboard(),
  once: () => connectSSH(false),
  enableSSH: () => connectSSH(clipState !== 'issue' || remembered),
  remember() { remembered = true; selected.account = account; showClipboard(); },
  disableSSH() { clearTimeout(sshTimer); clipState = 'off'; remembered = false; selected.account = ''; updateTools(); showClipboard(); },
  fetch() { dismiss(); transfer(false,true); },
  sharpen() {
    capture(false);
    popover('sharpen',slider(selected.sharp));
    wireSlider(value => selected.sharp = value);
  },
  input() { dismiss(); capture(!$('#capture').hidden); },
  stats() { dismiss(); setStats(metrics.hidden); },
  full() { dismiss(); full = !full; updateTools(); layout(); hide(); },
  overflow() {
    popover('overflow',menuItems() + button($('#capture').hidden ? 'Release Input' : 'Capture Input','input') +
      button('Session Statistics','stats') + button(full ? 'Exit Full Screen' : 'Full Screen','full') +
      button('Disconnect','disconnect'));
  },
  minimize() { modal('Window minimized',`<p>${escapeHTML(selected.name)} is still connected.</p>`,
    button('Restore Window','cancel','primary'),'pending'); },
  disconnect() {
    if (clientShare?.saved) retire('waiting');
    showComputers();
  },
});
bar.addEventListener('click', e => {
  if (panel && e.target.closest('button') === command(panel)) { e.stopPropagation(); dismiss(); }
});
document.addEventListener('keydown', e => {
  if (sheet.open || session.hidden) return;
  if (e.key === 'Escape') {
    if (e.ctrlKey && e.altKey) capture(false);
    else if (panel) dismiss();
    else if (!metrics.hidden) setStats(false);
    else if (full) actions.full();
    else hide();
  }
  if (e.target.matches?.('input,select')) return;
  if (!e.metaKey && e.key.toLowerCase() === 's') actions.stats();
  if (e.metaKey && ['c','v'].includes(e.key.toLowerCase())) {
    e.preventDefault();
    if (!e.repeat && !panel && $('#capture').hidden) transfer(e.key.toLowerCase() === 'v');
  }
});
