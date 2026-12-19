find('#handle').click();
click('overflow');
check(find('#popover').textContent.includes('Disconnect'), 'Narrow actions');
check(find('#popover').getBoundingClientRect().right <= innerWidth, 'Narrow menu stays inside');
find('#popover [data-action=stats]').click();
check(!find('#metrics').hidden, 'Compact statistics');
find('#handle').click();
click('clipboard');
check(find('#popover').scrollHeight > find('#popover').clientHeight, 'Scroll clipboard in short windows');
check(find('#popover').getBoundingClientRect().bottom <= find('#session').getBoundingClientRect().bottom,
  'Clipboard fits inside the session');
click('dismiss');
click('disconnect');
