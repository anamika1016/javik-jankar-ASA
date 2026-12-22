const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const vm = require("node:vm");

function messageNode(id) {
  return { dataset: { messageId: String(id) }, matches: selector => selector === "article.support-message[data-message-id]" };
}
class MessageParser {
  parseFromString(html) {
    const match = html.match(/<article[^>]*class="support-message[^"]*"[^>]*data-message-id="(\d+)"/);
    return { body: { firstElementChild: match ? messageNode(Number(match[1])) : null } };
  }
}
function messageLog(ids = [1]) {
  const log = { nodes: ids.map(messageNode), scrollTop: 0, clientHeight: 100,
    get scrollHeight() { return this.nodes.length * 100; },
    querySelector(selector) {
      const match = selector.match(/data-message-id="(\d+)"/);
      return match ? this.nodes.find(node => node.dataset.messageId === match[1]) : null;
    },
    querySelectorAll() { return this.nodes; },
    insertBefore(node, next) {
      const index = next ? this.nodes.indexOf(next) : this.nodes.length;
      this.nodes.splice(index, 0, node);
    }
  };
  Object.defineProperty(log, "innerHTML", { set() { throw new Error("Existing history must never be replaced"); } });
  return log;
}
const renderedMessage = id => ({ id, html: `<article class="support-message farmer" data-message-id="${id}">Message ${id}</article>` });


function setup(fetch) {
  const context = { Controller: class {}, AbortController, DOMParser: MessageParser, FormData: class { constructor(form) { this.form = form; } }, fetch, document: { hidden: false }, setInterval: () => 1, clearInterval() {} };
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
  Object.assign(controller, { hasInboxTarget: false, hasLogTarget: true, refreshMessages: () => refreshed++, hasSendStatusTarget: true, sendStatusTarget: { textContent: "" } });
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

function enableMessagePolling(controller, ids = [1]) {
  const log = messageLog(ids);
  Object.assign(controller, { hasLogTarget: true, logTarget: log, hasMessagesUrlValue: true,
    messagesUrlValue: "/farmer-chatrooms/7/messages", roomIdValue: 7, lastMessageIdValue: ids.at(-1) || 0 });
  return log;
}

test("message polls append only new bubbles and keep existing voice player nodes", async () => {
  const controller = setup(async (url) => {
    assert.equal(url, "/farmer-chatrooms/7/messages?after_id=1");
    return { ok: true, json: async () => ({ chatroom_id: 7, messages: [renderedMessage(2), renderedMessage(3)] }) };
  });
  const log = enableMessagePolling(controller);
  const originalMessage = log.nodes[0];
  originalMessage.audio = { playing: true, currentTime: 42 };
  await controller.refreshMessages();
  assert.deepEqual(log.nodes.map(node => Number(node.dataset.messageId)), [1, 2, 3]);
  assert.equal(log.nodes[0], originalMessage);
  assert.equal(log.nodes[0].audio.currentTime, 42);
  assert.equal(controller.lastMessageIdValue, 3);
});

test("empty failed redirected or malformed message polls never erase visible replies", async () => {
  for (const response of [
    { ok: true, json: async () => ({ chatroom_id: 7, messages: [] }) },
    { ok: false },
    { ok: true, redirected: true },
    { ok: true, json: async () => ({ chatroom_id: 8, messages: [renderedMessage(3)] }) },
    { ok: true, json: async () => ({ chatroom_id: 7, messages: [{ id: 3, html: "<div>Login</div>" }] }) },
    { ok: true, json: async () => { throw new Error("Connection dropped"); } }
  ]) {
    const controller = setup(async () => response);
    const log = enableMessagePolling(controller, [1, 2]);
    const originalNodes = [...log.nodes];
    await controller.refreshMessages();
    assert.deepEqual(log.nodes, originalNodes);
    assert.equal(controller.lastMessageIdValue, 2);
  }
});

test("slow message polling preserves history and cannot overlap", async () => {
  let resolve, calls = 0;
  const controller = setup(() => { calls++; return new Promise(done => resolve = done); });
  const log = enableMessagePolling(controller, [1, 2]);
  const pending = controller.refreshMessages();
  await controller.refreshMessages();
  assert.equal(calls, 1);
  assert.equal(log.nodes.length, 2);
  resolve({ ok: true, json: async () => ({ chatroom_id: 7, messages: [renderedMessage(3)] }) });
  await pending;
  assert.equal(log.nodes.length, 3);
});

test("an immediately rendered staff reply is deduplicated and late farmer messages keep chronological order", () => {
  const controller = setup(async () => {});
  const log = enableMessagePolling(controller);
  controller.appendMessages([renderedMessage(10)]);
  assert.equal(controller.lastMessageIdValue, 1, "Immediate render must not skip unseen earlier messages");
  controller.appendMessages([renderedMessage(5), renderedMessage(10)]);
  assert.deepEqual(log.nodes.map(node => Number(node.dataset.messageId)), [1, 5, 10]);
});

test("viewing older messages preserves scroll position when new messages arrive", () => {
  const controller = setup(async () => {});
  const log = enableMessagePolling(controller, [1, 2, 3, 4, 5]);
  log.scrollTop = 50;
  controller.appendMessages([renderedMessage(6)]);
  assert.equal(log.scrollTop, 50);
});
