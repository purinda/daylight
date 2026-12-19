const tabs = document.querySelectorAll('nav a');
check(tabs.length === 7, 'Compare all screens');
for (const tab of tabs) {
  tab.click();
  await wait(60);
  check(tab.getAttribute('aria-current') === 'true', 'Selected ' + tab.hash);
  for (const image of document.querySelectorAll('figure img')) {
    await image.decode();
    check(image.naturalWidth > 0 && image.closest('a').href.includes('?view='), 'Working render and link');
  }
  check(find('#proposal').href.endsWith(tab.hash.slice(1)), 'Matching scene');
  check(document.documentElement.scrollWidth <= innerWidth, 'Comparison fits');
}
