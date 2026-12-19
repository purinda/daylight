const scene = name => {
  const menu = find('#scene');
  menu.value = name;
  menu.dispatchEvent(new Event('change'));
};
const contains = text => find('#content').innerText.includes(text);
const approve = grants => {
  click('access');
  check(!find('#sheet input:checked'), 'Each session starts with all grants off');
  for (const grant of grants) find('#' + grant).click();
  click('approve');
};
check(contains('Hosting is off') && !find('#advertise').checked, 'No automatic hosting or advertising');
click('devices');
check(find('#sheet').textContent.includes('No paired devices'), 'Empty device list');
click('cancel');
input('#peer','192.168.1.12');
check(control('startHosting').disabled, 'Cannot select this Mac as its own controller');
input('#peer','192.168.2.11');
check(control('startHosting').disabled, 'Another subnet not allowed');
input('#peer','192.168.1.42');
find('#advertise').click();
click('startHosting');
await wait(1050);
check(contains('Ready to pair') && contains('Choose Harbor'), 'Opt-in discovery');
click('requestPairing');
check(!find('#sheet').textContent.includes('4826') && control('verifyPIN').disabled, 'No PIN on Mac');
input('#pin','q123');
check(control('verifyPIN').disabled, 'Only numeric PINs allowed');
input('#pin','1234');
click('verifyPIN');
check(contains('PIN didn’t match') && !control('access'), 'Wrong PIN');
click('requestPairing');
click('decline');
check(contains('Pairing declined'), 'Decline');
click('requestPairing');
input('#pin','4826');
click('verifyPIN');
await wait(1050);
check(contains('Orchid is paired') && !control('sendFile'), 'Pairing is separate from access');
approve(['sendText']);
click('expire');
check(contains('Approval expired') && !control('launch'), 'Expiry stops launch');
approve(['receiveFile','sendText']);
click('launch');
check(control('offerFile') && !control('offerText') && control('sendText') && !control('sendFile'), 'Independent directions');
click('sendText');
click('shareText');
check(find('#toast').textContent.includes('Text sent'), 'Text confirmation');
click('offerFile');
click('transfer');
check(find('progress') && control('offerFile').disabled, 'Receiving sample file');
click('cancelTransfer');
check(!find('progress'), 'Transfer cancelled');
click('endSession');
click('confirmEnd');
check(contains('Orchid is paired'), 'Pairing retained');
approve(['sound','input','sendFile','receiveText']);
click('launch');
click('offerText');
click('shareText');
check(find('#toast').textContent.includes('Copied text'), 'Incoming text');
click('sendFile');
click('transfer');
click('details');
click('stopSharing');
check(!control('sendFile') && !control('offerText') && !find('progress') && contains('Orchid is connected'), 'Revocation leaves desktop connected');
click('devices');
click('forgetPeer');
click('confirmEnd');
check(contains('Ready to pair') && !control('sendText'), 'Forget ends the session');
scene('failed');
click('offerFile');
click('transfer');
check(contains('already exists'), 'Existing file protected');
click('offerFile');
find('#destination').value = 'Desktop';
click('transfer');
check(find('progress'), 'Recovery with a different destination');
click('dropNetwork');
check(contains('Network disconnected') && !find('progress'), 'Network loss interrupts transfer');
scene('permission');
click('settings');
await wait(1050);
check(control('startHosting') && contains('Hosting is off'), 'No automatic restart after permission recovery');
scene('moonlight');
check(contains('require Daylight') && !control('sendFile') && !control('offerText'), 'Stock controller has no extension');
click('stopHosting');
click('confirmEnd');
check(contains('Hosting is off'), 'Hosting stopped');
scene('live');
click('selectComputer');
click('hostPage');
check(contains('Orchid is connected'), 'Sidebar navigation keeps the host running');
click('sendFile');
click('transfer');
click('offerFile');
click('transfer');
check(document.querySelectorAll('progress').length === 2, 'Both file directions run independently');
check(find('#content').scrollHeight <= find('#content').clientHeight, 'Both transfers fit');
click('cancelTransfer');
check(find('[data-flow="incoming"] progress') && !find('[data-flow="outgoing"]'), 'Independent transfer cancellation');
click('endSession');
click('confirmEnd');
check(!find('progress'), 'End cancels transfers');

scene('current-setup');
check(!find('#peer').value && control('startHosting').disabled && contains('Enter the other device’s IPv4 address'),
  'Current setup requires an address');
scene('any-ip');
check(!find('#peer').value && !control('startHosting').disabled && !find('#advertise').checked &&
  contains('Any IP can request pairing') && contains('optional'), 'Blank allows requests without advertising');
input('#peer','   ');
check(!control('startHosting').disabled && contains('Any IP can request pairing'), 'Whitespace counts as empty');
for (const invalid of ['192.168.1.12','192.168.2.12','0.0.0.0','127.0.0.1','224.1.1.1','192.168.1.255',
  '192.168.1','192.168.01.3','192.168.1.256','192.168.1.42/24','192.168.1.42,192.168.1.43']) {
  input('#peer',invalid);
  check(control('startHosting').disabled && find('#peer').getAttribute('aria-invalid') === 'true' &&
    contains('Enter one IPv4 address'), 'Reject invalid restriction ' + invalid);
}
scene('restricted-ip');
check(find('#peer').value === '192.168.1.42' && contains('Only 192.168.1.42'), 'Single allowed IP');
input('#peer',' 10.20.1.4 ');
find('#advertise').click();
find('#route').value = 'wifi';
find('#route').dispatchEvent(new Event('change'));
check(find('#peer').value === '10.20.1.4' && !control('startHosting').disabled && contains('Only 10.20.1.4') &&
  find('#advertise').checked && contains('Nearby devices can see Harbor'), 'Changing network preserves the restriction and discovery');
