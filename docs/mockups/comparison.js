'use strict';

// Both columns come from the same WebKit render pass as the walkthrough.
const picker = ['Computers', 'computers', '01-hosts'];
const desktop = ['Remote desktop', 'desktop', '02-desktop'];
const clipboard = ['Linux clipboard', 'one-way', '12-clipboard'];
const steps = [
  ['Entry point',picker,['Computers','proposed','11-proposed'],
   'Open Daylight on a Mac to choose a saved computer or add a new one. Connecting starts an outgoing session.',
   'On Apple silicon, Host This Mac sits below the saved computers. It opens a separate page. Existing connections keep their current controls.'],
  ['Setup',picker,['Host This Mac','hosting','05-hosting'],
   'The picker saves the remote computer’s picture and codec preferences. This Mac accepts no incoming connections.',
   'Choose a display, a network and one allowed device IP. Start hosting explicitly. Local discovery starts off. Closing Daylight ends hosting.'],
  ['Pairing',picker,['Pair a Device','pin','06-pairing'],
   'For an outgoing connection, Daylight shows a PIN on this Mac. You enter it in Sunshine on Linux.',
   'For incoming pairing, enter the PIN shown on the other device. A successful pairing saves its identity. A wrong or expired PIN requires a new request.'],
  ['Permissions',clipboard,['Allow a Session','access','07-access'],
   'Linux sessions use Sunshine keystrokes for one-way paste. Two-way clipboard uses SSH. The account can be remembered per computer.',
   'Approve one connection within 60 seconds. Input, audio and both directions for text and files start off. Grants end with the connection. Standard Moonlight clients get no sharing controls.'],
  ['Connected',desktop,['Active session','live','08-connected'],
   'An outgoing session shows the remote desktop. The compact bar controls keyboard, clipboard, sharpening, input, statistics, fullscreen and disconnect.',
   'The host shows the connected device, selected display and granted permissions. End Session keeps the host available. Stop Hosting also stops accepting connections.'],
  ['Files',clipboard,['Incoming file','incoming','09-file'],
   'The Linux clipboard transfers plain text. It does not offer a file transfer.',
   'Two Daylight peers can send and receive files with independent grants. Review the name and size, then choose a folder or decline. Cancel a transfer or pick a different folder after a name collision.'],
  ['Recovery',picker,['Network loss','lost','10-network'],
   'A failed client connection returns to the picker with the saved computer still available.',
   'Losing the selected network stops hosting and clears session grants. Pairing stays saved. Restore the network, start hosting again and approve a new session.']
];
const nav = document.querySelector('nav');
for (const [name,,[,key]] of steps) {
  const link = document.createElement('a');
  link.href = '#' + key;
  link.textContent = name;
  nav.append(link);
}
function screen(id, [label, scene, file]) {
  const link = document.getElementById(id);
  document.getElementById(id + 'Name').textContent = label;
  link.href = 'index.html?view=' + scene;
  link.title = 'Try ' + label;
  link.firstElementChild.src = file + '.png';
  link.firstElementChild.alt = label + ' mockup';
}
function renderComparison() {
  const step = steps.find(row => row[2][1] === location.hash.slice(1)) || steps[0];
  const [, current, proposed, before, after] = step;
  for (const link of nav.children) link.setAttribute('aria-current', link.hash === '#' + proposed[1]);
  screen('current', current);
  screen('proposal', proposed);
  document.getElementById('before').textContent = before;
  document.getElementById('after').textContent = after;
}
window.addEventListener('hashchange',renderComparison);
renderComparison();
