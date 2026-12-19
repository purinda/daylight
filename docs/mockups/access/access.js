'use strict';

// These offline fixtures identify clients by their full sample certificate fingerprints.
// Names and the IPs that appear in the simulator are display information only.
const cedarID = '4F AA 80 2D E3 6D B3 09  2A 78 4C 43 AE 6F 32 7B  80 95 D1 11 4D 91 ED E0  36 44 3B 67 59 DC 1A 7C';
const accessPeers = new Map([[deviceID, {name:'Orchid', octet:42}], [cedarID, {name:'Cedar', octet:58}]]);
const accessKeys = ['connections', ...permissionNames];
const defaultAccess = () => Object.fromEntries(accessKeys.map(key => [key,true]));
const clientAddress = id => interfaces[host.route].example.replace(/\d+$/,String(accessPeers.get(id).octet));
const shortID = id => id.slice(0,17);

hostScenes.push(
  ['device-setup','Saved access · Setup'], ['device-pin','Saved access · Pair'],
  ['device-ready','Saved access · Ready'], ['device-settings','Saved access · Options'],
  ['device-live','Saved access · Connected'], ['device-blocked','Saved access · Blocked'],
  ['device-upgrade','Saved access · Review']
);

function rememberDevice(id, grants) {
  host.clients.set(id,{name:accessPeers.get(id).name, grants});
  host.paired = true;
}
function allowedDevices() {
  return [...host.clients].filter(([id,client]) => client.grants?.connections &&
    (!host.address || host.address === clientAddress(id)));
}
function savedAccessHint() {
  const allowed = allowedDevices();
  if (!allowed.length) return 'No paired devices currently meet both access requirements.';
  return allowed.map(([,client]) => client.name).join(' and ') + ' can connect without another approval while hosting is on.';
}
function savedAccessSimulator() {
  return [...accessPeers].map(([id,peer]) => {
    const paired = host.clients.has(id);
    const action = paired ? 'connectDevice' : 'pairDevice';
    const label = paired ? 'Connect as ' + peer.name : 'Pair ' + peer.name;
    return button(label,action,paired || !host.paired ? 'primary' : 'btn',`data-cert="${id}"`);
  }).join('') + (host.clients.size < accessPeers.size ? `<span>Sample PIN <b>${samplePIN}</b></span>` : '');
}
function requestDevice(id, pair) {
  if (!host.clients || host.phase !== 'waiting' || !accessPeers.has(id)) return;
  host.issue = '';
  const client = host.clients.get(id);
  if (host.address && host.address !== clientAddress(id)) {
    host.issue = `${clientAddress(id)} is blocked. Only ${host.address} can request access.`;
  } else if (pair && !client) {
    return pairDevice(id);
  } else if (client?.grants?.connections) {
    host.activeID = id;
    host.phase = 'live';
    host.grants = {...client.grants};
  } else {
    host.issue = 'Connection blocked. Check this device’s access in Paired Devices.';
  }
  showHost();
}
actions.connectDevice = b => requestDevice(b.dataset.cert,false);
actions.pairDevice = b => requestDevice(b.dataset.cert,true);

function certificateDetails(id) {
  return `<details class="device-cert"><summary>Certificate <code>${shortID(id)}</code></summary>
    <code>${id}</code></details>`;
}
function optionsNote(name,grants) {
  if (!grants.connections) return 'This device stays paired. Its settings are kept while access is blocked.';
  return sharingHint(grants,name) || 'Clipboard and file sharing are off for this device.';
}
function deviceOptions(name,grants) {
  const option = (key,label,symbol) => `<label class="spread">
    <span class="label">${icon(symbol)}${label}</span>${toggle(key,label,grants[key])}</label>`;
  return `<div class="device-options">
    ${option('connections','Allow Connections','display')}
    <fieldset ${grants.connections ? '' : 'disabled'} aria-label="Options for ${name}">
      ${option('input','Keyboard and mouse','keyboard')}${option('sound','System audio','speaker')}
      <div class="device-grants">${sharingPermissions(name,grants)}</div>
    </fieldset></div><small class="access-note">${optionsNote(name,grants)}</small>`;
}
function readDeviceOptions() {
  return Object.fromEntries(accessKeys.map(key => [key, $('#'+key,sheet).checked]));
}
function observeOptions(name,change) {
  $('.device-options',sheet).onchange = () => {
    const grants = readDeviceOptions();
    $('.device-options fieldset',sheet).disabled = !grants.connections;
    $('.access-note',sheet).textContent = optionsNote(name,grants);
    change(grants);
  };
}

