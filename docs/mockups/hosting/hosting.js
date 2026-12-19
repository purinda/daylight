'use strict';

// Example peers only. The host has no access to any system or network APIs.
const hostScenes = [
  ['hosting','Hosting off'], ['permission','Screen recording denied'], ['waiting','Ready to pair'],
  ['pin','Pairing request'], ['paired','Paired device'], ['access','Session permissions'],
  ['armed','Waiting for connection'], ['live','Connected'], ['current-devices','Current · Paired Devices'], ['incoming','Incoming file'],
  ['receiving','Receiving a file'], ['sent','File saved'], ['failed','Transfer failed'],
  ['lost','Network disconnected'], ['expired','Approval expired'], ['moonlight','Moonlight session'],
  ['current-setup','Current · IP required'], ['any-ip','Proposed · Any IP'],
  ['restricted-ip','Proposed · One IP'], ['any-waiting','Proposed · Ready to pair'],
  ['any-pin','Proposed · Pairing request'], ['auto-access','Proposed · Allow sharing'],
  ['auto-live','Proposed · Sharing active']
];
const interfaces = {
  ethernet: {name:'Ethernet', ip:'192.168.1.12', example:'192.168.1.42'},
  wifi: {name:'Wi-Fi', ip:'192.168.2.12', example:'192.168.2.42'}
};
const screens = [['studio','Studio Display'],['builtIn','Built-in Display']];
const deviceID = 'D7 2B 09 91 1F 58 5C 48  45 83 03 3C B0 7F 54 8D  76 9B 38 DC A8 AA F2 FC  10 C5 88 D7 81 50 12 64';
const samplePIN = '4826';
const permissionNames = ['input','sound','sendText','receiveText','sendFile','receiveFile'];
function newHost() {
  return {proposed:false, optionalIP:false, phase:'off', paired:false, route:'ethernet', address:interfaces.ethernet.example,
    discover:false, display:'studio', grants:{}, issue:'', transfers:{}, moonlight:false, deadline:0,
    savedNames:new Set([sampleFiles.incoming.name])};
}
let host = newHost();
let approvalTimer;
const hosting = () => host.phase !== 'off';
const active = () => host.phase === 'live';
// Only the proposed host walkthrough uses session-level sharing.
const automaticHostSharing = () => host.optionalIP;
const device = () => host.clients?.get(host.activeID)?.name || (host.moonlight ? 'Moonlight' : 'Orchid');
// The simulated device connects from the allowed IP, or its sample address when unrestricted.
const sampleDeviceIP = () => host.activeID ? clientAddress(host.activeID) : host.address || interfaces[host.route].example;
const displayName = () => screens.find(([id]) => id === host.display)[1];
const hostVisible = () => !shell.hidden && shell.classList.contains('hosting');
function hostNavigation(chosen) {
  if (!host.proposed) return '';
  const status = hosting() && (!host.clients || chosen) ? `<i class="status ${active() ? 'live' : 'ready'}" aria-label="${active() ? 'Connected' : 'Available'}"></i>` : '';
  return `<div class="this-mac">${button(icon('host',19) + 'Host This Mac' + status, 'hostPage','',
    `aria-current="${chosen}"`)}</div>`;
}
function resetApproval() {
  clearInterval(approvalTimer);
  host.deadline = 0;
}
function retire(phase) {
  resetApproval();
  clearTransfers();
  host.activeID = null;
  host.requestID = null;
  host.sharingPaused = false;
  host.phase = phase;
  host.grants = {};
  host.issue = '';
}
function validPeer() {
  const peer = host.address, mac = interfaces[host.route].ip;
  if (!peer) return host.optionalIP;
  const prefix = mac.slice(0,mac.lastIndexOf('.')+1);
  if (host.optionalIP) {
    const parts = peer.split('.');
    if (parts.length !== 4 || !parts.every(p => /^(0|[1-9]\d{0,2})$/.test(p) && Number(p) <= 255)) return false;
    const first = Number(parts[0]);
    if (!first || first === 127 || first >= 224 || Object.values(interfaces).some(i => i.ip === peer)) return false;
    // The two sample networks are /24. A routed device may be outside the selected subnet.
    return !peer.startsWith(prefix) || !['0','255'].includes(parts[3]);
  }
  const last = peer.slice(prefix.length);
  return peer.startsWith(prefix) && peer !== mac && /^[1-9]\d{0,2}$/.test(last) && Number(last) < 255;
}
function addressHint(valid) {
  if (host.optionalIP) {
    if (!valid) return 'Enter one IPv4 address for another device or leave blank for any IP.';
    const who = host.address ? 'Only ' + host.address : 'Any IP';
    return who + ' can request pairing on this network.\n' +
      (host.clients ? 'Paired devices use their saved access whenever you start hosting.' :
        'Enter a PIN to pair. Approve each session separately.');
  }
  if (!host.address) return 'Enter the other device’s IPv4 address on this network.';
  return valid ? 'Only the selected device can request pairing.' :
    'Enter another device’s address on this network, such as ' + interfaces[host.route].example + '.';
}
function statusBlock() {
  const route = interfaces[host.route];
  let title, detail, color = '';
  if (active()) {
    color = 'live';
    title = `${device()} is connected`;
    detail = `${displayName()} · 4K · 60 fps<br>${host.grants.input ? 'Keyboard and mouse enabled' : 'View only'} · ${host.grants.sound ? 'Audio on' : 'Audio off'}`;
  } else if (host.phase === 'armed') {
    color = 'ready';
    title = 'Waiting for ' + device();
    detail = 'Open Desktop on the paired device.<br>Approval expires in <b data-countdown></b>.';
  } else if (hosting() && host.clients && host.paired) {
    color = 'ready';
    const allowed = allowedDevices().length > 0;
    title = allowed ? 'Ready for connections' : 'No devices allowed';
    detail = allowed ? 'Choose Desktop on an allowed device. Only one device can connect at a time.' :
      'Check Paired Devices and the allowed IP address before connecting.';
  } else if (hosting()) {
    color = 'ready';
    title = host.paired ? device() + ' is paired' : 'Ready to pair';
    detail = host.paired ? 'Approve a session before the device can view or control this Mac.' :
      `${host.discover ? 'Choose Harbor in Daylight' : 'Add <b>' + route.ip + '</b> in Daylight'} on the other device, then select Pair.`;
  } else {
    title = 'Hosting is off';
    detail = 'Connect from a paired device on your local network while Daylight is open.';
  }
  return `<div class="host-summary">
    <div class="monitor" aria-hidden="true"><div></div></div>
    <div class="host-state"><h2 class="stackrow"><i class="status ${color}"></i>${title}</h2><p>${detail}</p></div>
    </div>`;
}
function configuration() {
  const route = interfaces[host.route];
  const label = host.optionalIP ? 'Allowed Device IP <small>(optional)</small>' : 'Allowed Device IP';
  const placeholder = host.optionalIP ? 'Any IP address' : host.address ? route.example : 'IPv4 address';
  const error = host.issue === 'permission' ? 'Allow Screen Recording in System Settings, then try again.' :
    host.issue === 'network' ? 'Network disconnected. Check the connection and start hosting again.' : '';
  return `<section class="options">
    ${row('display','Display', choice('display','Display',screens,host.display))}
    ${row('network','Network',choice('route','Network',Object.entries(interfaces).map(([id,r]) =>
        [id,r.name + ' · ' + r.ip]),host.route))}
    ${row('laptop',label, `<input id="peer" aria-label="Allowed device IP${host.optionalIP ? ' (optional)' : ''}"
      ${error ? '' : 'aria-describedby="peerHelp"'} value="${escapeHTML(host.address)}" inputmode="decimal"
      ${host.optionalIP ? '' : 'maxlength="15"'} placeholder="${placeholder}">`)}
    ${row('wifi','Show on Local Network', toggle('advertise','Show on Local Network',host.discover))}
    <small id="disclosure">${discoveryHint()}</small></section>
    <footer class="foot">${error ? `<small class="error">${error}</small>` : '<small id="peerHelp" aria-live="polite"></small>'}
      ${host.issue === 'permission' ? button('Open System Settings…','settings','primary large push') :
        button('Start Hosting','startHosting','primary large push')}</footer>`;
}
function discoveryHint() {
  if (host.optionalIP && host.discover) return 'Nearby devices can see Harbor in Daylight. This doesn’t change who can pair.';
  return host.discover ? 'Nearby devices can see Harbor. The allowed IP address still applies.' :
    'Connect by IP address. Daylight won’t advertise this Mac.';
}
function waitingDetails() {
  const route = interfaces[host.route];
  const approved = host.phase === 'armed';
  const saved = host.clients && host.paired;
  const hint = saved ? savedAccessHint() : host.paired ? 'Pairing is saved. Session permissions expire when you disconnect.' :
    'No paired devices. You’ll be asked to enter a PIN when the device requests pairing.';
  return `<section class="options">
    ${row('display','Display',displayName())}
    ${row('network',route.name,route.ip)}
    ${row('laptop',host.paired && !host.optionalIP ? device() : 'Allowed Device IP',escapeHTML(host.address || 'Any IP address'))}
    ${row('wifi','Local discovery',host.discover ? 'On' : 'Off')}
    <small class="${host.issue ? 'error' : ''}">${host.issue || hint}</small>
    </section><footer class="foot">${button('Stop Hosting','stopHosting','btn large')}
    ${saved ? '<small class="push">Manage access in Paired Devices.</small>' :
       approved ? button('Cancel Approval','cancelApproval','btn large push') :
       host.paired ? button('Allow Session…','access','primary large push') : '<small class="push">Waiting for a pairing request…</small>'}</footer>`;
}
function hostClipboardStatus() {
  const sync = automaticHostSharing() && (host.grants.sendText || host.grants.receiveText);
  return (sync ? 'Automatic · ' : '') + sharingDirection(host.grants,'Text');
}
function liveDetails() {
  const {sendText,sendFile} = host.grants;
  return `<section class="options sharing">
    ${row('laptop', device(), escapeHTML(sampleDeviceIP()))}
    ${row('clipboard','Clipboard', hostClipboardStatus() + (sendText && !automaticHostSharing() ? button('Send Text…','sendText','btn') : ''))}
    ${row('folder','Files', sharingDirection(host.grants,'File') + (sendFile ? button('Send File…','sendFile','btn') : ''))}
    <div id="transfer"></div></section>
    <footer class="foot">${button('Stop Hosting','stopHosting','btn large')}
    ${button('Session Details…','details','btn push')}${button('End Session','endSession','danger large')}</footer>`;
}
function showHost() {
  host.proposed = true;
  showWindow('hosting');
  sidebar(true);
  content.setAttribute('aria-label','Host This Mac');
  content.innerHTML = paneHeader('Host This Mac','Harbor · harbor.local',
    button(icon('lock',14) + 'Paired Devices…','devices','btn')) + statusBlock() +
    (active() ? liveDetails() : hosting() ? waitingDetails() : configuration());
  if (!hosting()) {
    $('#route').onchange = e => {
      host.route = e.target.value;
      if (!host.optionalIP) host.address = '';
      host.issue = '';
      showHost();
      $('#peer').focus();
    };
    $('#display').onchange = e => host.display = e.target.value;
    $('#advertise').onchange = e => {
      host.discover = e.target.checked;
      $('#disclosure').textContent = discoveryHint();
    };
    $('#peer').oninput = () => {
      host.address = $('#peer').value.trim();
      const valid = validPeer();
      const invalid = !valid && !!host.address;
      $('#peer').setAttribute('aria-invalid', invalid);
      const start = $('[data-action="startHosting"]');
      if (start) start.disabled = !valid;
      if ($('#peerHelp')) {
        $('#peerHelp').textContent = addressHint(valid);
        $('#peerHelp').classList.toggle('error', invalid);
      }
    };
    $('#peer').oninput();
  }
  refreshCountdown();
  simulateControls();
  refreshTransfer();
}

