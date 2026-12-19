const connect = async () => { click('connectSaved'); await wait(1050); };
const joined = () => !find('#session').hidden && !find('#sheet').open && !control('joinSharing');
const panelHas = text => !find('#popover').hidden && find('#popover').innerText.includes(text);
const local = () => find('#macSample').textContent;
const remote = () => find('#hostSample').textContent;
const switchTo = view => find('[data-view="' + view + '"]').click();
const edit = ids => {
  click('devices');
  for (const id of ids) find('#sheet #' + id).click();
  click('saveDevices');
};

check(find('#content').innerText.includes('Paired · Daylight') && find('#content').innerText.includes('automatically'),
  'Disclose automatic sharing in the paired client picker');
click('connectSaved');
click('cancel');
check(find('#session').hidden, 'Cancelling the connection leaves the desktop closed');
await connect();
check(joined() && find('#popover').hidden && local() !== remote(), 'Connect opens the desktop without a sharing prompt or initial copy');
click('sampleHostCopy');
check(local() === remote() && joined(), 'A new host copy arrives before opening the panel');
click('sampleMacCopy');
check(local() === remote() && joined(), 'A new client copy reaches the host');
click('clipboard');
check(panelHas('Saved on Harbor') && panelHas('Both directions') && control('clientStop'), 'Review access and stop sharing');
click('sampleHostFile');
click('clientStop');
click('clientEnd');
await wait(100);
check(panelHas('Sharing stopped') && !find('#popover progress') && !control('sampleHostFile') && joined(),
  'Stop Sharing cancels unfinished transfers while staying connected');
click('disconnect');
await connect();
check(joined() && control('sampleHostFile'), 'Reconnect restores saved access automatically');
switchTo('hosting');
check(find('#content').innerText.includes('Orchid is connected'), 'The host identifies the active client');
edit(['input','sendText','receiveFile']);
switchTo('sharing');
await connect();
check(joined() && control('input').disabled, 'Follow the input restriction');
click('sampleHostCopy');
check(local() !== remote(), 'Disabled host sender cannot replace local clipboard');
click('sampleMacCopy');
check(local() === remote(), 'Still sync in the other direction');
click('clipboard');
check(panelHas('Send only') && panelHas('Receive only') && panelHas('Paired Devices') &&
  !control('clientSendFile') && control('sampleHostFile'), 'Mirror only the approved directions on the client');
switchTo('hosting');
edit(['connections']);
switchTo('sharing');
await connect();
check(find('#session').hidden && find('#sheet').open && find('#sheet').innerText.includes('Check Paired Devices'),
  'Blocked client stays in the picker and receives a recovery path');
click('cancel');
switchTo('hosting');
edit(['connections','receiveText','sendFile']);
switchTo('sharing');
await connect();
click('clipboard');
check(joined() && panelHas('Sharing is off') && !control('sampleHostFile'), 'A desktop connection can have sharing disabled');
