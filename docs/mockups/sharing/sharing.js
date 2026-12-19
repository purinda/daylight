'use strict';

// A verified Daylight desktop. The other Mac and all transfers are simulated.
const sharingScenes = [
  ['sharing','Choose permissions'], ['sharing-loading','Connecting…'], ['sharing-live','Two-way sharing'],
  ['sharing-partial','Limited permissions'], ['sharing-send','Copied on this Mac'], ['sharing-copy','Copied on Harbor'],
  ['sharing-file','Choose a file'], ['sharing-inbox','Incoming file'], ['sharing-receive','File saved'],
  ['sharing-progress','Transferring both ways'], ['sharing-saved','Files delivered'], ['sharing-collision','Both copies saved'],
  ['sharing-empty','Empty clipboard'], ['sharing-protected','Protected text'], ['sharing-retry','Connection failed'], ['sharing-denied','Host declined'],
  ['sharing-stop','Stop sharing'], ['sharing-ended','Sharing ended']
];
const shareKeys = ['sendText','receiveText','sendFile','receiveFile'];
let clientShare;
function startSharingClient() {
  clientShare = {previous:selected, phase:'choose', requested:{}, grants:{}, files:{}, savedNames:new Set(),
    localText:sampleText.incoming, remoteText:sampleText.outgoing, lastCopy:'', message:''};
  selected = computer('Harbor', 'harbor.local', true, 'qhd');
}
function clearClientActivity() {
  clearTimeout(clientShare.join);
  for (const file of Object.values(clientShare.files)) clearInterval(file.timer);
  clientShare.files = {};
  clientShare.grants = {};
  clientShare.lastCopy = '';
  clientShare.message = '';
}
function resetSharingClient() {
  if (!clientShare) return;
  clearClientActivity();
  selected = clientShare.previous;
  clientShare = null;
}
function clientCan(direction) {
  return clientShare.grants[direction + 'Text'] || clientShare.grants[direction + 'File'];
}
function sharingTitle() {
  const state = clientShare.phase === 'live' ?
    ['Text','File'].map(key => (key === 'Text' ? 'Clipboard' : 'Files') + ' · ' + sharingDirection(clientShare.grants,key)).join('\n') :
    clientShare.phase === 'joining' ? 'Connecting…' : 'Sharing off';
  return 'Clipboard & Files · Harbor\n' + state;
}
// Only a new user copy enters this path. Applying a synced change never triggers another copy.
function copyInSample(remote, text, protectedItem = false) {
  const from = remote ? 'remoteText' : 'localText';
  const to = remote ? 'localText' : 'remoteText';
  const granted = clientShare.grants[remote ? 'receiveText' : 'sendText'];
  const eligible = !protectedItem && text && new TextEncoder().encode(text).length <= 32768;
  clientShare[from] = protectedItem ? '' : text;
  if (granted && eligible) clientShare[to] = text;
  if (granted) {
    clientShare.lastCopy = eligible ? (remote ? 'Last copy · Harbor → This Mac' : 'Last copy · This Mac → Harbor') :
      protectedItem ? 'Protected text skipped' : text ? 'Text over 32 KiB skipped' : 'Empty clipboard skipped';
    const status = $('#lastCopy',pop);
    if (status) {
      status.textContent = clientShare.lastCopy;
      status.hidden = false;
    }
  }
  displaySampleClipboards();
}
function remoteShortcut(source, paste) {
  if (paste) {
    source.textContent = clientShare.remoteText;
    selectLine(selectedLine);
  } else copyInSample(true,source.textContent);
}