// The simulated second computer lives below the window, outside Daylight.
function simulateControls() {
  const sim = $('#simulator');
  if (!hostVisible() || !sim) return;
  if (host.clients && host.phase === 'waiting') {
    sim.innerHTML = savedAccessSimulator();
  } else if (host.phase === 'armed') {
    sim.innerHTML = button('Connect as ' + device(), 'launch','primary') + button('Let Expire','expire','link');
  } else if (active() && automaticHostSharing()) {
    const {sendText, receiveText, receiveFile} = host.grants;
    sim.innerHTML = `<span class="host-simulator"><span class="stackrow">
      ${sendText ? button('Copy on Mac','copyOnHost','btn') : ''}
      ${receiveText ? button('Copy on ' + device(),'copyOnOrchid','btn') : ''}
      ${receiveFile ? button('Send from ' + device(),'offerFile','btn',`title="Send ${sampleFiles.incoming.name}"`) : ''}
      ${button('Drop Network','dropNetwork','link')}</span>
      ${sendText || receiveText ? '<output id="hostCopyStatus">Copy sample text to try syncing.</output>' : ''}</span>`;
  } else if (active()) {
    sim.innerHTML = (host.grants.receiveText ? button('Offer Text','offerText','btn') : '') +
      (host.grants.receiveFile ? button('Offer File','offerFile','btn') : '') + button('Drop Network','dropNetwork','link');
  } else if (hosting() && !host.paired) {
    sim.innerHTML = button('Request Pairing','requestPairing','primary') + '<span>Orchid PIN <b>' + samplePIN + '</b></span>';
  } else sim.innerHTML = '';
}
function refreshCountdown() {
  if (!host.deadline) return;
  const left = Math.max(0, Math.ceil((host.deadline-Date.now())/1000));
  for (const node of all('[data-countdown]')) node.textContent = Math.floor(left/60) + ':' + String(left%60).padStart(2,'0');
  if (!left) expire();
}
function startCountdown(seconds) {
  resetApproval();
  host.deadline = Date.now() + seconds*1000;
  refreshCountdown();
  approvalTimer = setInterval(refreshCountdown, 500);
}
function expire() {
  const paired = host.paired && host.phase !== 'pairing';
  retire('waiting');
  host.issue = paired ? 'Approval expired. Allow a new session to try again.' :
    'Pairing expired. Request a new PIN from the other device.';
  if (hostVisible()) showHost();
}
function pairingPrompt() {
  if (host.phase !== 'waiting' || host.paired) return;
  host.phase = 'pairing';
  modal('Pair a Device', `<p>Enter the four-digit PIN shown on the device at <b>${escapeHTML(sampleDeviceIP())}</b>. Only pair a device you recognise.</p>
    <div class="fingerprint"><b>Certificate fingerprint</b><code>${deviceID}</code></div>
    <label class="spread">Pairing PIN<input id="pin" type="text" inputmode="numeric" autofocus
      autocomplete="off" maxlength="4" placeholder="– – – –"></label>
    <p>Pairing saves this device. You’ll approve screen access separately for each session.</p>`,
    '<small>Expires in <b data-countdown></b></small>' + button('Decline','decline','btn') +
    button('Pair','verifyPIN','primary','disabled'), 'pair-device');
  $('#pin').oninput = e => $('[data-action="verifyPIN"]').disabled = !/^\d{4}$/.test(e.target.value);
  startCountdown(90);
}
function endPairing(message) {
  retire('waiting');
  host.issue = message;
  showHost();
}
function verifyPIN() {
  if (Date.now() >= host.deadline) return expire();
  const correct = $('#pin').value === samplePIN;
  resetApproval();
  if (!correct) return endPairing('The PIN didn’t match. Request pairing again on the other device.');
  const record = host.clients ? {id:host.requestID, grants:readDeviceOptions()} : null;
  pending('Verifying device…', () => {
    if (record) rememberDevice(record.id,record.grants);
    host.requestID = null;
    host.paired = true;
    host.phase = 'waiting';
    host.issue = '';
    showHost();
  });
}
function accessPrompt() {
  if (!host.paired || host.phase !== 'waiting') return;
  modal('Allow a Session', `<div class="identity">${icon('laptop',32)}
    <div><strong>${device()}</strong><p>${escapeHTML(sampleDeviceIP())}</p></div>
    <span class="push">${icon('lock',14)} Paired</span></div>
    <p>${device()} can see everything on <b>${displayName()}</b>, including notifications. Allow access only if you’re ready to share.</p>
    <label class="spread section"><span class="label">${icon('keyboard')}Keyboard and mouse</span>
      ${toggle('input','Keyboard and mouse')}</label>
    <label class="spread"><span class="label">${icon('speaker')}System audio</span>${toggle('sound','System audio')}</label>
    <div class="section">${host.moonlight ? '<p>Clipboard and file sharing require Daylight on both devices.</p>' :
      `${sharingPermissions('Orchid')}
        <small>${automaticHostSharing() ? automaticSharingNote : 'Each transfer needs confirmation. No clipboard history is shared.'}</small>`}</div>`,
    '<small>Valid for one connection within 60 seconds.</small>' +
    button('Cancel','cancel','btn') + button('Allow Once','approve','primary'), 'access');
}
function approve() {
  if (host.phase !== 'waiting' || !host.paired) return;
  host.grants = Object.fromEntries(permissionNames.map(name => [name, !!element(name)?.checked]));
  host.phase = 'armed';
  host.issue = '';
  startCountdown(60);
  showHost();
}
function launch() {
  if (host.phase !== 'armed') return;
  if (Date.now() >= host.deadline) return expire();
  resetApproval();
  host.phase = 'live';
  // The sample client opts in to the exact subset offered for this connection.
  showHost();
}
function devices() {
  if (host.clients) return manageDevices();
  modal('Paired Devices', host.paired ?
    `<div class="identity">${icon('laptop',32)}<div><strong>${device()}</strong><p>${active() ? 'Connected now' : 'Paired'}</p></div>
      ${button('Forget…','forgetPeer','btn push')}</div>
      <div class="fingerprint"><b>Certificate fingerprint</b><code>${deviceID}</code></div>
      <p>Pairing allows this device to request a session. Every connection needs your approval.</p>` :
    '<p>No paired devices. Start hosting and request pairing from another device on the same network.</p>',
    button('Done','cancel','primary'));
}
function details() {
  const g = host.grants;
  modal('Session Details',`<div class="identity">${icon('laptop',32)}<div><strong>${device()}</strong>
    <p>${escapeHTML(sampleDeviceIP())}</p></div><b class="push">Connected</b></div>
    ${row('display','Display',displayName())}
    ${row('keyboard','Keyboard and mouse',g.input ? 'On' : 'Off')}
    ${row('speaker','System audio',g.sound ? 'On' : 'Off')}
    ${row('clipboard','Clipboard',hostClipboardStatus())}
    ${row('folder','Files',sharingDirection(host.grants,'File'))}
    <small>${host.clients ? 'Change saved access in Paired Devices. Stop Sharing pauses sharing until the next connection.' :
      'End the session to change permissions. Stopping sharing leaves the desktop connected.'}</small>`,
    (permissionNames.slice(2).some(key => g[key]) ? button('Stop Sharing','stopSharing','btn') : '') +
    button('Done','cancel','primary'));
}
function confirmEnd(kind) {
  const [title, body, action] = {
    end:['End Session?', 'Disconnect ' + device() + ' and cancel unfinished transfers. ' +
      (host.clients ? 'Allowed devices can reconnect while hosting stays on.' : 'This Mac will stay available for a new session.'), 'End Session'],
    stop:['Stop Hosting?', 'Disconnect the device, cancel transfers and stop accepting connections. Pairing will be kept.', 'Stop Hosting'],
    forget:['Forget ' + device() + '?', 'This ends any active session and removes pairing. The device will need to pair again.', 'Forget Device']
  }[kind];
  modal(title,'<p>' + body + '</p>',button('Cancel','cancel','btn') + button(action,'confirmEnd','danger'));
  actions.confirmEnd = () => {
    if (kind === 'forget') host.paired = false;
    retire(kind === 'stop' || !hosting() ? 'off' : 'waiting');
    showHost();
  };
}
Object.assign(actions, {
  hostPage: showHost, devices, details,
  forgetPeer: () => confirmEnd('forget'),
  settings: () => pending('Checking Screen Recording permission…', () => {
    host.issue = '';
    showHost();
    notice('Sample permission granted. Start hosting when ready.');
  }),
  startHosting() {
    if (!validPeer() || hosting()) return;
    if (host.clients && [...host.clients.values()].some(record => !record.grants)) return manageDevices(true);
    pending('Starting hosting…', () => { retire('waiting'); showHost(); });
  },
  requestPairing: pairingPrompt, verifyPIN, access: accessPrompt, approve, launch, expire,
  decline: () => endPairing('Pairing declined. No device was added.'),
  cancelApproval() { retire('waiting'); showHost(); },
  endSession: () => confirmEnd('end'),
  stopHosting() {
    if (active()) return confirmEnd('stop');
    retire('off');
    showHost();
  },
  stopSharing() {
    pauseHostSharing();
    showHost();
    notice('Sharing stopped. The desktop is still connected.');
  },
  dropNetwork() {
    retire('off');
    host.issue = 'network';
    showHost();
  }
});
function pauseHostSharing() {
  for (const key of permissionNames.slice(2)) host.grants[key] = false;
  host.sharingPaused = true;
  clearTransfers();
}
// Escape and cancellation must never leave a pending approval.
sheet.addEventListener('close', () => {
  if (!sheet.open && host.phase === 'pairing' && hostVisible()) actions.decline();
});

