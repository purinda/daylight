'use strict';

const permissions = ['Choose directions','sharing','18-sharing'];
const connected = ['Sharing with Harbor','sharing-live','19-sharing-live'];
const steps = [
  ['Client', ['Clipboard','one-way','17-current-clipboard'], permissions,
    'The session bar offers Sunshine paste and SSH clipboard settings. There are no controls to join Daylight sharing or exchange files.',
    'On a verified Daylight connection, the same button opens Clipboard & Files. Both Macs approve each direction for one session. Sunshine and Linux keep the current controls.'],
  ['Permissions', permissions, connected,
    'Every box starts off. Select what this Mac can send to Harbor and what it can receive. Allow for This Session becomes available after the first selection.',
    'Only directions allowed by both Macs work. Stop Sharing cancels unfinished transfers and keeps the desktop connected. Reconnect to request new permissions.',
    ['Before approval','Connected']],
  ['Clipboard', ['Send Text','sharing-send','24-send-text'], ['Copy to Mac','sharing-copy','20-copy-text'],
    'Review the exact plain text before sending it once. The other Mac decides whether to copy it. Protected clipboard items stay private.',
    'Review the text and choose Copy to Mac or Decline. Until you accept, your clipboard stays unchanged. ⌘C and ⌘V in the remote desktop stay on Harbor.',
    ['To Harbor','From Harbor']],
  ['Files', ['Send a File','sharing-file','25-send-file'], ['Receive a File','sharing-receive','21-receive-file'],
    'Choose a single file, check the name and size, then send it. The transfer waits for Harbor to accept.',
    'Review the offer and choose a destination before saving. Declining saves nothing. The sample menus stand in for macOS file and folder pickers.',
    ['To Harbor','From Harbor']],
  ['Incoming', connected, ['Review incoming items','sharing-inbox','26-incoming'],
    'The toolbar arrows show which directions are available. Opening the panel shows the permissions for clipboard and files separately.',
    'A dot on the handle or toolbar signals an offer without interrupting typing. Review each item when ready. The remote desktop stays connected.',
    ['Ready','Two offers']],
  ['Transfers', ['Sending and receiving','sharing-progress','22-transfer'], ['File already exists','sharing-collision','23-file-conflict'],
    'One file can travel each way at the same time. Cancel either transfer independently. Text sharing stays available.',
    'Daylight keeps the existing file. Choose a different folder to save the incoming file or cancel just that transfer.',
    ['In progress','Recovery']],
  ['Host setup', ['IP required','current-setup','13-current-setup'], ['IP optional','any-ip','14-any-ip'],
    'The host requires an IPv4 address on the selected network before you can click Start Hosting.',
    'Leave Allowed Device IP blank to let any address that can reach the selected interface request pairing. Discovery stays off by default. Pairing and session approval still apply.'],
  ['One IP', ['Required address','hosting','05-hosting'], ['Restricted access','restricted-ip','15-restricted-ip'],
    'You need the other device’s address before hosting. Changing networks clears the field.',
    'Enter one IPv4 address to restrict requests. Changing networks keeps that value. An invalid entry blocks startup until corrected or cleared.'],
  ['Pairing', ['Known address','pin','06-pairing'], ['Incoming address','any-pin','16-any-pin'],
    'The host accepts a pairing request only from the configured device address. Enter the PIN shown on that device.',
    'With an empty filter, check the address of the requesting device and enter its PIN or decline. Pairing saves the device identity. Approve each desktop session separately.']
];
