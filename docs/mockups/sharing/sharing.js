'use strict';

// A verified Daylight desktop. The other Mac and all transfers are simulated.
const sharingScenes = [
  ['sharing','Choose permissions'], ['sharing-loading','Connecting…'], ['sharing-live','Two-way sharing'],
  ['sharing-partial','Limited permissions'], ['sharing-send','Send clipboard text'], ['sharing-inbox','Incoming offers'],
  ['sharing-copy','Copy text from Harbor'], ['sharing-file','Send a file'], ['sharing-receive','Receive a file'],
  ['sharing-progress','Transferring both ways'], ['sharing-saved','Files delivered'], ['sharing-collision','File already exists'],
  ['sharing-empty','No shareable text'], ['sharing-retry','Connection failed'], ['sharing-denied','Host declined'],
  ['sharing-stop','Stop sharing'], ['sharing-ended','Sharing ended']
];
const shareKeys = ['sendText','receiveText','sendFile','receiveFile'];
let clientShare;
function startSharingClient() {
  clientShare = {previous:selected, phase:'choose', requested:{}, grants:{}, offers:new Set(), files:{},
    localText:sampleText.incoming, remoteText:sampleText.outgoing, message:''};
  selected = computer('Harbor', 'harbor.local', true, 'qhd');
}
function clearClientActivity() {
  clearTimeout(clientShare.join);
  for (const file of Object.values(clientShare.files)) clearInterval(file.timer);
  clientShare.files = {};
  clientShare.offers.clear();
  clientShare.grants = {};
  clientShare.message = '';
  session.classList.remove('has-offer');
  handle.setAttribute('aria-label','Show session controls');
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
  const state = clientShare.offers.size ? 'Review incoming items' : clientShare.phase === 'live' ?
    ['Text','File'].map(key => (key === 'Text' ? 'Clipboard' : 'Files') + ' · ' + sharingDirection(clientShare.grants,key)).join('\n') :
    clientShare.phase === 'joining' ? 'Connecting…' : 'Sharing off';
  return 'Clipboard & Files · Harbor\n' + state;
}
// ⌘C and ⌘V in the sample editor stay on the remote Mac. Only a confirmed offer crosses Macs.
function remoteShortcut(source, paste) {
  if (paste) {
    source.textContent = clientShare.remoteText;
    selectLine(selectedLine);
  } else clientShare.remoteText = source.textContent;
  notice(paste ? 'Pasted on Harbor' : 'Copied on Harbor');
}