const mayShare = key => active() && host.grants[key];
function clipboardRequest(incoming) {
  const key = incoming ? 'receiveText' : 'sendText';
  if (!mayShare(key)) return;
  if (automaticHostSharing()) {
    const flow = incoming ? device() + ' → This Mac' : 'This Mac → ' + device();
    const text = incoming ? sampleText.incoming : sampleText.outgoing;
    $('#hostCopyStatus').textContent = `${flow} · “${text}”`;
    return;
  }
  reviewText('Orchid', incoming, incoming ? sampleText.incoming : sampleText.outgoing, () => {
    if (mayShare(key)) notice(incoming ? 'Copied text from Orchid' : 'Text sent to Orchid');
  });
}
function fileRequest(incoming) {
  const key = incoming ? 'receiveFile' : 'sendFile';
  if (!mayShare(key)) return;
  const file = incoming ? sampleFiles.incoming : sampleFiles.outgoing;
  if (!automaticHostSharing()) return reviewFile('Orchid', incoming, file, beginTransfer);
  if (!incoming) return chooseSharedFile(device(), file, beginTransfer);
  beginTransfer({...file, incoming:true, folder:sharedFolder, name:availableFileName(file.name,host.savedNames)});
}
function clearTransfers() {
  for (const t of Object.values(host.transfers)) clearInterval(t.timer);
  host.transfers = {};
}
function transferStatus([direction,t]) {
  let label = t.incoming ? 'Receiving' : 'Sending';
  let action = button('Cancel','cancelTransfer','btn');
  if (t.status === 'done') {
    label = t.incoming ? 'Saved to ' + t.folder : 'Sent to ' + device();
    action = tool('close','Dismiss','cancelTransfer');
  }
  if (t.status === 'failed') {
    label = 'A file with this name already exists';
    action = button('Cancel','cancelTransfer','btn') + button('Choose Folder…','offerFile','btn');
  }
  return `<div class="transfer-row stackrow" role="status" data-flow="${direction}">${icon('file',22)}
    <div><b>${t.name}</b><small>${label}</small></div>
    ${t.status === 'busy' ? `<progress aria-label="File progress" max="100" value="${t.percent}"></progress>` : ''}
    <div class="push stackrow">${action}</div></div>`;
}
function hostSharingHint() {
  if (host.moonlight) return 'Clipboard and file sharing require Daylight on both devices.';
  if (!automaticHostSharing()) return 'Only approved directions are available. Nothing is sent automatically.';
  return sharingHint(host.grants,device()) || 'Sharing is off for this session.';
}
function sharingHint(grants,name) {
  const hints = [];
  if (grants.sendText || grants.receiveText) hints.push(textSyncNote);
  if (grants.receiveFile) hints.push(fileReceiptNote);
  else if (grants.sendFile) hints.push('Choose a file to send to ' + name + '.');
  return hints.join(' ');
}
function refreshTransfer() {
  if (!hostVisible() || !active()) return;
  const hint = hostSharingHint();
  $('#transfer').innerHTML = Object.entries(host.transfers).map(transferStatus).join('') || `<small>${hint}</small>`;
  for (const b of all('[data-action="offerFile"]')) b.disabled = host.transfers.incoming?.status === 'busy';
  for (const b of all('[data-action="sendFile"]')) b.disabled = host.transfers.outgoing?.status === 'busy';
}
function beginTransfer(t, animate = true) {
  if (!mayShare(t.incoming ? 'receiveFile' : 'sendFile')) return;
  const direction = t.incoming ? 'incoming' : 'outgoing';
  const previous = host.transfers[direction];
  if (previous?.status === 'busy') return;
  const collision = t.incoming && previous?.status === 'failed' && t.folder === previous.folder;
  const transfer = {...t, status:collision ? 'failed' : 'busy', percent:animate ? 0 : 62};
  host.transfers[direction] = transfer;
  refreshTransfer();
  if (!animate || collision) return;
  transfer.timer = setInterval(() => {
    const progress = $(`[data-flow="${direction}"] progress`);
    transfer.percent += 4;
    if (transfer.percent >= 100) {
      clearInterval(transfer.timer);
      transfer.status = 'done';
      if (transfer.incoming && automaticHostSharing()) host.savedNames.add(transfer.name);
      refreshTransfer();
    } else if (progress) progress.value = transfer.percent;
  }, 140);
}
Object.assign(actions, {
  copyOnHost: () => clipboardRequest(false), copyOnOrchid: () => clipboardRequest(true),
  sendText: () => clipboardRequest(false), offerText: () => clipboardRequest(true),
  sendFile: () => fileRequest(false), offerFile: () => fileRequest(true),
  cancelTransfer(b) {
    const direction = b.closest('[data-flow]').dataset.flow;
    clearInterval(host.transfers[direction].timer);
    delete host.transfers[direction];
    refreshTransfer();
  }
});