input('#peer','');
check(!control('startHosting').disabled && contains('Any IP can request pairing') && find('#advertise').checked,
  'Removing the restriction leaves discovery on');
find('#advertise').click();
click('startHosting');
await wait(1050);
check(contains('Ready to pair') && contains('Any IP address') && contains('Add 192.168.2.12'), 'Ready on the selected network');
click('requestPairing');
check(find('#sheet').textContent.includes('192.168.2.42') && control('verifyPIN').disabled,
  'Pairing identifies the requester and requires a PIN');
input('#pin','4826');
click('verifyPIN');
await wait(1050);
check(contains('Orchid is paired') && contains('Any IP address') && !control('launch'),
  'Pairing neither edits the restriction nor approves a session');
approve([]);
click('launch');
check(contains('Orchid is connected') && contains('192.168.2.42') && !contains('Any IP address'),
  'Live session identifies the connected device');
check(contains('Sharing is off for this session') && !control('copyOnHost') && !control('copyOnOrchid') &&
  !control('offerFile') && !control('sendFile'), 'No sharing without an explicit grant');
click('endSession');
click('confirmEnd');
check(control('access') && !control('launch'), 'Next session requires a fresh approval');
click('stopHosting');
check(!find('#peer').value && !find('#advertise').checked, 'Stopping preserves the unrestricted setting');
scene('any-waiting');
check(contains('Any IP address') && control('requestPairing'), 'Unrestricted waiting scene');
scene('any-pin');
check(find('#sheet').textContent.includes('192.168.1.42') && control('verifyPIN').disabled, 'Sample requester on Ethernet');
click('decline');
check(contains('Pairing declined') && contains('Any IP address'), 'Declining leaves the restriction unchanged');

scene('auto-access');
check(find('#sheet').open && !find('#sheet input:checked') && find('#sheet').textContent.includes('syncs automatically') &&
  find('#sheet').textContent.includes('Downloads/Daylight'), 'Explain automatic sharing before opt-in');
find('#sendText').click();
find('#receiveFile').click();
click('approve');
click('launch');
check(contains('Automatic · Send only') && control('copyOnHost') && !control('copyOnOrchid') &&
  control('offerFile') && !control('sendFile'), 'Honour independent host grants');
click('copyOnHost');
check(!find('#sheet').open && find('#hostCopyStatus').textContent.includes('This Mac → Orchid') &&
  !contains('Lake walk'), 'A new copy syncs without a prompt or desktop preview');
click('offerFile');
check(!find('#sheet').open && contains('Trail guide 2.pdf') && find('progress'), 'Auto-save safely renames a duplicate');
click('cancelTransfer');
check(!find('progress') && !contains('Trail guide 2.pdf'), 'Cancel automatic receipt');
click('endSession');
click('confirmEnd');
approve(['receiveText']);
click('launch');
check(contains('Automatic · Receive only') && !control('copyOnHost') && !control('offerFile') &&
  !contains('Downloads/Daylight'), 'Reconnecting clears earlier grants');
click('copyOnOrchid');
check(!find('#sheet').open && find('#hostCopyStatus').textContent.includes('Orchid → This Mac') &&
  !contains('trailhead'), 'Automatic clipboard receipt with no desktop preview');

scene('auto-live');
check(contains('Automatic · Both directions') && !control('sendText') && !control('offerText') &&
  !find('progress') && !find('#sheet').open, 'Active sharing waits for a new copy or file choice');
check(find('#simulator').getBoundingClientRect().bottom <= innerHeight, 'Host simulator stays reachable');
click('sendFile');
check(find('#sheet').open && find('#selectedFile'), 'Send opens the file picker');
click('cancel');
check(!find('progress'), 'Cancelling the picker sends nothing');
click('sendFile');
find('#selectedFile').value = 'Colours.txt';
find('#selectedFile').dispatchEvent(new Event('change'));
click('transfer');
check(!find('#sheet').open && contains('Colours.txt') && find('[data-flow="outgoing"] progress'),
  'Selecting Send starts the transfer directly');
click('offerFile');
check(!find('#sheet').open && document.querySelectorAll('progress').length === 2 &&
  control('offerFile').disabled && control('sendFile').disabled, 'Simultaneous transfers need no receiver prompts');
for (let i = 0; i < 60 && find('progress'); i++) await wait(100);
check(!find('progress') && contains('Saved to Downloads/Daylight') && contains('Trail guide 2.pdf') &&
  contains('Sent to Orchid') && !find('#sheet').open, 'Finish both transfers without opening a file');
click('offerFile');
check(contains('Trail guide 3.pdf'), 'Also protect the previous renamed file');
click('details');
click('stopSharing');
check(!find('progress') && !control('copyOnHost') && !control('copyOnOrchid') && !control('sendFile') &&
  !control('offerFile') && contains('Orchid is connected'), 'Revocation stops transfers and sync while connected');