// These two readouts live below the mock window. They only ever contain sample data.
function displaySampleClipboards() {
  $('#macSample').textContent = clientShare.localText || 'Empty';
  $('#hostSample').textContent = clientShare.remoteText || 'Empty';
}
function simulateSharing() {
  const {grants,files} = clientShare;
  const board = (name,id,action) => `<div class="sample-board"><b>${name}</b>
    <output aria-label="${name} sample clipboard" id="${id}"></output>
    ${button('Copy sample',action,'btn',`aria-label="Copy sample on ${name}"`)}</div>`;
  $('#simulator').innerHTML = board('This Mac','macSample','sampleMacCopy') + board('Harbor','hostSample','sampleHostCopy') +
    (grants.receiveFile ? button('File from Harbor','sampleHostFile','btn',fileBusy(files.incoming) ? 'disabled' : '') : '');
  displaySampleClipboards();
}

function permissionPanel() {
  const {requested, phase} = clientShare;
  return `<p>Choose what this Mac can share with Harbor.</p>
    <div class="client-grants">${sharingPermissions('Harbor', requested)}</div>
    <p>${automaticSharingNote}</p>
    ${phase === 'retry' ? '<p class="share-error" role="alert">Couldn’t reach sharing on Harbor. Check the connection and try again. Your desktop is still connected.</p>' : ''}
    <footer>${button(phase === 'retry' ? 'Try Again' : 'Allow for This Session','joinSharing','primary',
      Object.values(requested).some(Boolean) ? '' : 'disabled')}</footer>`;
}
function liveRow(key, label, symbol) {
  const {grants,files,lastCopy} = clientShare;
  const status = sharingDirection(grants,key);
  const clipboard = key === 'Text';
  const detail = clipboard ? `<small id="lastCopy" role="status" ${lastCopy ? '' : 'hidden'}>${lastCopy}</small>` :
    grants.receiveFile ? `<small>Save to ${sharedFolder}</small>` : '';
  const action = clipboard ? (clientCanSync() ? `<span class="automatic">${icon('circle',14)} Automatic</span>` : '') :
    grants.sendFile ? button('Send File…','clientSendFile','btn',fileBusy(files.outgoing) ? 'disabled' : '') : '';
  return `<div class="share-row">${icon(symbol,20)}<div><b>${label}</b><small>${status}</small>${detail}</div>${action}</div>`;
}
function clientCanSync() {
  return clientShare.grants.sendText || clientShare.grants.receiveText;
}
function livePanel() {
  const {requested, grants, files, message} = clientShare;
  const limited = shareKeys.some(key => requested[key] && !grants[key]);
  const limits = clientShare.saved ? 'Change access for this Mac in Paired Devices on Harbor.' :
    'Harbor allowed only some directions. Reconnect to change permissions.';
  const transfers = Object.entries(files).map(fileProgress).join('');
  return `<div class="share-items">${liveRow('Text','Clipboard','clipboard')}${liveRow('File','Files','folder')}</div>
    ${transfers ? `<div class="share-items">${transfers}</div>` : ''}
    ${message ? `<p role="status">${message}</p>` : ''}
    ${limited ? `<p>${limits}</p>` : ''}
    <footer class="spread"><small>${icon('lock',13)} ${clientShare.saved ? 'Saved on Harbor' : 'This session only'}</small>${button('Stop Sharing…','clientStop','btn')}</footer>`;
}
function sharingBody() {
  switch (clientShare.phase) {
  case 'choose': case 'retry': return permissionPanel();
  case 'joining': return `<div class="stackrow" role="status"><i class="spinner"></i>Checking permissions with Harbor…</div>
    <footer>${button('Cancel','clientCancelJoin','btn')}</footer>`;
  case 'live': return livePanel();
  case 'denied': return clientShare.saved ?
    '<p role="status">Sharing is off for this Mac. Change access in Paired Devices on Harbor.</p>' :
    '<p role="status">Harbor didn’t allow these directions. Ask the host to allow sharing and reconnect. Your desktop is still connected.</p>';
  case 'ended': return clientShare.saved ?
    '<p role="status">Sharing stopped. The desktop stays connected. Your saved settings apply next time you connect.</p>' :
    '<p role="status">Sharing stopped. Your desktop is still connected. Reconnect to request sharing again.</p>';
  }
}
function showSharing() {
  capture(false);
  popover('clipboard', `<header class="spread"><h3>Clipboard &amp; Files</h3>
    ${clientShare.phase === 'live' ? '<span class="peer"><i class="status ready"></i> Harbor</span>' : ''}
    ${tool('close','Close Clipboard &amp; Files','dismiss')}</header>${sharingBody()}`);
  pop.classList.add('client-sharing');
  pop.scrollTop = 0;
  positionPanel();
  for (const box of all('.client-grants input')) box.onchange = () => {
    clientShare.requested[box.id] = box.checked;
    $('[data-action=joinSharing]',pop).disabled = !Object.values(clientShare.requested).some(Boolean);
  };
}
function refreshClient() {
  updateTools();
  simulateSharing();
  if (panel === 'clipboard') showSharing();
}
function applyClientGrants(hostGrants) {
  const {requested} = clientShare;
  for (const key of shareKeys) {
    const opposite = key.startsWith('send') ? key.replace('send','receive') : key.replace('receive','send');
    clientShare.grants[key] = !!(requested[key] && hostGrants[opposite]);
  }
  clientShare.phase = clientCan('send') || clientCan('receive') ? 'live' : 'denied';
  refreshClient();
}
const allowAll = Object.fromEntries(shareKeys.map(key => [key,true]));
Object.assign(actions, {
  joinSharing() {
    clientShare.phase = 'joining';
    refreshClient();
    clientShare.join = setTimeout(() => applyClientGrants(allowAll), 820);
  },
  clientCancelJoin() {
    clearTimeout(clientShare.join);
    clientShare.phase = 'choose';
    refreshClient();
  },
  clientStop() {
    openClientSheet();
    const next = clientShare.saved ? 'Your saved settings apply next time you connect.' :
      'To share again, reconnect and approve a new session.';
    modal('Stop Sharing with Harbor?', `<p>This cancels unfinished transfers. Your desktop stays connected. ${next}</p>`,
      button('Cancel','cancel','btn','autofocus') + button('Stop Sharing','clientEnd','danger'));
  },
  clientEnd() {
    if (clientShare.saved) pauseHostSharing();
    clearClientActivity();
    clientShare.phase = 'ended';
    sheet.close();
    refreshClient();
  }
});