// Direct links are deterministic starting points for design review.
function previewHost(scene) {
  retire('off');
  host = newHost();
  if (scene.startsWith('device-')) return previewDeviceAccess(scene);
  host.optionalIP = ['any-ip','restricted-ip','any-waiting','any-pin','auto-access','auto-live'].includes(scene);
  if (scene === 'current-setup' || (host.optionalIP && scene !== 'restricted-ip')) host.address = '';
  if (scene === 'permission') host.issue = 'permission';
  else if (scene === 'lost') { host.issue = 'network'; host.paired = true; }
  else if (!['hosting','current-setup','any-ip','restricted-ip'].includes(scene)) {
    host.phase = 'waiting';
    host.paired = !['waiting','pin','any-waiting','any-pin'].includes(scene);
    if (scene === 'expired') host.issue = 'Approval expired. Allow a new session to try again.';
    if (['armed','live','auto-live','incoming','receiving','sent','failed','moonlight'].includes(scene)) {
      host.phase = scene === 'armed' ? 'armed' : 'live';
      host.moonlight = scene === 'moonlight';
      host.grants = host.moonlight ? {sound:true} : Object.fromEntries(permissionNames.map(key => [key,true]));
      if (scene === 'armed') startCountdown(60);
    }
  }
  showHost();
  if (scene === 'pin' || scene === 'any-pin') pairingPrompt();
  if (scene === 'access' || scene === 'auto-access') accessPrompt();
  if (scene === 'current-devices') devices();
  if (scene === 'incoming') fileRequest(true);
  if (['receiving','failed','sent'].includes(scene)) {
    const t = {...sampleFiles.incoming, incoming:true};
    if (scene === 'receiving') beginTransfer(t, !params.has('capture'));
    else { host.transfers.incoming = {...t, status:scene === 'sent' ? 'done' : 'failed'}; refreshTransfer(); }
  }
}
