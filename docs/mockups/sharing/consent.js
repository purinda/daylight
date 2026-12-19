'use strict';

// Both Macs use the same controls. These samples never touch the pasteboard or disk.
const sampleFiles = {
  incoming: {name:'Trail guide.pdf', size:'18.4 MB', folder:'Downloads'},
  outgoing: {name:'Lake study.png', size:'6.2 MB', folder:'Pictures'}
};
const sampleText = {incoming:'Meet at the trailhead at 8 am.', outgoing:'Lake walk · Saturday morning'};

function sharingDirection(grants, key) {
  const send = grants['send' + key], receive = grants['receive' + key];
  return send && receive ? 'Both directions' : send ? 'Send only' : receive ? 'Receive only' : 'Off';
}

function sharingPermissions(peer, grants = {}) {
  function permissionRow(iconName, label, key) {
    const input = (name, description) =>
      `<input type="checkbox" id="${name}" aria-label="${description} ${peer}" ${grants[name] ? 'checked' : ''}>`;
    return `<div class="grant-row"><span class="label">${icon(iconName)}${label}</span>
      ${input('send' + key,'Send ' + label + ' to')}
      ${input('receive' + key,'Receive ' + label + ' from')}</div>`;
  }
  return `<div class="grant-row grant-head"><b>Sharing</b><span>Mac → ${peer}</span><span>${peer} → Mac</span></div>
    ${permissionRow('clipboard','Clipboard','Text')}${permissionRow('folder','Files','File')}`;
}

function reviewText(peer, incoming, text, confirm) {
  modal(incoming ? `Copy Text from ${peer}?` : `Send Text to ${peer}?`,
    `<p>${incoming ? `Replace the text on this Mac’s clipboard with the text offered by ${peer}.` :
      `Share the current clipboard text with ${peer} once. Check it for sensitive information first.`}</p>
      <div class="text-sample">${escapeHTML(text)}</div>`,
    button(incoming ? 'Decline' : 'Cancel','cancel','btn','autofocus') +
    button(incoming ? 'Copy to Mac' : 'Send Text','shareText','primary'));
  actions.shareText = () => { sheet.close(); confirm(); };
}

function reviewFile(peer, incoming, file, confirm) {
  const options = incoming ? choice('destination','Save to',[['Downloads','Downloads'],['Desktop','Desktop'],['Documents','Documents']],file.folder) :
    choice('selectedFile','Choose a file',[[file.name,file.name],['Colours.txt','Colours.txt']],file.name);
  modal(incoming ? `Receive a File from ${peer}?` : `Send a File to ${peer}`,
    `<div class="identity">${icon('file',32)}<div><strong id="fileName">${file.name}</strong><p id="fileSize">${file.size}</p></div></div>
    <label class="spread">${incoming ? 'Save to' : 'File'}${options}</label>
    <p>${incoming ? 'Save only if you recognise this file. Existing files won’t be overwritten.' :
      `${peer} must accept this file before the transfer starts.`}</p>`,
    button(incoming ? 'Decline' : 'Cancel','cancel','btn','autofocus') + button(incoming ? 'Save' : 'Send','transfer','primary'));
  if (!incoming) $('#selectedFile').onchange = e => {
    $('#fileName').textContent = e.target.value;
    $('#fileSize').textContent = e.target.value === file.name ? file.size : '2 KB';
  };
  actions.transfer = () => {
    const transfer = {name:$('#fileName').textContent, size:$('#fileSize').textContent, folder:$('#destination')?.value, incoming};
    sheet.close();
    confirm(transfer);
  };
}

// The proposed flow authorises directions for the session. The current host
// walkthrough above retains its item prompts for the before/after comparison.
const sharedFolder = 'Downloads/Daylight';
const textSyncNote = 'Newly copied text syncs automatically.';
const fileReceiptNote = `Incoming files save to ${sharedFolder} and stay closed.`;
const automaticSharingNote = textSyncNote + ' ' + fileReceiptNote;

function availableFileName(name, savedNames) {
  const normalise = value => value.normalize('NFC').toLowerCase();
  const taken = new Set([...savedNames].map(normalise));
  const dot = name.lastIndexOf('.');
  const stem = dot > 0 ? name.slice(0,dot) : name;
  const suffix = dot > 0 ? name.slice(dot) : '';
  let candidate = name;
  for (let i = 2; taken.has(normalise(candidate)); i++) candidate = `${stem} ${i}${suffix}`;
  return candidate;
}

// The Send button is the file picker's action. No subsequent confirmation sheet.
function chooseSharedFile(peer, file, send) {
  const examples = [file, {name:'Colours.txt', size:'2 KB'}];
  modal(`Send a File to ${peer}`,
    `<label class="spread">File${choice('selectedFile','Choose a file',examples.map(f => [f.name,f.name]),file.name)}</label>
      <div class="identity">${icon('file',32)}<div><strong id="fileName">${file.name}</strong><p id="fileSize">${file.size}</p></div></div>`,
    button('Cancel','cancel','btn') + button('Send','transfer','primary'));
  const chosen = () => examples[$('#selectedFile').selectedIndex];
  $('#selectedFile').onchange = () => {
    $('#fileName').textContent = chosen().name;
    $('#fileSize').textContent = chosen().size;
  };
  actions.transfer = () => {
    const {name, size} = chosen();
    sheet.close();
    send({name, size, incoming:false});
  };
}