function openClientSheet() {
  clientShare.showingSheet = true;
  dismiss();
  reveal();
}
sheet.addEventListener('close', () => {
  if (!clientShare?.showingSheet || sheet.open) return;
  clientShare.showingSheet = false;
  refreshClient();
  showSharing();
  command('clipboard').focus({preventScroll:true});
});

function fileBusy(file) {
  return file?.status === 'moving';
}
function fileProgress([flow,file]) {
  const {name,size,folder,incoming,status,percent} = file;
  const detail = fileBusy(file) ? (incoming ? 'Receiving' : 'Sending') + ' · ' + size :
    incoming ? 'Saved to ' + folder : 'Sent to Harbor';
  const progress = fileBusy(file) ? `<progress aria-label="${detail}" max="100" value="${percent}"></progress>` : '';
  const cancel = status === 'done' ? tool('close','Dismiss','clientCancelFile') :
    button('Cancel','clientCancelFile','link',`aria-label="Cancel transfer of ${name}"`);
  return `<div class="share-row transfer ${status}" data-flow="${flow}" role="status">
    ${icon(status === 'done' ? 'circle' : 'file',18)}
    <div><b>${name}</b><small>${detail}</small>${progress}</div>${cancel}</div>`;
}
function completeClientFile(file) {
  file.status = 'done';
  if (!file.incoming) return;
  const saved = availableFileName(file.name, clientShare.savedNames);
  if (saved !== file.name) clientShare.message = 'Both copies kept. The original file is unchanged.';
  clientShare.savedNames.add(saved);
  file.name = saved;
}
function beginClientFile(transfer, percent = 0) {
  const flow = transfer.incoming ? 'incoming' : 'outgoing';
  if (!clientShare.grants[transfer.incoming ? 'receiveFile' : 'sendFile'] || fileBusy(clientShare.files[flow])) return;
  const file = {...transfer, percent, status:'moving'};
  clientShare.files[flow] = file;
  clientShare.message = '';
  if (percent >= 100) completeClientFile(file);
  refreshClient();
  if (params.has('capture') || !fileBusy(file)) return;
  const start = performance.now();
  file.timer = setInterval(() => {
    file.percent = Math.min(100, percent + Math.floor((performance.now() - start) / 50));
    if (file.percent >= 100) {
      clearInterval(file.timer);
      completeClientFile(file);
      refreshClient();
      if (!panel) notice(file.incoming ? 'Saved to ' + file.folder : 'File sent to Harbor');
      return;
    }
    const meter = $(`[data-flow="${flow}"] progress`,pop);
    if (meter) meter.value = file.percent;
  }, 150);
}
function incomingSample() {
  return {...sampleFiles.outgoing, folder:sharedFolder, incoming:true};
}
Object.assign(actions, {
  sampleMacCopy() {
    const next = clientShare.localText === sampleText.incoming ? 'North ridge · 09:30' : sampleText.incoming;
    copyInSample(false,next);
  },
  sampleHostCopy() {
    const next = clientShare.remoteText === sampleText.outgoing ? 'Summit trail · 6 km' : sampleText.outgoing;
    copyInSample(true,next);
  },
  sampleHostFile: () => beginClientFile(incomingSample()),
  clientSendFile() {
    if (!clientShare.grants.sendFile || fileBusy(clientShare.files.outgoing)) return;
    openClientSheet();
    chooseSharedFile('Harbor',sampleFiles.incoming,file => beginClientFile(file));
  },
  clientCancelFile(b) {
    const flow = b.closest('[data-flow]').dataset.flow;
    const file = clientShare.files[flow];
    clearInterval(file.timer);
    clientShare.message = fileBusy(file) ? 'Transfer cancelled. No file was saved.' : '';
    delete clientShare.files[flow];
    refreshClient();
  }
});