function pairDevice(id) {
  host.phase = 'pairing';
  host.requestID = id;
  const {name} = accessPeers.get(id);
  modal('Pair ' + name + '?', `<div class="access-grid pairing">
    <div class="requester">
      <div class="stackrow">${icon('laptop',35)}<div><h3>${name}</h3><p>${clientAddress(id)}</p></div></div>
      ${certificateDetails(id)}
      <label for="pin">Enter the four-digit PIN shown on ${name}.</label>
      <input id="pin" type="text" inputmode="numeric" autofocus maxlength="4" autocomplete="off" placeholder="– – – –">
      <small>Only pair a device you recognise.</small>
    </div>
    <div><p id="pairNote">${pairingNotice(name,true)}</p>${deviceOptions(name,defaultAccess())}</div>
    </div>`, '<small>Expires in <b data-countdown></b></small>' + button('Decline','decline','btn') +
    button('Pair &amp; Allow','verifyPIN','primary','disabled'), 'device-access');
  const pair = $('[data-action=verifyPIN]',sheet);
  $('#pin',sheet).oninput = e => pair.disabled = !/^\d{4}$/.test(e.target.value);
  observeOptions(name,grants => {
    $('#pairNote').textContent = pairingNotice(name,grants.connections);
    pair.textContent = grants.connections ? 'Pair & Allow' : 'Pair Only';
  });
  startCountdown(90);
}
function pairingNotice(name,allowed) {
  return allowed ? `${name} can see your screen whenever you start hosting, without asking again. Change access in Paired Devices.` :
    `${name} will be paired. Turn on Allow Connections in Paired Devices before it can see your screen.`;
}

function manageDevices(starting = false) {
  if (!host.clients.size) {
    modal('Paired Devices', '<p>No paired devices. Start hosting, then pair from the device you want to allow.</p>',button('Done','cancel','primary'));
    return;
  }
  const drafts = new Map([...host.clients].map(([id,client]) =>
    [id, client.grants ? {...client.grants} : {...defaultAccess(),connections:false}]));
  const changed = id => accessKeys.some(key => drafts.get(id)[key] !== host.clients.get(id).grants?.[key]);
  const disconnect = () => host.activeID && changed(host.activeID);
  const list = [...drafts.keys()];
  const first = list.find(id => !host.clients.get(id).grants) || host.activeID || list[0];
  function update() {
    const save = $('[data-action=saveDevices]',sheet);
    save.disabled = !list.some(changed);
    save.textContent = starting ? 'Save & Start Hosting' : disconnect() ? 'Save & Disconnect' : 'Save';
    $('#saveNote').textContent = disconnect() ? 'Saving ends the active session and cancels transfers.' :
      'Settings stay in effect until you change them or forget the device.';
    for (const row of all('.client-entry',sheet)) {
      const id = row.dataset.cert;
      const status = !host.clients.get(id).grants ? 'Needs review' : host.activeID === id ? 'Connected' :
        drafts.get(id).connections ? 'Allowed' : 'Blocked';
      $('small',row).textContent = status;
    }
  }
  function edit(id) {
    const name = host.clients.get(id).name;
    const clientList = list.map(cert => button(`${icon('laptop',21)}
      <span>${host.clients.get(cert).name}<small></small></span>`,'editDevice','client-entry',
      `aria-current="${cert === id}" data-cert="${cert}"`)).join('');
    const info = !host.clients.get(id).grants ? 'This device was paired before saved access. Leave connections off to keep it blocked.' :
      'Allow this device to see your screen whenever hosting is on, without asking again.';
    modal(starting ? 'Review Paired Devices' : 'Paired Devices', `<div class="access-grid">
      <div class="device-list">${clientList}
        ${button('Forget Device…','forgetDevice','forget')}</div>
      <div><div class="spread client-heading"><h3>${name}</h3>${certificateDetails(id)}</div>
        <p>${info}</p>${deviceOptions(name,drafts.get(id))}</div></div>`,
      '<small id="saveNote" role="status"></small>' + button('Cancel','cancel','btn') +
      button('Save','saveDevices','primary'), 'device-access');
    observeOptions(name,grants => { drafts.set(id,grants); update(); });
    actions.editDevice = b => edit(b.dataset.cert);
    actions.forgetDevice = () => {
      const effect = host.activeID === id ? 'This ends the active session and cancels transfers. ' : '';
      modal('Forget ' + name + '?', `<p>${effect}${name} will need to pair again. Unsaved changes will be discarded.</p>`,
        button('Cancel','backToDevices','btn','autofocus') + button('Forget Device','removeDevice','danger'));
      actions.backToDevices = () => edit(id);
      actions.removeDevice = () => {
        if (host.activeID === id) retire('waiting');
        host.clients.delete(id);
        host.paired = host.clients.size > 0;
        showHost();
      };
    };
    actions.saveDevices = () => {
      if (disconnect()) retire('waiting');
      for (const [cert,grants] of drafts) rememberDevice(cert,grants);
      host.issue = '';
      showHost();
      if (starting) actions.startHosting();
    };
    update();
  }
  edit(first);
}

