'use strict';

const oneSession = ['Allow a Session','auto-access','27-host-sharing'];
const currentDevices = ['Paired Devices','current-devices','38-current-devices'];
const atConnection = ['Choose directions','sharing','18-sharing'];
const steps = [
  ['Access', oneSession, ['Paired Devices','device-settings','30-device-settings'],
    'The host selects input, audio and sharing directions each time. Allow Once expires after a single connection.',
    'Set access once for each paired device. All features start on for a new device. Changes stay with its certificate until you edit the settings or forget the device.',
    ['Per session','Proposed']],
  ['First pairing', ['Confirm the PIN','any-pin','16-any-pin'], ['Pair & Allow','device-pin','29-device-pairing'],
    'The PIN saves a pairing. Access to the screen and sharing still need approval each time.',
    'Check the address and certificate, then enter the PIN. Adjust any permission before pairing. Turn off Allow Connections to pair without allowing screen access.'],
  ['Returning devices', oneSession, ['Ready for connections','device-ready','32-device-ready'],
    'Start hosting, approve a session, then connect within 60 seconds.',
    'Start hosting when needed. An allowed client can connect immediately. The optional IP filter still applies. Closing Daylight stops hosting.',
    ['Per session','Proposed']],
  ['Connect', ['Computer picker','computers','01-hosts'], ['Paired Daylight host','saved-connect','34-saved-connect'],
    'The standard picker shows the paired computer, picture settings and the Connect button.',
    'The Daylight picker explains that sharing starts automatically. Connect opens the desktop. Existing clipboard text stays private until you make a new copy.'],
  ['Clipboard & Files', atConnection, ['Saved on Harbor','saved-client','35-saved-client'],
    'The client chooses directions again after opening the desktop. Sharing waits for Allow for This Session.',
    'The client uses the host’s saved permissions immediately. Both directions are on by default. New text syncs automatically. Incoming files save to Downloads/Daylight and stay closed.',
    ['Per session','Proposed']],
  ['Limited access', ['All directions','saved-client','35-saved-client'], ['Custom directions','saved-limited','36-saved-limited'],
    'Orchid can control Harbor, copy text both ways and send or receive files.',
    'With input disabled, Orchid can still view Harbor. This example lets Orchid receive text and send files. Change the saved directions on Harbor.',
    ['Default','Restricted']],
  ['Stop sharing', ['Both directions','saved-client','35-saved-client'], ['Sharing stopped','saved-ended','37-saved-ended'],
    'Clipboard & Files shows active directions and a Stop Sharing button.',
    'Stop Sharing cancels unfinished transfers and pauses sync on both Macs. The desktop stays connected. The next connection uses the saved settings.',
    ['Connected','Paused']],
  ['Block a device', currentDevices, ['Connections off','device-blocked','33-device-blocked'],
    'Forget Device removes the pairing. The device needs a new PIN before it can connect again.',
    'Turn off Allow Connections to block a device and retain its settings. Saving a change to the active device ends its connection immediately. Forget Device removes the pairing and its settings.'],
  ['Earlier pairings', currentDevices, ['Review Paired Devices','device-upgrade','31-device-review'],
    'Previously paired devices have no saved authorisation for future sessions.',
    'Review older pairings once before hosting. They start blocked. Enable only devices you trust, or save with connections off. Cancel leaves hosting off.']
];