function previewSharing(scene) {
  openSession('sharing');
  const off = scene === 'sharing' || scene === 'sharing-ended';
  if (!off) clientShare.requested = {...allowAll};
  switch (scene) {
  case 'sharing': break;
  case 'sharing-loading': actions.joinSharing(); break;
  case 'sharing-retry': clientShare.phase = 'retry'; break;
  case 'sharing-ended': clientShare.phase = 'ended'; break;
  case 'sharing-denied': applyClientGrants({}); break;
  case 'sharing-partial': applyClientGrants({sendText:true,receiveFile:true}); break;
  default: applyClientGrants(allowAll);
  }
  refreshClient();
  showSharing();
  switch (scene) {
  case 'sharing-send': actions.sampleMacCopy(); break;
  case 'sharing-copy': actions.sampleHostCopy(); break;
  case 'sharing-file': actions.clientSendFile(); break;
  case 'sharing-inbox': beginClientFile(incomingSample(),42); break;
  case 'sharing-receive': beginClientFile(incomingSample(),100); break;
  case 'sharing-stop': actions.clientStop(); break;
  case 'sharing-collision':
    clientShare.savedNames.add(sampleFiles.outgoing.name);
    beginClientFile(incomingSample(),100);
    break;
  case 'sharing-empty': copyInSample(false,''); break;
  case 'sharing-protected': copyInSample(false,'',true); break;
  case 'sharing-progress': case 'sharing-saved': {
    const done = scene === 'sharing-saved';
    beginClientFile(incomingSample(),done ? 100 : 62);
    beginClientFile({...sampleFiles.incoming, incoming:false},done ? 100 : 31);
    break;
  }
  }
}