function permissionPanel() {
  const {requested, phase} = clientShare;
  return `<p>Choose what this Mac can share with Harbor.</p>
    <div class="client-grants">${sharingPermissions('Harbor', requested)}</div>
    ${phase === 'retry' ? '<p class="share-error" role="alert">Couldn’t reach sharing on Harbor. Check the connection and try again. Your desktop is still connected.</p>' :
      '<p>Both Macs must allow each direction. You’ll review each item before sending or receiving it.</p>'}
    <footer>${button(phase === 'retry' ? 'Try Again' : 'Allow for This Session','joinSharing','primary',
      Object.values(requested).some(Boolean) ? '' : 'disabled')}</footer>`;
}
function liveRow(key, label, symbol) {
  const {grants,files} = clientShare;
  const status = sharingDirection(grants,key);
  const sending = key === 'File' && fileBusy(files.outgoing);
  return `<div class="share-row">${icon(symbol,20)}<div><b>${label}</b><small>${status}</small></div>
    ${grants['send' + key] ? button('Send ' + key + '…','clientSend','btn',
      `data-kind="${key}" ${sending ? 'disabled' : ''}`) : ''}</div>`;
}
function livePanel() {
  const {requested, grants, offers, files, message} = clientShare;
  const limited = shareKeys.some(key => requested[key] && !grants[key]);
  const pending = [...offers].map(key =>
    `<div class="share-row">${icon(key === 'Text' ? 'clipboard' : 'file',18)}
      <div><b>${key === 'Text' ? 'Clipboard text' : sampleFiles.outgoing.name}</b><small>From Harbor</small></div>
      ${button('Review…','clientReview','primary',`data-kind="${key}" aria-label="Review ${key.toLowerCase()} from Harbor"`)}</div>`).join('');
  const transfers = Object.entries(files).map(fileProgress).join('');
  return `${pending ? `<div class="share-items inbox">${pending}</div>` : ''}
    <div class="share-items">${liveRow('Text','Clipboard','clipboard')}${liveRow('File','Files','folder')}</div>
    ${transfers ? `<div class="share-items">${transfers}</div>` : ''}
    ${message ? `<p role="status">${message}</p>` : ''}
    ${limited ? '<p>Harbor allowed only some directions. Reconnect to change permissions.</p>' : ''}
    <footer class="spread"><small>${icon('lock',13)} This session only</small>${button('Stop Sharing…','clientStop','btn')}</footer>`;
}
function sharingBody() {
  switch (clientShare.phase) {
  case 'choose': case 'retry': return permissionPanel();
  case 'joining': return `<div class="stackrow" role="status"><i class="spinner"></i>Checking permissions with Harbor…</div>
    <footer>${button('Cancel','clientCancelJoin','btn')}</footer>`;
  case 'live': return livePanel();
  case 'denied': return '<p role="status">Harbor didn’t allow these directions. Ask the host to allow sharing and reconnect. Your desktop is still connected.</p>';
  case 'ended': return '<p role="status">Sharing stopped. Your desktop is still connected. Reconnect to request sharing again.</p>';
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
  const {offers, grants, files} = clientShare;
  session.classList.toggle('has-offer', offers.size > 0);
  handle.setAttribute('aria-label', offers.size ? 'Show session controls. Incoming sharing request' : 'Show session controls');
  updateTools();
  const simulate = key => grants['receive' + key] ? button('Offer ' + key,'simulateOffer','btn',
    `data-kind="${key}" ${offers.has(key) || (key === 'File' && files.incoming && files.incoming.status !== 'done') ? 'disabled' : ''}`) : '';
  $('#simulator').innerHTML = clientCan('receive') ? 'Harbor ' + simulate('Text') + simulate('File') : '';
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
    modal('Stop Sharing with Harbor?', '<p>This cancels unfinished transfers. Your desktop stays connected. To share again, reconnect and approve a new session.</p>',
      button('Cancel','cancel','btn','autofocus') + button('Stop Sharing','clientEnd','danger'));
  },
  clientEnd() {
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

function offerToClient(kind) {
  if (!clientShare.grants['receive' + kind]) return;
  if (kind === 'Text') clientShare.offeredText = clientShare.remoteText;
  clientShare.offers.add(kind);
  refreshClient();
  if (!panel) notice('Harbor offered ' + (kind === 'Text' ? 'text' : 'a file') + '. Open Clipboard & Files to review.');
}
function clientText(incoming) {
  const text = incoming ? clientShare.offeredText : clientShare.localText;
  if (!text) {
    clientShare.message = 'No shareable text. Copy plain text up to 32 KiB and try again.';
    refreshClient();
    return;
  }
  openClientSheet();
  reviewText('Harbor', incoming, text, () => {
    if (incoming) clientShare.localText = text;
    else clientShare.remoteText = text; // The simulated host accepts this offer.
    clientShare.message = incoming ? 'Copied text from Harbor.' : 'Text sent to Harbor.';
  });
}
function clientFile(incoming) {
  const file = incoming ? {...sampleFiles.outgoing, folder:'Downloads'} : sampleFiles.incoming;
  const conflict = incoming && clientShare.files.incoming?.status === 'collision' ? clientShare.files.incoming : null;
  if (conflict) delete clientShare.files.incoming;
  openClientSheet();
  reviewFile('Harbor', incoming, file, transfer => {
    if (conflict && conflict.folder === transfer.folder) clientShare.files.incoming = conflict;
    else beginClientFile(transfer);
  });
}
function fileBusy(file) {
  return file?.status === 'moving' || file?.status === 'waiting';
}
function fileProgress([flow,file]) {
  const {name,size,folder,incoming,status,percent} = file;
  const detail = {
    waiting:'Waiting for Harbor to accept…',
    moving:(incoming ? 'Receiving' : 'Sending') + ' · ' + size,
    collision:'Already in ' + folder,
    done:incoming ? 'Saved to ' + folder : 'Sent to Harbor'
  }[status];
  const progress = status === 'moving' ? `<progress aria-label="${detail}" max="100" value="${percent}"></progress>` : '';
  const action = status === 'collision' ? button('Choose Folder…','clientFolder','btn') : '';
  const cancel = status === 'done' ? tool('close','Dismiss','clientCancelFile') :
    button('Cancel','clientCancelFile','link',`aria-label="Cancel transfer of ${name}"`);
  return `<div class="share-row transfer ${status}" data-flow="${flow}" role="status">
    ${icon(status === 'collision' ? 'alert' : status === 'done' ? 'circle' : 'file',18)}
    <div><b>${name}</b><small>${detail}</small>${progress}</div>${action}${cancel}</div>`;
}
function beginClientFile(transfer, percent = 0, status = transfer.incoming ? 'moving' : 'waiting') {
  const flow = transfer.incoming ? 'incoming' : 'outgoing';
  if (fileBusy(clientShare.files[flow])) return;
  const file = {...transfer, percent, status};
  clientShare.files[flow] = file;
  refreshClient();
  if (params.has('capture') || !fileBusy(file)) return;
  const start = performance.now() + (status === 'waiting' ? 900 : 0);
  file.timer = setInterval(() => {
    const elapsed = performance.now() - start;
    if (elapsed < 0) return;
    file.percent = Math.min(100, percent + Math.floor(elapsed / 50));
    if (file.percent >= 100) {
      clearInterval(file.timer);
      file.status = 'done';
      refreshClient();
      if (!panel) notice(file.incoming ? 'Saved to ' + file.folder : 'File sent to Harbor');
      return;
    }
    if (file.status === 'waiting') {
      file.status = 'moving';
      refreshClient();
    }
    const meter = $(`[data-flow="${flow}"] progress`,pop);
    if (meter) meter.value = file.percent;
  }, 150);
}
Object.assign(actions, {
  simulateOffer: b => offerToClient(b.dataset.kind),
  clientSend(b) {
    const kind = b.dataset.kind;
    if (!clientShare.grants['send' + kind]) return;
    if (kind === 'Text') clientText(false);
    else clientFile(false);
  },
  clientReview(b) {
    const kind = b.dataset.kind;
    if (!clientShare.offers.delete(kind)) return;
    if (kind === 'Text') clientText(true);
    else clientFile(true);
  },
  clientFolder: () => clientFile(true),
  clientCancelFile(b) {
    const flow = b.closest('[data-flow]').dataset.flow;
    const file = clientShare.files[flow];
    clearInterval(file.timer);
    if (file.status !== 'done') clientShare.message = 'Transfer cancelled. No file was saved.';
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
  const incoming = {...sampleFiles.outgoing, folder:'Downloads', incoming:true};
  const outgoing = {...sampleFiles.incoming, incoming:false};
  switch (scene) {
  case 'sharing-inbox':
    offerToClient('Text');
    offerToClient('File');
    break;
  case 'sharing-send': clientText(false); break;
  case 'sharing-copy': clientShare.offeredText = clientShare.remoteText; clientText(true); break;
  case 'sharing-file': clientFile(false); break;
  case 'sharing-receive': clientFile(true); break;
  case 'sharing-stop': actions.clientStop(); break;
  case 'sharing-collision': beginClientFile(incoming,0,'collision'); break;
  case 'sharing-empty': clientShare.localText = ''; clientText(false); break;
  case 'sharing-progress': case 'sharing-saved': {
    const status = scene === 'sharing-saved' ? 'done' : 'moving';
    beginClientFile(incoming,62,status);
    beginClientFile(outgoing,31,status);
    break;
  }
  }
}
