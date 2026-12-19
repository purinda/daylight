'use strict';

const initial = params.get('view') || 'computers';
const debug = initial === 'debug' || params.get('debug') === '1';
if (params.has('capture')) document.body.classList.add('capture');

function fit() {
  if (!session.hidden) fitDesktop();
  else shell.style.setProperty('--fit', Math.min(1, (innerWidth-24)/944, (stage.clientHeight-26)/650));
}
function reviewBar(view) {
  const scenes = {
    sharing: sharingScenes, hosting: hostScenes,
    desktop: [['desktop','Desktop'],['one-way','One-way'],['unavailable','SSH unavailable'],
      ['two-way','Two-way'],['stats','Statistics'],['debug','Debug statistics']],
    computers: [['computers','Computers'],['picture','Picture'],['discover','Add Computer'],['saved-connect','Saved access · Connect']]
  }[view];
  const compare = host.clients ? 'access/compare.html' + (view === 'sharing' ? '#saved-client' : '') :
    view === 'sharing' ? 'sharing/compare.html' :
    view === 'hosting' && host.optionalIP ? 'sharing/compare.html#any-ip' : 'compare.html';
  review.innerHTML = `<strong>Prototype</strong><nav>${[['computers','Computers'],['desktop','Desktop'],['sharing','Sharing'],['hosting','Hosting']].map(
    ([key,label]) => button(label,'navigate','',`data-view="${key}" aria-current="${key === view}"`)).join('')}</nav>
    ${choice('scene','Sample state',[['','Show a state…'], ...scenes], '')}
    <span id="simulator" class="stackrow"></span><a href="${compare}">Compare</a>`;
  $('#scene').onchange = e => { if (e.target.value) navigate(e.target.value); };
}
function showWindow(view) {
  if (sheet.open) sheet.close();
  $('#toast').hidden = true;
  resetSession();
  shell.hidden = view === 'desktop' || view === 'sharing';
  session.hidden = !shell.hidden;
  document.title = 'Daylight · ' + (view === 'hosting' ? 'Host This Mac' : shell.hidden ? 'Remote desktop' : 'Computers');
  shell.classList.toggle('hosting', view === 'hosting');
  reviewBar(view);
  if (!shell.hidden) fit();
}
function navigate(view) {
  if (debug !== (view === 'debug')) {
    location.href = 'index.html?view=' + encodeURIComponent(view);
    return;
  }
  start(view);
}
actions.navigate = b => {
  if (b.dataset.view === 'hosting' && host.proposed) showHost();
  else if (b.dataset.view === 'sharing' && host.clients) {
    if (host.activeID === deviceID) openSavedClient(true);
    else savedPicker();
  }
  else if (b.dataset.view === 'hosting' && clientShare) navigate('any-ip');
  else navigate(b.dataset.view);
};
function start(view) {
  if (view.startsWith('saved-')) return previewSavedClient(view);
  if (sharingScenes.some(([key]) => key === view)) return previewSharing(view);
  if (hostScenes.some(([key]) => key === view)) return previewHost(view);
  if (view === 'proposed') host.proposed = true;
  if (['desktop','one-way','two-way','unavailable','stats','debug'].includes(view)) {
    if (!selected?.paired) selected = computers.find(c => c.paired) || computer('Studio','studio.local',true);
    return openSession(view);
  }
  showComputers();
  if (view === 'picture' && selected) pictureSettings();
  if (view === 'discover') addComputer();
}
window.addEventListener('resize',fit);
document.addEventListener('keydown', e => {
  if (sheet.open || !session.hidden) return;
  if (e.key === 'Escape' && $('#computerMenu')) $('#computerMenu').hidden = true;
});
if (debug) {
  const script = document.createElement('script');
  script.src = 'debug.js';
  script.onload = () => start(initial);
  document.head.append(script);
} else start(initial);
