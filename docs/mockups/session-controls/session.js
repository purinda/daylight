'use strict';

// This preview only moves sample strings between variables in this page.
const $ = id => document.getElementById(id);
const all = selector => [...document.querySelectorAll(selector)];
const clamp = (value, low, high) => Math.max(low, Math.min(value, high));
const session = $('session'), bar = $('bar'), handle = $('handle');
const clip = $('clip'), profile = $('profile'), tip = $('tip');
const panelFor = new Map([[clip, $('clipboard')], [profile, $('profiles')]]);
const states = {
  off: {
    incoming: 'Requires SSH', action: 'Set Up SSH…',
    detail: '⌘V sends Mac text through Sunshine. Enable SSH to copy Linux text back to this Mac.',
    help: 'Mac → Linux via Sunshine (⌘V)\nLinux → Mac requires SSH.'
  },
  issue: {
    incoming: 'Unavailable', action: 'Retry',
    detail: 'Check that SSH is running on Studio.',
    help: 'Mac → Linux via Sunshine (⌘V)\nLinux → Mac unavailable. Studio refused the SSH connection.'
  },
  ready: {
    incoming: '⌘C via SSH', action: 'Get Linux Clipboard',
    detail: 'SSH is connected to Studio for this session. Use ⌘C and ⌘V to transfer plain text.',
    help: 'Mac → Linux via SSH (⌘V)\nLinux → Mac via SSH (⌘C)'
  }
};
let state = 'off', full = false, anchor = null, bounds;
let hideTimer, hoverTimer, tipTimer, toastTimer, leaveTimer, gesture;
const initialSample = '  --lake:   #147489;';
let sample = initialSample, selected = 4, settingUp = false;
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
  selected = index;
  all('#code button').forEach((button, i) => button.setAttribute('aria-pressed', i === selected));
  $('line').textContent = 'Ln ' + (index + 1) + ', Col ' + ($('code').children[index].textContent.length + 1);
}
function resetEditor() {
  $('code').replaceChildren(...lines.map((html, i) => {
    const button = document.createElement('button');
    button.innerHTML = '<span class="source">' + html + '</span>';
    button.dataset.line = i + 1;
    button.setAttribute('aria-label', 'Select line ' + (i + 1));
    button.onclick = () => selectLine(i);
    return button;
  }));
  selectLine(4);
}
function notice(message) {
  clearTimeout(toastTimer);
  $('toast').textContent = message;
  $('toast').hidden = false;
  toastTimer = setTimeout(() => $('toast').hidden = true, 2200);
}
function transfer(paste, manual = false) {
  const source = $('code').children[selected].firstElementChild;
  if ($('editor').hidden) return notice('Open the sample editor first.');
  if (paste) {
    source.textContent = sample;
    selectLine(selected);
    notice(state === 'ready' ? 'Pasted via SSH' : 'Sent text via Sunshine');
  } else if (state !== 'ready') {
    notice('Copied on Linux only. Enable SSH to copy to Mac.');
  } else if (!source.textContent) {
    notice('Select a line with text.');
  } else {
    sample = source.textContent;
    notice(manual ? 'Fetched sample Linux text' : 'Copied to Mac');
  }
}
$('undoLine').onclick = () => { resetEditor(); notice('Sample text restored'); };
$('closeEditor').onclick = () => { $('editor').hidden = true; $('restoreEditor').hidden = false; };
$('restoreEditor').onclick = () => { $('editor').hidden = false; $('restoreEditor').hidden = true; };

// Keep a constant 16:9 image behind both the compact and expanded controls.
const availableHeight = () => innerHeight - ($('demo').hidden && !session.hidden ? 0 : 53);
function fitWindow() {
  const w = Math.min(1360, innerWidth - Math.min(96, innerWidth * .07), Math.max(0, availableHeight() - 40) * 16 / 9);
  const h = Math.min(availableHeight(), Math.max(290, w * 9 / 16));
  bounds = { x: (innerWidth - w) / 2, y: (availableHeight() - h) / 2, w, h };
  layout();
}
function layout() {
  const { x, y, w, h } = full ? { x: 0, y: 0, w: innerWidth, h: innerHeight } : bounds;
  Object.assign(session.style, { left: x + 'px', top: y + 'px', width: w + 'px', height: h + 'px' });
  session.style.setProperty('--scale', Math.min(w / 1280, h / 720));
  session.classList.toggle('compact', w < 640);
  if (anchor) position(panelFor.get(anchor), anchor);
}
function position(element, button) {
  const center = button.getBoundingClientRect().left - session.getBoundingClientRect().left + button.offsetWidth / 2;
  const left = clamp(center - element.offsetWidth / 2, 8, session.clientWidth - element.offsetWidth - 8);
  element.style.left = left + 'px';
  element.style.setProperty('--tail', (center - left) + 'px');
}
function toggleFull() {
  dismiss();
  full = !full;
  session.classList.toggle('full', full);
  $('full').setAttribute('aria-label', full ? 'Exit Full Screen' : 'Enter Full Screen');
  $('full').firstElementChild.firstElementChild.setAttribute('href', full ? '#contract' : '#expand');
  handle.setAttribute('aria-label', full ? 'Show session controls' : 'Show session controls. Drag to move the window.');
  layout();
  hide();
}
window.addEventListener('resize', fitWindow);
$('zoom').onclick = $('full').onclick = toggleFull;

