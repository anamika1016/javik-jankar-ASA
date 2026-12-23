const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const source = fs.readFileSync('app/javascript/layout.js', 'utf8');
const start = source.indexOf('const TRAINING_MONTH_NAMES');
const block = source.slice(start, source.indexOf('function initTrainingDateMonthLimit', start));
const context = {};
vm.createContext(context);
vm.runInContext(`${block}; this.billMonthExpired = billMonthExpired;`, context);
const expired = (...args) => context.billMonthExpired(...args);

test('December bill can be made until 3 January, not after', () => {
  assert.equal(expired('December', '2026-2027', 3, '2026-12-23'), false);
  assert.equal(expired('December', '2026-2027', 3, '2027-01-03'), false);
  assert.equal(expired('December', '2026-2027', 3, '2027-01-04'), true);
});

test('the financial year decides the year of January to March', () => {
  assert.equal(expired('March', '2026-2027', 3, '2027-04-03'), false);
  assert.equal(expired('March', '2026-2027', 3, '2027-04-04'), true);
  assert.equal(expired('January', '2026-2027', 3, '2026-12-23'), false);
});

test('the deadline day comes from the master', () => {
  assert.equal(expired('November', '2026-2027', 3, '2026-12-23'), true);
  assert.equal(expired('November', '2026-2027', 25, '2026-12-23'), false);
});

test('nothing is blocked without a month or deadline', () => {
  assert.equal(expired('', '2026-2027', 3, '2026-12-23'), false);
  assert.equal(expired('November', '2026-2027', '', '2026-12-23'), false);
});
