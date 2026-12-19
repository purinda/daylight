const sessionRect = () => find('#session').getBoundingClientRect();
const panel = find('#popover');
check(find('#bar').clientWidth === 164 && find('#clip').offsetWidth > 0, 'Compact bar keeps sharing');
check(panel.scrollHeight > panel.clientHeight && panel.scrollWidth === panel.clientWidth, 'Vertical scrolling only');
check(panel.getBoundingClientRect().bottom <= sessionRect().bottom, 'Sharing fits the compact window');
const select = find('#scene');
select.value = 'sharing-inbox';
select.dispatchEvent(new Event('change'));
check(panel.scrollWidth === panel.clientWidth && panel.getBoundingClientRect().bottom <= sessionRect().bottom, 'Automatic receipt fits');
check(find('#simulator').getBoundingClientRect().bottom <= innerHeight, 'Peer simulator stays reachable');
click('sampleHostCopy');
check(find('#macSample').textContent === find('#hostSample').textContent && !find('#sheet').open, 'Compact copy syncs without interruption');
click('dismiss');
click('overflow');
find('#popover [data-action=full]').click();
find('#handle').click();
click('clipboard');
check(panel.innerText.includes('Automatic') && panel.innerText.includes('Harbor → This Mac') &&
  find('#session').classList.contains('full'), 'Automatic sync in full screen');
