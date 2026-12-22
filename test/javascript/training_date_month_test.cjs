const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const vm = require('node:vm');
const source = fs.readFileSync('app/javascript/layout.js', 'utf8');
const start = source.indexOf('const TRAINING_MONTH_NAMES');
const block = source.slice(start, source.indexOf('function initTrainingDateMonthLimit', start));
const context = {};
vm.createContext(context);
vm.runInContext(`${block}; this.trainingDateRange = trainingDateRange; this.applyNextTrainingDateLimit = applyNextTrainingDateLimit;`, context);
const range = (month, saved, today) => JSON.parse(JSON.stringify(context.trainingDateRange(month, saved, today)));
const today = new Date(2026, 11, 22); // 22 Dec 2026

test('the current month runs from its 1st up to today', () => {
  assert.deepEqual(range('December', '', today), { min: '2026-12-01', max: '2026-12-22' });
});

test('an earlier month of this year is the whole month', () => {
  assert.deepEqual(range('November', '', today), { min: '2026-11-01', max: '2026-11-30' });
});

test('a month later than now is last year, never the future', () => {
  const jan = new Date(2026, 0, 10);
  assert.deepEqual(range('March', '', jan), { min: '2025-03-01', max: '2025-03-31' });
  assert.deepEqual(range('february', '', new Date(2028, 2, 5)), { min: '2028-02-01', max: '2028-02-29' });
});

test('editing a record keeps the saved date year when it is in that month', () => {
  assert.deepEqual(range('December', '2024-12-15', today), { min: '2024-12-01', max: '2024-12-31' });
  assert.deepEqual(range('December', '2024-11-15', today), { min: '2026-12-01', max: '2026-12-22' });
});

test('no month chosen gives no limit', () => {
  assert.equal(context.trainingDateRange('', '', today), null);
  assert.equal(context.trainingDateRange('Select Month', '', today), null);
});

const fakeDate = (value = '') => ({
  value, min: undefined,
  removeAttribute(name) { if (name === 'min') this.min = undefined; }
});

test('the next training date has to be after the training date, not the same day', () => {
  const training = fakeDate('2026-12-10');
  const earlier = fakeDate('2026-12-05');
  context.applyNextTrainingDateLimit(training, earlier);
  assert.equal(earlier.min, '2026-12-11');
  assert.equal(earlier.value, '', 'an earlier next date is cleared');

  const sameDay = fakeDate('2026-12-10');
  context.applyNextTrainingDateLimit(training, sameDay);
  assert.equal(sameDay.value, '', 'the same day is cleared too');

  const later = fakeDate('2026-12-11');
  context.applyNextTrainingDateLimit(training, later);
  assert.equal(later.value, '2026-12-11', 'the next day stays');

  const monthEnd = fakeDate('');
  context.applyNextTrainingDateLimit(fakeDate('2026-12-31'), monthEnd);
  assert.equal(monthEnd.min, '2027-01-01');
});

test('without a training date the next date is not limited', () => {
  const next = fakeDate('2026-11-01');
  next.min = '2026-12-10';
  context.applyNextTrainingDateLimit(fakeDate(''), next);
  assert.equal(next.min, undefined);
  assert.equal(next.value, '2026-11-01');
  context.applyNextTrainingDateLimit(fakeDate('2026-12-10'), null); // no field: nothing to do
});

test('the Completion Date limit is only on Other Target and Other Target with Farmer forms', () => {
  const rule = /\/modules\/other-target(-with-farmer)?(\/|$)/;
  ['/modules/other-target', '/modules/other-target-with-farmer', '/modules/other-target/records/5/edit',
   '/modules/other-target-with-farmer/records/9/edit'].forEach((path) => assert.ok(rule.test(path), path));
  ['/modules/other-target-list', '/modules/other-target-with-farmer-list', '/modules/seed-distribution-target',
   '/modules/papl360-target', '/modules/training-form'].forEach((path) => assert.ok(!rule.test(path), path));
  assert.ok(source.includes(rule.source), 'layout.js uses this rule');
});

test('Target Mapping (nearest): the closest such month, future days allowed', () => {
  const near = (month, saved = '') => JSON.parse(JSON.stringify(context.trainingDateRange(month, saved, today, 'nearest')));
  assert.deepEqual(near('December'), { min: '2026-12-01', max: '2026-12-31' });
  assert.deepEqual(near('January'), { min: '2027-01-01', max: '2027-01-31' });
  assert.deepEqual(near('November'), { min: '2026-11-01', max: '2026-11-30' });
  assert.deepEqual(near('June'), { min: '2026-06-01', max: '2026-06-30' });
  assert.deepEqual(near('July'), { min: '2026-07-01', max: '2026-07-31' }); // 5 months back is nearer than 7 ahead
  assert.deepEqual(near('January', '2026-01-20'), { min: '2026-01-01', max: '2026-01-31' }, 'editing keeps the saved year');
});

test('the past mode is unchanged by the nearest mode', () => {
  assert.deepEqual(range('January', '', today), { min: '2026-01-01', max: '2026-01-31' });
  assert.ok(source.includes('initTrainingDateMonthLimit(monthSelect, dateInput, null, "nearest")'));
});
