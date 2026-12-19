const paths = {
  display: 'M3.5 3.8h17a1.7 1.7 0 0 1 1.7 1.7v10a1.7 1.7 0 0 1-1.7 1.7h-17a1.7 1.7 0 0 1-1.7-1.7v-10a1.7 1.7 0 0 1 1.7-1.7M12 17.5V21m-4 0h8',
  laptop: 'M4 17V5q0-1 1-1h14q1 0 1 1v12M1.5 18h21l-1 1.8H2.5Z',
  keyboard: 'M3.2 5h17.6q2 0 2 2v10q0 2-2 2H3.2q-2 0-2-2V7q0-2 2-2M5 8.6h.12m3.35 0h.12m3.35 0h.12m3.35 0h.12m3.35 0H19M5 12h.12m3.35 0h.12m3.35 0h.12m3.35 0h.12m3.35 0H19M8.5 15.5h7',
  clipboard: 'M8.5 4H6A2 2 0 0 0 4 6v14q0 2 2 2h12q2 0 2-2V6a2 2 0 0 0-2-2h-2.5M9 6h6q.6 0 .6-.7V3q0-1-1-1H9.4q-1 0-1 1v2.3q0 .7.6.7M8 11h8l-2.1-2.1M16 16H8l2.1 2.1',
  shield: 'M12 2 3.7 5.4v5c0 5.7 3.8 9.6 8.3 11.5 4.5-1.9 8.3-5.8 8.3-11.5v-5ZM8.5 11.8l2.5 2.6 4.8-5.3',
  check: 'M5 12.5l4.5 4.4L19 7',
  circle: 'M22 12a10 10 0 1 1-20 0 10 10 0 0 1 20 0M7.6 12l3 3.1 5.7-6.2',
  plus: 'M22 12a10 10 0 1 1-20 0 10 10 0 0 1 20 0M7.5 12h9M12 7.5v9',
  choose: 'M6 9l6-6 6 6M6 15l6 6 6-6',
  speaker: 'M2 9h4l5-4.8v15.6L6 15H2ZM15 8a5.5 5.5 0 0 1 0 8M18.5 4.7a10 10 0 0 1 0 14.6',
  pointer: 'M4 2.5 20 13l-7 .6 4 6-3 2-4-6L6 21Z',
  power: 'M12 2v9m-5-6a9 9 0 1 0 10 0',
  file: 'M5 3h9l5 5v13H5zM14 3v6h5M9 13h6M9 17h5',
  folder: 'M2 6q0-2 2-2h5l3 3h8q2 0 2 2v9q0 2-2 2H4q-2 0-2-2ZM3 10h18',
  close: 'M5 5l14 14M19 5 5 19',
};
Object.assign(paths, {
  wifi: 'M2 8Q12-.3 22 8M5.5 12Q12 6.3 18.5 12M9 16q3-2.8 6 0M11.7 19.5h.6',
  host: 'M8 18H4a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h16a2 2 0 0 1 2 2v11a2 2 0 0 1-2 2h-4M6 22l6-8 6 8Z',
  more: 'M22 12a10 10 0 1 1-20 0 10 10 0 1 1 20 0M6.9 12h.3m4.6 0h.3m4.6 0h.3',
  lock: 'M6 10h12a1 1 0 0 1 1 1v9a1 1 0 0 1-1 1H6a1 1 0 0 1-1-1v-9a1 1 0 0 1 1-1m2 0V6a4 4 0 1 1 8 0v4',
  unlock: 'M6 10h12v11H6zM8 10V6a4 4 0 0 1 8 0',
  tune: 'M2.5 5h3m4 0h12M2.5 12h12m4 0h3M2.5 19h6m4 0h9M9.5 5a2 2 0 1 1-4 0 2 2 0 1 1 4 0m9 7a2 2 0 1 1-4 0 2 2 0 1 1 4 0m-6 7a2 2 0 1 1-4 0 2 2 0 1 1 4 0',
  reset: 'M3 5v6h6M3 11a9 9 0 1 1 2 7',
  stats: 'M3 20v-8h3.8v8zM10 20V8h3.8v12zm7 0V4h3.8v16z',
  expand: 'M10 4H4v6M4 4l6 6m4 4 6 6m-6 0h6v-6',
  shrink: 'M3 10h7V3M3 3l7 7m4 4 7 7m0-7h-7v7',
  terminal: 'M3 5h18v14H3zM6 9l3 3-3 3m6 0h4',
  network: 'M12 3a9 9 0 1 1 0 18 9 9 0 0 1 0-18M3 12h18M12 3c-6 5-6 13 0 18 6-5 6-13 0-18',
  arrow: 'M3 12h17m-7-7 7 7-7 7',
  alert: 'M11 4a1.1 1.1 0 0 1 2 0l9 16H2zM12 9v4m0 3v.2',
  clock: 'M21 12a9 9 0 1 1-18 0 9 9 0 0 1 18 0M12 6v6l4 2',
  send: 'M5 10H3v11h18V10h-2M12 15V2m-5 5 5-5 5 5',
  person: 'M16 7a4 4 0 1 1-8 0 4 4 0 0 1 8 0M4 21a8 7 0 0 1 16 0Z',
  stop: 'M6 6h12v12H6zM22 12a10 10 0 1 1-20 0 10 10 0 0 1 20 0',
});
const $ = (selector, root = document) => root.querySelector(selector);
const all = (selector, root = document) => [...root.querySelectorAll(selector)];
const element = id => document.getElementById(id);
const params = new URLSearchParams(location.search);
const stage = $('#stage'), shell = $('#window'), content = $('#content'), sheet = $('#sheet');
const review = $('#review');
const clamp = (v, min, max) => Math.min(Math.max(v, min), max);
const escapeHTML = value => String(value).replace(/[&<>"']/g, c => ({
  '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;'
})[c]);