function cancelTip() { clearTimeout(tipTimer); tip.hidden = true; }
function reveal() {
  clearTimeout(hideTimer);
  hideTimer = null;
  clearTimeout(hoverTimer);
  hoverTimer = null;
  bar.hidden = false;
  handle.hidden = true;
}
function hide() {
  clearTimeout(hideTimer);
  hideTimer = null;
  clearTimeout(hoverTimer);
  hoverTimer = null;
  if (anchor || gesture) return;
  cancelTip();
  bar.hidden = true;
  handle.hidden = false;
}
function scheduleHide(delay = 650) {
  clearTimeout(hideTimer);
  hideTimer = setTimeout(() => {
    hideTimer = null;
    if (!bar.matches(':hover') && !session.querySelector('.edge.n:hover') &&
        !bar.querySelector(':focus-visible')) hide();
  }, delay);
}
function dismiss(focus = false) {
  if (!anchor) return;
  panelFor.get(anchor).hidden = true;
  anchor.setAttribute('aria-expanded', 'false');
  if (focus) anchor.focus({preventScroll:true});
  anchor = null;
  if (settingUp) showState(state);
  scheduleHide();
}
function openPanel(button) {
  dismiss();
  cancelTip();
  reveal();
  setStats(false);
  anchor = button;
  const panel = panelFor.get(button);
  panel.hidden = false;
  button.setAttribute('aria-expanded', 'true');
  position(panel, button);
}
for (const button of panelFor.keys()) {
  button.onclick = () => anchor === button ? dismiss(true) : openPanel(button);
}
for (const button of all('#bar > button')) {
  button.onpointerenter = () => {
    cancelTip();
    if (anchor) return;
    tipTimer = setTimeout(() => {
      tip.textContent = button.dataset.tip || button.getAttribute('aria-label');
      tip.hidden = false;
      position(tip, button);
    }, 350);
  };
  button.onpointerleave = cancelTip;
  button.onpointerdown = cancelTip;
}
bar.onpointerenter = reveal;
bar.onpointerleave = () => scheduleHide();
bar.onfocusout = () => scheduleHide();
handle.onclick = event => {
  if (gesture) return;
  reveal();
  if (!event.detail) profile.focus({ preventScroll: true });
  scheduleHide(1800);
};
session.onpointerenter = () => clearTimeout(leaveTimer);
session.onpointerleave = () => {
  clearTimeout(hoverTimer);
  hoverTimer = null;
  if (gesture) return;
  leaveTimer = setTimeout(() => { dismiss(); hide(); }, 750);
};
session.onpointermove = event => {
  if (gesture) return updateGesture(event);
  const top = event.clientY - session.getBoundingClientRect().top;
  if (!bar.hidden) {
    if (top > bar.offsetHeight && !anchor && !hideTimer) scheduleHide();
    return;
  }
  if (top <= 6 || event.target === handle) {
    if (!hoverTimer) hoverTimer = setTimeout(reveal, 260);
  } else {
    clearTimeout(hoverTimer);
    hoverTimer = null;
  }
};
session.onpointerdown = event => {
  clearTimeout(hoverTimer);
  hoverTimer = null;
  if (anchor && !panelFor.get(anchor).contains(event.target) && !anchor.contains(event.target)) dismiss();
  if (event.target.closest('#picture') || event.target === session) {
    hide();
    if (!$('capture').hidden) {
      event.preventDefault();
      setCapture(true);
    }
  }
  const edge = event.target.dataset.edge;
  const canMove = event.target === handle || (event.target.closest('#bar') && !event.target.closest('button'));
  if (full || (!edge && !canMove) || event.button !== 0) return;
  gesture = { x: event.clientX, y: event.clientY, edge, start: bounds, moving: false };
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
    const maxH = north ? y + h : availableHeight() - y;
    const dw = (west ? -dx : dx), dh = (north ? -dy : dy) * 16 / 9;
    const change = edge.length === 2 ? (Math.abs(dw) > Math.abs(dh) ? dw : dh) :
      (edge === 'n' || edge === 's' ? dh : dw);
    const newW = clamp(w + change, 640, Math.min(maxW, maxH * 16 / 9));
    const newH = newW * 9 / 16;
    bounds = { x: west ? x + w - newW : x, y: north ? y + h - newH : y, w: newW, h: newH };
  } else {
    document.body.classList.add('dragging');
    const snap = (n, max) => n < 10 ? 0 : n > max - 10 ? max : n;
    bounds = { ...start, x: snap(start.x + dx, innerWidth - start.w),
      y: snap(start.y + dy, availableHeight() - start.h) };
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

function showState(next) {
  settingUp = false;
  state = session.dataset.state = next;
  const info = states[next];
  clip.dataset.tip = info.help;
  clip.setAttribute('aria-label', 'Clipboard. ' + info.help);
  $('outbound').textContent = next === 'ready' ? '⌘V via SSH' : '⌘V via Sunshine';
  $('inbound').textContent = info.incoming;
  $('explain').textContent = info.detail;
  $('action').textContent = info.action;
  $('disable').hidden = next === 'off';
  $('disable').textContent = 'Disable SSH';
  $('problem').hidden = next !== 'issue';
  for (const button of all('[data-mode]')) button.setAttribute('aria-pressed', button.dataset.mode === next);
  if (anchor) position(panelFor.get(anchor), anchor);
}
for (const button of all('[data-mode]')) {
  button.onclick = () => {
    clearTimeout(leaveTimer);
    showState(button.dataset.mode);
    openPanel(clip);
  };
}
$('done').onclick = () => dismiss(true);
$('disable').onclick = () => showState('off');
$('action').onclick = () => {
  if (state === 'ready') {
    dismiss();
    transfer(false, true);
  } else if (state === 'issue' || settingUp) {
    showState('ready');
  } else {
    settingUp = true;
    $('explain').textContent = 'Preview a verified SSH connection to studio.local as the Linux desktop user. No sign-in is needed for this demo.';
    $('disable').textContent = 'Cancel';
    $('disable').hidden = false;
    $('action').textContent = 'Enable for This Session';
  }
};
function setProfile(name) {
  profile.querySelector('span').textContent = name;
  profile.dataset.tip = name === 'Editor' ? 'Editor · ⌘C / ⌘V send Ctrl+C / Ctrl+V' :
    'Terminal · ⌘C / ⌘V send Ctrl+Shift+C / Ctrl+Shift+V';
  profile.setAttribute('aria-label', 'Keyboard profile. ' + profile.dataset.tip);
  for (const item of all('[data-profile]')) item.setAttribute('aria-pressed', item.dataset.profile === name);
}
for (const item of all('[data-profile]')) item.onclick = () => { setProfile(item.dataset.profile); dismiss(true); };
function setStats(show) {
  $('metrics').hidden = !show;
  $('stats').setAttribute('aria-pressed', show);
}
$('stats').onclick = () => setStats($('metrics').hidden);
$('metrics').onclick = () => setStats(false);
function setCapture(captured) {
  $('capture').hidden = captured;
  $('picture').inert = !captured;
  $('input').setAttribute('aria-label', captured ? 'Release Input (⌃⌥Esc)' : 'Capture Input');
  $('input').setAttribute('aria-pressed', !captured);
  $('toast').hidden = true;
}
$('input').onclick = () => setCapture(!$('capture').hidden);
$('capture').onclick = () => setCapture(true);
function leave(minimize) {
  dismiss();
  if (full) toggleFull();
  hide();
  if (!minimize) {
    showState('off');
    setStats(false);
    setCapture(true);
    resetEditor();
    $('restoreEditor').click();
    sample = initialSample;
  }
  session.hidden = $('demo').hidden = true;
  $('away').hidden = false;
  $('away').querySelector('strong').textContent = minimize ? 'Studio minimized' : 'Disconnected from Studio';
  $('resume').textContent = minimize ? 'Restore Window' : 'Reconnect';
}
$('minimize').onclick = () => leave(true);
$('disconnect').onclick = $('close').onclick = () => leave(false);
$('resume').onclick = () => {
  session.hidden = $('demo').hidden = false;
  $('away').hidden = true;
  layout();
};
function help(show) {
  $('guide').hidden = !show;
  $('help').setAttribute('aria-expanded', show);
}
$('help').onclick = () => help($('guide').hidden);
document.addEventListener('pointerdown', event => {
  if (!event.target.closest('#guide,#help')) help(false);
  if (!session.contains(event.target)) dismiss();
});
document.addEventListener('keydown', event => {
  if (event.key === 'Escape') {
    event.preventDefault();
    if (!$('guide').hidden) help(false);
    else if (event.ctrlKey && event.altKey) setCapture(false);
    else if (anchor) dismiss(true);
    else if (!$('metrics').hidden) setStats(false);
    else if (full) toggleFull();
    else hide();
    return;
  }
  const key = event.key.toLowerCase();
  if (event.metaKey && (key === 'c' || key === 'v')) {
    event.preventDefault();
    if (session.hidden || event.repeat || anchor || !$('guide').hidden || !$('capture').hidden) return;
    transfer(key === 'v');
  }
});
resetEditor();
setCapture(true);
setProfile('Editor');
showState('off');
fitWindow();
