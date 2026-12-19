const tabs = document.querySelectorAll('nav a');
const access = document.body.classList.contains('access-review');
const sharing = !access && document.body.classList.contains('sharing-review');
check(tabs.length === (access ? 9 : sharing ? 11 : 7), 'Compare all screens');
for (const tab of tabs) {
  tab.click();
  await wait(60);
  check(tab.getAttribute('aria-current') === 'true', 'Selected ' + tab.hash);
  for (const image of document.querySelectorAll('figure img')) {
    await image.decode();
    check(image.naturalWidth > 0 && image.closest('a').href.includes('?view='), 'Working render and link');
    check(image.closest('a').href.includes('/mockups/index.html?view='), 'Scene belongs to the shared prototype');
    check(Math.abs(image.width / image.height - image.naturalWidth / image.naturalHeight) < 0.01,
      'Correct image proportions on ' + tab.hash);
  }
  check(find('#proposal').href.endsWith(tab.hash.slice(1)), 'Matching scene');
  if (tab.hash === '#sharing-copy') {
    check(find('#after').innerText.includes('automatically') && find('#before').innerText.includes('next copy'),
      'Clipboard comparison explains session sync');
  }
  if (tab.hash === '#auto-access') {
    check(find('#current').href.endsWith('view=access') && find('#after').innerText.includes('Allow Once'),
      'Host permission comparison retains the current baseline');
  }
  check(document.documentElement.scrollWidth <= innerWidth, 'Comparison fits');
}
if (sharing) {
  check(find('header .primary').href.endsWith('?view=sharing') && find('header .btn').href.endsWith('?view=any-ip'),
    'Client and host entry points');
  check(find('#proposalName').textContent === 'Incoming address' && find('#after').innerText.includes('PIN'),
    'Allow any IP keeps pairing approval');
}
if (access) {
  check(find('header .primary').href.endsWith('?view=device-settings') && find('header .btn').href.endsWith('?view=saved-connect'),
    'Both sides of the saved access walkthrough');
  check(find('#proposal').href.endsWith('?view=device-upgrade') && find('#after').innerText.includes('start blocked'),
    'Older pairings need deliberate review');
}
