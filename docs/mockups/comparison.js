'use strict';

const base = new URL('.', document.currentScript.src);
const comparison = document.querySelector('section');
comparison.innerHTML = ['current','proposal'].map(id =>
  `<figure><figcaption><b></b><span id="${id}Name"></span></figcaption>
    <a id="${id}"><img alt=""></a><p id="${id === 'current' ? 'before' : 'after'}"></p></figure>`).join('');
const nav = document.querySelector('nav');
for (const [name,,[,key]] of steps) {
  const link = document.createElement('a');
  link.href = '#' + key;
  link.textContent = name;
  nav.append(link);
}
function screen(id, [label, scene, file], heading) {
  const link = document.getElementById(id);
  link.parentElement.querySelector('b').textContent = heading;
  document.getElementById(id + 'Name').textContent = label;
  link.href = new URL('index.html?view=' + scene, base);
  link.title = 'Try ' + label;
  link.firstElementChild.src = new URL(file + '.png', base);
  link.firstElementChild.alt = label + ' mockup';
}
function renderComparison() {
  const step = steps.find(row => row[2][1] === location.hash.slice(1)) || steps[0];
  const [, current, proposed, before, after, headings = ['Current','Proposed']] = step;
  for (const link of nav.children) link.setAttribute('aria-current', link.hash === '#' + proposed[1]);
  screen('current', current, headings[0]);
  screen('proposal', proposed, headings[1]);
  document.getElementById('before').textContent = before;
  document.getElementById('after').textContent = after;
}
window.addEventListener('hashchange',renderComparison);
renderComparison();
