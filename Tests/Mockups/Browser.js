// Runs in the offscreen WebKit page. Use the same controls as the walkthrough.
const find = selector => document.querySelector(selector);
const control = name => find('[data-action="' + name + '"]');
const click = name => control(name).click();
const check = (ok, message) => { if (!ok) throw Error(message); };
const wait = ms => new Promise(resolve => setTimeout(resolve, ms));
const input = (id, value) => {
  const element = find(id);
  element.value = value;
  element.dispatchEvent(new Event('input'));
};
