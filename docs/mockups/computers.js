'use strict';

const resolutions = [
  ['hd', '720p HD', 1280, 720, 10], ['full', '1080p Full HD', 1920, 1080, 20],
  ['qhd', '1440p QHD', 2560, 1440, 40], ['uhd', '4K UHD (2160p)', 3840, 2160, 80],
  ['match', 'Match Mac Display', 3024, 1964], ['custom', 'Custom']
];
function computer(name, address, paired = false, resolution = 'full') {
  return {name, address, paired, resolution, width: 1920, height: 1080, rate: null,
    sharp: 25, video: 'auto', account: '', paste: true};
}
const computers = [computer('Studio', 'studio.local', true, 'qhd'),
  computer('Orchid', 'orchid.local'), computer('Atlas', 'atlas.local', true)];
let selected = computers[0];

function pictureMode(c) {
  const [, , width = c.width, height = c.height] = resolutions.find(r => r[0] === c.resolution);
  const pixels = width * height;
  const targets = [[0, 0], ...resolutions.slice(0, 4).map(r => [r[2] * r[3], r[4]])];
  const i = targets.findIndex(([count], i) => i > 0 && count >= pixels);
  const high = i < 0 ? targets.length - 1 : i;
  const [p0, r0] = targets[high - 1], [p1, r1] = targets[high];
  const auto = clamp(Math.round((r0 + (r1 - r0) * (pixels - p0) / (p1 - p0)) * 10) / 10, 1, 100);
  return {width, height, rate: c.rate ?? auto, size: `${width} × ${height}`};
}
function detail(c, showAuto = true) {
  const {size, rate} = pictureMode(c);
  return `${size} · 60 fps · ${showAuto && c.rate === null ? 'Auto ' : ''}${rate} Mbps`;
}
function sidebar(hosting = false) {
  $('#sidebar').innerHTML = `${lights()}<div class="brand"><img src="../assets/daylight.png" alt="">Daylight</div>
    <h3>Computers</h3><div id="list">${!hosting && host.clients ?
      button(icon('display',19) + '<span>Harbor</span>', 'savedPicker','',`aria-current="${selected === savedHarbor}"`) : ''}
    ${computers.map((c, index) => !hosting && host.clients && c.name === 'Orchid' ? '' :
      button(icon('display', 19) + '<span>' + escapeHTML(c.name) + '</span>', 'selectComputer', '',
        `aria-current="${!hosting && selected === c}" data-index="${index}" title="${escapeHTML(c.address)}"`)).join('')}</div>
    ${hostNavigation(hosting)}
    ${button(icon('plus') + 'Add Computer', 'add', 'add')}`;
}
function showComputers() {
  showWindow('computers');
  if (selected === savedHarbor && !host.clients) selected = computers[0];
  sidebar();
  content.setAttribute('aria-label', 'Computer details');
  if (!selected) {
    content.innerHTML = `<div class="empty"><div class="landscape"></div><h1>Add your first computer</h1>
      <p>Find Sunshine on your local network or enter a computer’s address.</p>
      ${button('Add Computer', 'add', 'primary large')}</div>`;
    return;
  }
  const c = selected;
  const saved = c === savedHarbor;
  content.innerHTML = paneHeader(escapeHTML(c.name), escapeHTML(c.address), saved ? '' : tool('more', 'Computer actions', 'computerActions')) +
    `<div class="landscape"></div>
    ${row(c.paired ? 'lock' : 'unlock', 'Pairing', saved ? 'Paired · Daylight' : c.paired ? 'Paired' : 'Not paired')}
    ${row('display', 'Picture', button(detail(c) + icon('tune', 15), 'picture', 'btn', 'aria-label="Picture settings"'))}
    <footer class="foot">${c.paired ?
      '<label for="codec">Video</label>' + choice('codec', 'Video', [['auto','Automatic'], ['h264','H.264 only']], c.video) :
      '<small>Pair using a PIN in Sunshine.</small>'}
      ${saved ? '<small class="saved-access">Clipboard and file sharing start automatically where Harbor allows them.</small>' : ''}
      ${button(c.paired ? 'Connect' : 'Pair', saved ? 'connectSaved' : c.paired ? 'connect' : 'pair', 'primary large push')}</footer>
    <div class="menu" id="computerMenu" hidden>${c.paired ? button('Pair Again…', 'pairAgain') : ''}
    ${button('Forget Computer…', 'forget')}</div>`;
  if (c.paired) $('#codec').onchange = e => c.video = e.target.value;
}
function pictureSettings() {
  const draft = {...selected};
  let manual = draft.rate;
  modal(icon('display', 22) + 'Picture',
    `<div class="spread section">Resolution ${choice('resolution', 'Resolution', resolutions, draft.resolution)}</div>
    <div class="stackrow" id="custom">Pixels <span class="push"></span>
    <input class="number" id="width" aria-label="Width" inputmode="numeric" value="${draft.width}"> ×
    <input class="number" id="height" aria-label="Height" inputmode="numeric" value="${draft.height}"></div>
    <small>For sharper text, match the remote desktop’s pixel dimensions. Set its display resolution separately on the host.</small>
    <div class="spread section">Bitrate<div class="segmented">
    ${button('Automatic', 'autoRate')}${button('Manual', 'manualRate')}</div></div>
    <small id="autoHint">Daylight uses the resolution and recent network conditions to suggest a bitrate for the next connection.</small>
    <div class="stackrow" id="manual">5–150 Mbps<span class="push"></span>
    <input class="number" id="rate" aria-label="Bitrate" inputmode="numeric" value="${manual ?? ''}"> Mbps</div>
    <div class="section">${slider(draft.sharp)}</div>`,
    `<small id="draft"></small>${button('Cancel','cancel','btn')}${button('Save','savePicture','primary')}`,
    'picture-settings');
  $('header', sheet).insertAdjacentHTML('beforeend', `<p class="truncate">${escapeHTML(selected.name)}</p>`);
  wireSlider(value => draft.sharp = value);
  function update() {
    draft.resolution = $('#resolution').value;
    const custom = draft.resolution === 'custom', auto = draft.rate === null;
    $('#custom').hidden = !custom;
    $('#manual').hidden = auto;
    $('#autoHint').hidden = !auto;
    $('[data-action="autoRate"]').setAttribute('aria-pressed', auto);
    $('[data-action="manualRate"]').setAttribute('aria-pressed', !auto);
    const number = id => /^\d+$/.test(element(id).value) ? Number(element(id).value) : NaN;
    const sizes = [number('width'), number('height')];
    const valid = sizes.every(n => n >= 2 && n <= 4096 && n % 2 === 0);
    if (custom && valid) [draft.width, draft.height] = sizes;
    if (!auto) draft.rate = manual = number('rate');
    const error = custom && !valid ? 'Use even dimensions from 2 to 4096 pixels.' :
      !auto && !(manual >= 5 && manual <= 150) ? 'Enter whole Mbps from 5 to 150.' : '';
    $('#draft').className = error ? 'error' : '';
    $('#draft').textContent = error || detail(draft, false);
    $('[data-action="savePicture"]').disabled = !!error;
  }
  actions.autoRate = () => { draft.rate = null; update(); };
  actions.manualRate = () => {
    if (manual === null) $('#rate').value = Math.max(5, Math.round(pictureMode(draft).rate));
    draft.rate = Number($('#rate').value);
    update();
  };
  actions.savePicture = () => { Object.assign(selected, draft); sheet.close(); showComputers(); };
  for (const id of ['resolution','width','height','rate']) element(id).oninput = update;
  update();
}
function addComputer() {
  modal('Add Computer',
    `<div class="spread"><strong>Sunshine on your network</strong>${button(icon('reset',14) + 'Retry','search','link')}</div>
    <div class="nearby"></div><label for="address"><b>Or enter an address</b></label>
    <input id="address" placeholder="Hostname or IP address" maxlength="96">
    <small>Optional port, for example studio.local:47989 or [2001:db8::1]:47989</small>
    <p id="addError" class="error" hidden></p>`,
    `<small>Add saves the server’s reported details on this Mac. It doesn’t pair or start a stream.</small>
    ${button('Cancel','cancel','btn')}${button('Add','saveComputer','primary','disabled')}`, 'adding');
  const field = $('#address'), result = $('.nearby'), add = $('[data-action="saveComputer"]');
  const nearby = ['Borealis', 'Juniper', 'Cedar'].filter(name => !computers.some(c => c.name === name));
  actions.search = () => {
    result.innerHTML = '<div class="search"><div class="spinner"></div>Searching for computers…</div>';
    clearTimeout(delayedAction);
    delayedAction = setTimeout(() => {
      result.innerHTML = nearby.map(name => button(icon('display',20) + `<span><b>${name}</b><small>${name.toLowerCase()}.local</small></span>`,
        'chooseComputer', '', `data-name="${name}"`)).join('') ||
        '<div class="search"><b>No computers found</b>Check that Sunshine is running or enter an address below.</div>';
    }, 650);
  };
  field.oninput = () => {
    add.disabled = !field.value.trim();
    $('#addError').hidden = true;
    for (const b of all('button', result)) b.setAttribute('aria-pressed', false);
  };
  actions.chooseComputer = b => {
    field.value = b.dataset.name.toLowerCase() + '.local';
    field.oninput();
    b.setAttribute('aria-pressed', true);
  };
  actions.saveComputer = () => {
    const address = field.value.trim().toLowerCase();
    if (!/^(?:[\w.-]+|\[[\da-f:]+\])(?::\d{1,5})?$/.test(address) || computers.some(c => c.address === address)) {
      $('#addError').textContent = 'Check the address and make sure it hasn’t already been added.';
      $('#addError').hidden = false;
      return;
    }
    pending('Checking server information…', () => {
      const name = nearby.find(n => n.toLowerCase() + '.local' === address) || address;
      selected = computer(name, address);
      computers.push(selected);
      showComputers();
    });
  };
  actions.search();
}
function pairComputer() {
  modal(`Pair with ${escapeHTML(selected.name)}`,
    `<p>${escapeHTML(selected.address)}</p><strong class="pin-code">3158</strong>
    <p>On the Linux computer, open the PIN page in Sunshine’s web interface. Enter this code, name this Mac and confirm pairing.</p>
    <div class="stackrow"><div class="spinner"></div>Waiting for Sunshine…</div>`,
    button('Cancel','cancel','btn'), 'pin');
  delayedAction = setTimeout(() => {
    if (sheet.open) {
      selected.paired = true;
      sheet.close();
      showComputers();
      notice('Paired with ' + selected.name);
    }
  }, 3400);
}
Object.assign(actions, {
  selectComputer(b) { selected = computers[b.dataset.index]; showComputers(); },
  add: addComputer, picture: pictureSettings, pair: pairComputer,
  connect: () => pending(`Opening Desktop on ${escapeHTML(selected.name)}…`, () => openSession('desktop')),
  computerActions() { $('#computerMenu').hidden = !$('#computerMenu').hidden; },
  pairAgain() {
    modal('Pair Again?', `<p>Verify that ${escapeHTML(selected.address)} is your Sunshine computer before replacing the saved pairing.</p>`,
      button('Cancel','cancel','btn') + button('Pair Again','pair','primary'));
  },
  forget() {
    modal('Forget Computer?', `<p>Remove ${escapeHTML(selected.name)}, its pairing credentials, picture and clipboard settings from this Mac? The device list in Sunshine will stay unchanged.</p>`,
      button('Cancel','cancel','btn') + button('Forget','removeComputer','danger'));
  },
  removeComputer() {
    computers.splice(computers.indexOf(selected), 1);
    selected = computers[0];
    sheet.close();
    showComputers();
  }
});
document.addEventListener('pointerdown', e => {
  if ($('#computerMenu') && !e.target.closest('#computerMenu,[data-action="computerActions"]')) $('#computerMenu').hidden = true;
});
