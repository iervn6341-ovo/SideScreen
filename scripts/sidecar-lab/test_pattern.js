// Offline behavior tests, not a browser rendering or visual QA test.
const fs = require('fs');
const vm = require('vm');
const assert = require('assert');
const html = fs.readFileSync(require('path').join(__dirname, 'pattern.html'), 'utf8');
let now = 0, nextFrame, resizeCallback;
const calls = [];
const ctx = {
  fillRect(...args) { calls.push(['rect', ...args]); },
  fillText(...args) { calls.push(['text', ...args]); },
  setTransform() {},
};
function element(extra = {}) {
  return Object.assign({handlers: {}, textContent: '', value: '',
    addEventListener(name, fn) { this.handlers[name] = fn; }}, extra);
}
const nodes = {
  screen: element({getContext: () => ctx, getBoundingClientRect: () => ({width: 1024, height: 600})}),
  mode: element({value: 'static'}), state: element(), restart: element(), flash: element(),
};
const document = element({getElementById: id => nodes[id]});
const sandbox = {
  document, window: {devicePixelRatio: 2}, performance: {now: () => now},
  requestAnimationFrame(fn) { nextFrame = fn; },
  ResizeObserver: class {
    constructor(fn) { resizeCallback = fn; }
    observe() {}
  },
};
vm.runInNewContext(html.match(/<script>([\s\S]*?)<\/script>/)[1], sandbox);
assert.equal(nodes.screen.width, 2048);
assert.equal(nodes.screen.height, 1200);
assert.match(nodes.state.textContent, /不是串流解析度/);
const staticCalls = calls.length;
nextFrame(1000);
assert.equal(calls.length, staticCalls, 'Static content must not redraw every animation frame');
nodes.mode.value = 'motion';nodes.mode.handlers.change();
const beforeMotion = calls.length;nextFrame(2000);
assert(calls.length > beforeMotion);
nodes.mode.value = 'scroll';nodes.mode.handlers.change();
const beforeScroll = calls.length;nextFrame(3000);
assert(calls.length > beforeScroll);
nodes.flash.handlers.click();
assert.match(nodes.state.textContent, /事件 1/);
now = 500;nodes.flash.handlers.click();
assert.match(nodes.state.textContent, /事件 1/, 'Rapid flashes must be ignored');
now = 2000;nodes.flash.handlers.click();
assert.match(nodes.state.textContent, /事件 2/);
now = 4000;
let prevented = false;
document.handlers.keydown({code:'Space',repeat:false,target:{tagName:'BODY'},preventDefault(){prevented=true;}});
assert(prevented);assert.match(nodes.state.textContent, /事件 3/);
nodes.restart.handlers.click();
resizeCallback();
assert.match(nodes.state.textContent, /事件 3/);
assert(!/https?:\/\/|fetch\(|XMLHttpRequest|WebSocket/.test(html));
console.log('PASS: offline canvas logic, static/motion/scroll/flash, resize, keyboard, flash throttle; no browser render claimed');