function previewDeviceAccess(scene) {
  host.clients = new Map();
  host.optionalIP = true;
  host.address = '';
  if (!['device-setup','device-upgrade'].includes(scene)) host.phase = 'waiting';
  if (scene === 'device-upgrade') rememberDevice(deviceID,null);
  if (['device-ready','device-live','device-settings','device-blocked'].includes(scene)) {
    rememberDevice(deviceID,{...defaultAccess(),connections:scene !== 'device-blocked'});
    rememberDevice(cedarID,{...defaultAccess(),input:false,sendText:false,receiveFile:false});
  }
  showHost();
  if (scene === 'device-pin') requestDevice(deviceID,true);
  if (scene === 'device-live') requestDevice(deviceID,false);
  if (scene === 'device-settings' || scene === 'device-blocked') manageDevices();
  if (scene === 'device-upgrade') actions.startHosting();
}

// The client preview represents Orchid connecting to Harbor. Its permissions
// are the reverse of Harbor's directions, just like in the per-session example.
const savedHarbor = computer('Harbor','harbor.local',true,'qhd');
sharingScenes.push(['saved-connect','Saved access · Connect'], ['saved-client','Saved access · Sharing'],
  ['saved-limited','Saved access · Limited'], ['saved-ended','Saved access · Stopped']);

function savedPicker() {
  resetSession();
  selected = savedHarbor;
  showComputers();
}
function openSavedClient(panelOpen = false) {
  if (host.phase === 'waiting') requestDevice(deviceID,false);
  if (host.activeID !== deviceID) {
    savedPicker();
    const hint = !hosting() ? 'Start hosting in Daylight on Harbor and try again.' :
      active() ? 'Another device is connected. Wait for it to disconnect and try again.' :
      'Check Paired Devices and the allowed IP address on Harbor.';
    modal('Couldn’t connect to Harbor', `<p>${hint}</p>`,button('Done','cancel','primary'));
    return;
  }
  selected = savedHarbor;
  openSession('sharing');
  clientShare.saved = true;
  capture(true);
  clientShare.requested = {...allowAll};
  applyClientGrants(host.grants);
  if (host.sharingPaused) {
    clientShare.phase = 'ended';
    refreshClient();
  }
  if (panelOpen) showSharing();
}
function previewSavedClient(scene) {
  previewHost('device-ready');
  if (scene === 'saved-connect') return savedPicker();
  if (scene === 'saved-limited') rememberDevice(deviceID,{...defaultAccess(),input:false,receiveText:false,sendFile:false});
  openSavedClient(true);
  if (scene === 'saved-ended') actions.clientEnd();
}
actions.savedPicker = savedPicker;
actions.connectSaved = () => pending('Opening Desktop on Harbor…', () => openSavedClient());