function icon(name, size = 17) {
  return `<svg aria-hidden="true" width="${size}" height="${size}" viewBox="0 0 24 24"><path d="${paths[name]}"/></svg>`;
}
function button(label, action, style = '', extra = '') {
  return `<button type="button" class="${style}" data-action="${action}" ${extra}>${label}</button>`;
}
function tool(name, label, action, extra = '') {
  return button(icon(name), action, 'tool', `title="${label}" aria-label="${label}" ${extra}`);
}
function choice(id, label, options, selected) {
  return `<select id="${id}" aria-label="${label}">${options.map(([value, title]) =>
    `<option value="${value}" ${value === selected ? 'selected' : ''}>${title}</option>`).join('')}</select>`;
}
function toggle(id, label, checked = false) {
  return `<input class="switch" type="checkbox" role="switch" id="${id}" aria-label="${label}" ${checked ? 'checked' : ''}>`;
}
function row(symbol, title, value) {
  return `<div class="row"><span class="label">${icon(symbol, 19)}${title}</span><div>${value}</div></div>`;
}
function lights(interactive = false) {
  return `<div class="lights">${['Close', 'Minimize', 'Full Screen'].map((label, i) => interactive ?
    button('', ['disconnect', 'minimize', 'full'][i], '', `aria-label="${label}" title="${label}"`) : '<i></i>').join('')}</div>`;
}
function paneHeader(title, detail, action = '') {
  return `<header class="heading"><div><h1>${title}</h1><p>${detail}</p></div>${action}</header>`;
}
function slider(percent) {
  return `<div class="sharpen"><label for="sharp">Sharpening</label>
    <output for="sharp">${percent ? percent + '%' : 'Off'}</output>${tool('reset', 'Reset to 25%', 'resetSharp')}
    <input type="range" id="sharp" min="0" max="100" value="${percent}"></div>`;
}
function wireSlider(change) {
  const range = $('#sharp');
  range.oninput = () => {
    $('.sharpen output').textContent = range.value === '0' ? 'Off' : range.value + '%';
    change(Number(range.value));
  };
  actions.resetSharp = () => { range.value = 25; range.oninput(); };
}

// Only fixed templates and escaped sample values are inserted into markup.
const actions = { cancel: () => sheet.close() };
document.addEventListener('click', event => {
  const target = event.target.closest('[data-action]');
  if (target && !target.disabled) actions[target.dataset.action](target);
});
let delayedAction, noticeTimer;
function notice(message) {
  clearTimeout(noticeTimer);
  $('#toast').textContent = message;
  $('#toast').hidden = false;
  noticeTimer = setTimeout(() => $('#toast').hidden = true, 2300);
}
function modal(title, body, footer, style = '') {
  clearTimeout(delayedAction);
  sheet.className = style;
  sheet.innerHTML = `<header><h2 id="sheetTitle">${title}</h2></header>${body}<footer>${footer}</footer>`;
  if (!sheet.open) sheet.showModal();
  const focus = $('[autofocus]', sheet) || $('.primary:not(:disabled)', sheet) || $('button', sheet);
  focus?.focus({preventScroll: true});
}
function pending(title, completion, duration = 650) {
  modal(title, '<div class="spinner"></div>', button('Cancel', 'cancel'), 'pending');
  delayedAction = setTimeout(() => { if (sheet.open) { sheet.close(); completion(); } }, duration);
}
sheet.addEventListener('keydown', event => {
  if (event.key === 'Enter' && !event.target.closest('button,select')) {
    event.preventDefault();
    $('.primary:enabled', sheet)?.click();
  }
});
