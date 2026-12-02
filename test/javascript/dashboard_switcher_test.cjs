const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const source = fs.readFileSync('app/javascript/dashboard_switcher.js', 'utf8');

test('opening and revisiting a dashboard never fetches unrequested modes', () => {
  const listeners = {};
  let requests = 0;
  vm.runInNewContext(source, {
    document: { addEventListener: (name, fn) => listeners[name] = fn },
    fetch: () => { requests++; throw new Error('Unexpected background fetch'); }
  });
  listeners['turbo:load']();
  listeners['turbo:load']();
  assert.equal(requests, 0);
  assert.equal(listeners.DOMContentLoaded, undefined);
});

test('an actual mode navigation retains loading feedback and clears it after load', () => {
  const listeners = {};
  const attributes = {};
  const classes = new Set();
  const label = { textContent: 'ICS Wise', dataset: {} };
  const link = {
    href: 'https://example.test/dashboard?entry_mode=ics_wise', isConnected: true,
    setAttribute: (name, value) => attributes[name] = value,
    removeAttribute: name => delete attributes[name],
    classList: { add: name => classes.add(name), remove: name => classes.delete(name) },
    querySelector: () => label
  };
  vm.runInNewContext(source, {
    URL,
    window: { location: { href: 'https://example.test/dashboard' } },
    document: { addEventListener: (name, fn) => listeners[name] = fn, querySelectorAll: () => [link] }
  });
  listeners['turbo:before-visit']({ detail: { url: link.href } });
  assert.equal(attributes['aria-busy'], 'true');
  assert.equal(label.textContent, 'Loading…');
  assert.ok(classes.has('is-loading'));
  listeners['turbo:load']();
  assert.equal(attributes['aria-busy'], undefined);
  assert.equal(label.textContent, 'ICS Wise');
  assert.equal(classes.size, 0);
});
