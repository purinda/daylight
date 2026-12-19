// The same picker and local naming policy are used by both Macs.
const occupied = new Set(['TRAIL GUIDE.pdf', 'Trail guide 2.pdf', 'Lake', 'Été.jpg'.normalize('NFD')]);
check(availableFileName('New.pdf', occupied) === 'New.pdf', 'Keep an unused file name');
check(availableFileName('Trail guide.pdf', occupied) === 'Trail guide 3.pdf', 'Preserve both older copies');
check(availableFileName('Lake', occupied) === 'Lake 2', 'A file without an extension');
check(availableFileName('Été.jpg', occupied) === 'Été 2.jpg', 'Equivalent Unicode names');
const sent = [];
const pick = () => chooseSharedFile('Harbor',sampleFiles.incoming,file => sent.push(file));
pick();
click('cancel');
check(!find('#sheet').open && sent.length === 0, 'Cancel picker without sending');
pick();
find('#selectedFile').value = 'Colours.txt';
find('#selectedFile').dispatchEvent(new Event('change'));
check(find('#fileSize').innerText === '2 KB', 'Selection shows size');
click('transfer');
check(!find('#sheet').open && sent.length === 1 && sent[0].name === 'Colours.txt' && !sent[0].incoming,
  'Selecting Send in the picker starts a single transfer without another sheet');
