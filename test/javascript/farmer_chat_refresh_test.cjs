const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");

function setup(fetch) {
  const context = { Controller: class {}, AbortController, FormData: class { constructor(form) { this.form = form; } }, fetch, document: { hidden: false }, setInterval: () => 1, clearInterval() {} };
  const source = fs.readFileSync("app/javascript/controllers/farmer_chat_controller.js", "utf8")
    .replace(/^import .*\n/, "")
    .replace("export default class", "globalThis.ChatController = class");
  vm.runInNewContext(source, context);
  const controller = new context.ChatController();
  Object.assign(controller, {
    hasInboxTarget: true, hasInboxUrlValue: true, hasRefreshStatusTarget: true,
    inboxUrlValue: "/farmer-chatrooms/inbox?state=unassigned&status=&page=1",
    inboxTarget: { innerHTML: '<div data-farmer-inbox-content>Existing farmer conversation</div>' },
    refreshStatusTarget: { textContent: "" }
  });
  return controller;
}

const original = '<div data-farmer-inbox-content>Existing farmer conversation</div>';

test("successful poll preserves active filter URL and updates the visible list", async () => {
  const controller = setup(async (url, options) => {
    assert.equal(url, "/farmer-chatrooms/inbox?state=unassigned&status=&page=1");
    assert.equal(options.credentials, "same-origin");
    assert.equal(options.cache, "no-store");
    return { ok: true, redirected: false, json: async () => ({ html: '<div data-farmer-inbox-content>New question</div>' }) };
  });
  await controller.refreshInbox();
  assert.match(controller.inboxTarget.innerHTML, /New question/);
  assert.equal(controller.refreshStatusTarget.textContent, "");
});

test("failed HTTP, redirect, malformed JSON and empty responses never clear conversations", async () => {
  for (const response of [
    { ok: false },
    { ok: true, redirected: true },
    { ok: true, json: async () => { throw new SyntaxError("Not JSON"); } },
    { ok: true, json: async () => ({ html: "" }) },
    { ok: true, json: async () => ({ html: "<form>Login page</form>" }) }
  ]) {
    const controller = setup(async () => response);
    await controller.refreshInbox();
    assert.equal(controller.inboxTarget.innerHTML, original);
    assert.match(controller.refreshStatusTarget.textContent, /still shown/);
  }
});

test("network failure retains the list and later successful polling recovers", async () => {
  let first = true;
  const controller = setup(async () => {
    if (first) { first = false; throw new Error("Network down"); }
    return { ok: true, json: async () => ({ html: '<div data-farmer-inbox-content>Recovered list</div>' }) };
  });
  await controller.refreshInbox();
  assert.equal(controller.inboxTarget.innerHTML, original);
  await controller.refreshInbox();
  assert.match(controller.inboxTarget.innerHTML, /Recovered list/);
  assert.equal(controller.refreshStatusTarget.textContent, "");
});

test("slow poll never clears the list or starts overlapping requests", async () => {
  let resolve, calls = 0;
  const controller = setup(() => {
    calls++;
    return new Promise(done => { resolve = done; });
  });
  const pending = controller.refreshInbox();
  assert.equal(controller.inboxTarget.innerHTML, original);
  await controller.refreshInbox();
  assert.equal(calls, 1);
  resolve({ ok: true, json: async () => ({ html: '<div data-farmer-inbox-content>Updated</div>' }) });
  await pending;
});

test("leaving the page aborts polling and ignores a late response", async () => {
  let resolve;
  const controller = setup(() => new Promise(done => { resolve = done; }));
  const pending = controller.refreshInbox();
  controller.disconnect();
  resolve({ ok: true, json: async () => ({ html: '<div data-farmer-inbox-content>Late result</div>' }) });
  await pending;
  assert.equal(controller.inboxTarget.innerHTML, original);
});

function replyForm() {
  const button = { disabled: false };
  const form = { action: "/farmer-chatrooms/7/reply", querySelector: () => button, reset: () => { form.resetCalled = true; } };
  return { form, button };
}

test("sending a reply resets draft only after server success and reloads the conversation", async () => {
  let refreshed = 0;
  const controller = setup(async (url, options) => {
    assert.equal(url, "/farmer-chatrooms/7/reply");
    assert.equal(options.method, "POST");
    assert.equal(options.headers.Accept, "application/json");
    return { ok: true, json: async () => ({ success: true, message_id: 10, chatroom_id: 7 }) };
  });
  Object.assign(controller, { hasInboxTarget: false, hasFrameTarget: true, frameTarget: { reload: () => refreshed++ }, hasSendStatusTarget: true, sendStatusTarget: { textContent: "" } });
  const { form, button } = replyForm();
  await controller.sendReply({ preventDefault() {}, currentTarget: form });
  assert.equal(form.resetCalled, true);
  assert.equal(refreshed, 1);
  assert.equal(button.disabled, false);
  assert.match(controller.sendStatusTarget.textContent, /Saved in the farmer/);
});

test("failed or expired staff reply keeps the draft and attachments for retry", async () => {
  for (const response of [
    { ok: false, json: async () => ({ success: false, message: "File too large" }) },
    { ok: true, redirected: true },
    { ok: true, json: async () => { throw new Error("Network interrupted"); } }
  ]) {
    const controller = setup(async () => response);
    Object.assign(controller, { hasSendStatusTarget: true, sendStatusTarget: { textContent: "" } });
    const { form, button } = replyForm();
    await controller.sendReply({ preventDefault() {}, currentTarget: form });
    assert.equal(form.resetCalled, undefined);
    assert.equal(button.disabled, false);
    assert.notEqual(controller.sendStatusTarget.textContent, "Sending…");
  }
});
