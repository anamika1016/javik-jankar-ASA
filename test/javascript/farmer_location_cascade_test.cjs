const test = require('node:test')
const assert = require('node:assert/strict')
const fs = require('node:fs')
const vm = require('node:vm')

function fixture(fetch) {
  const source = fs.readFileSync('app/javascript/controllers/farmer_locations_controller.js', 'utf8')
    .replace(/import .*\n/, 'class Controller {}\n')
    .replace('export default class', 'module.exports = class')
  const context = { module: { exports: {} }, URLSearchParams, AbortController,
    Option: function(text, value) { this.text = text; this.value = value }, fetch }
  vm.runInNewContext(source, context)
  const controller = new context.module.exports()
  controller.urlValue = '/farmer-locations'
  controller.errorTarget = { textContent: '' }
  controller.selectTargets = ['state_id', 'district_name', 'block_name'].map((field, i) => ({
    dataset: { field }, value: ['1', 'Dhar', 'Old block'][i], options: [{ text: `All ${field}`, value: '' }], disabled: false,
    replaceChildren(option) { this.options = [option]; this.value = '' },
    add(option) { this.options.push(option) }
  }))
  return controller
}

test('changing state clears stale children and requests dependent options', async () => {
  let requested
  const controller = fixture(async url => {
    requested = url
    return { ok: true, json: async () => ({ options: { district_name: [['New district', 'New district']], block_name: [['New block', 'New block']] } }) }
  })
  await controller.change({ target: controller.selectTargets[0] })
  assert.equal(new URL(requested, 'http://test').searchParams.get('state_id'), '1')
  assert.equal(new URL(requested, 'http://test').searchParams.get('district_name'), '')
  assert.equal(controller.selectTargets[1].value, '')
  assert.equal(controller.selectTargets[2].options[1].value, 'New block')
  assert.equal(controller.selectTargets[2].disabled, false)
})

test('lookup failure leaves a visible retry message and usable controls', async () => {
  const controller = fixture(async () => ({ ok: false }))
  await controller.change({ target: controller.selectTargets[0] })
  assert.match(controller.errorTarget.textContent, /retry/)
  assert.ok(controller.selectTargets.every(select => !select.disabled))
})
