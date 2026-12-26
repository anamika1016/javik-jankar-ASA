import { Controller } from "@hotwired/stimulus"

export default class extends Controller {
  static targets = ["log", "inbox", "refreshStatus", "sendStatus", "fileNames", "pendingCount", "replyBar", "replySender", "replyPreview", "replyTo", "emojiPicker"]
  static values = { inboxUrl: String, messagesUrl: String, roomId: Number, lastMessageId: Number }

  connect() {
    this.scrollToLatest = true
    this.restoreScroll()
    this.scrollToLatest = false
    this.timer = setInterval(() => {
      if (!document.hidden && this.hasInboxTarget) this.refreshInbox()
      if (!document.hidden && this.hasLogTarget) this.refreshMessages()
    }, 5000)
  }

  disconnect() {
    clearInterval(this.timer)
    this.inboxRequest?.abort()
    this.messagesRequest?.abort()
  }

  // Reply to one particular message, like WhatsApp.
  replyTo(event) {
    event.preventDefault()
    if (!this.hasReplyToTarget) return
    const button = event.currentTarget
    this.replyToTarget.value = button.dataset.messageId
    this.replySenderTarget.textContent = button.dataset.sender || ""
    this.replyPreviewTarget.textContent = button.dataset.preview || ""
    this.replyBarTarget.hidden = false
    this.element.querySelector(".messenger-composer textarea")?.focus()
  }

  cancelReply(event) {
    event?.preventDefault()
    if (!this.hasReplyToTarget) return
    this.replyToTarget.value = ""
    this.replyBarTarget.hidden = true
  }

  insertEmoji(event) {
    const textarea = this.element.querySelector(".messenger-composer textarea")
    if (!textarea) return
    const emoji = event.currentTarget.dataset.emoji || ""
    const start = textarea.selectionStart ?? textarea.value.length
    const end = textarea.selectionEnd ?? textarea.value.length
    textarea.value = textarea.value.slice(0, start) + emoji + textarea.value.slice(end)
    textarea.focus()
    textarea.selectionStart = textarea.selectionEnd = start + emoji.length
  }

  jumpTo(event) {
    event.preventDefault()
    const target = this.element.querySelector(`[data-message-id="${event.currentTarget.dataset.targetId}"]`)
    if (!target) return
    target.scrollIntoView({ behavior: "smooth", block: "center" })
    target.classList.add("is-highlighted")
    setTimeout(() => target.classList.remove("is-highlighted"), 1600)
  }

  selectedFiles(event) {
    if (!this.hasFileNamesTarget) return
    const files = Array.from(event.target.files || [])
    this.fileNamesTarget.textContent = files.length ? files.map(file => file.name).join(", ") : "Photos & voice notes · up to 5 files, 10 MB each"
  }

  async sendReply(event) {
    event.preventDefault()
    if (this.sending) return
    const form = event.currentTarget
    const button = form.querySelector("button[type=submit]")
    this.sending = true
    if (button) button.disabled = true
    if (this.hasSendStatusTarget) this.sendStatusTarget.textContent = "Sending…"
    try {
      const response = await fetch(form.action, {
        method: "POST", body: new FormData(form), credentials: "same-origin",
        headers: { Accept: "application/json" }
      })
      if (response.redirected) throw new Error("Session expired. Please sign in again. Your draft is still here.")
      const payload = await response.json()
      if (!response.ok || payload.success !== true) throw new Error(payload.message || "Reply could not be sent. Please try again.")
      form.reset()
      this.cancelReply()
      if (this.hasFileNamesTarget) this.fileNamesTarget.textContent = "Photos & voice notes · up to 5 files, 10 MB each"
      if (this.hasSendStatusTarget) this.sendStatusTarget.textContent = "✓ Saved in the farmer's chat"
      this.scrollToLatest = true
      if (payload.message_html && this.hasLogTarget) {
        // The reply is already saved: render it immediately without clearing
        // the current history or waiting for the background poll to finish.
        try { this.appendMessages([{ id: payload.message_id, html: payload.message_html }]) } catch (_) { /* The next poll can recover the saved reply. */ }
      }
      if (this.hasLogTarget) this.refreshMessages(true)
      if (this.hasInboxTarget) this.refreshInbox()
    } catch (error) {
      if (this.hasSendStatusTarget) this.sendStatusTarget.textContent = error.message || "Connection problem. Your draft is still here."
    } finally {
      this.sending = false
      if (button) button.disabled = false
    }
  }

  async refreshInbox() {
    if (this.inboxRequest || !this.hasInboxUrlValue) return
    const request = new AbortController()
    this.inboxRequest = request
    try {
      const response = await fetch(this.inboxUrlValue, {
        headers: { Accept: "application/json" },
        credentials: "same-origin", cache: "no-store", signal: request.signal
      })
      if (!response.ok || response.redirected) throw new Error("Refresh unavailable")
      const payload = await response.json()
      if (typeof payload.html !== "string" || !payload.html.includes("data-farmer-inbox-content")) {
        throw new Error("Invalid inbox response")
      }
      if (request.signal.aborted) return
      // Keep the server-rendered list until a complete, valid update arrives.
      this.inboxTarget.innerHTML = payload.html
      if (this.hasPendingCountTarget && Number.isInteger(payload.pending_count)) {
        this.pendingCountTarget.textContent = `${payload.pending_count} awaiting reply`
      }
      if (this.hasRefreshStatusTarget) this.refreshStatusTarget.textContent = ""
    } catch (error) {
      if (error.name !== "AbortError" && this.hasRefreshStatusTarget) {
        this.refreshStatusTarget.textContent = "Refresh unavailable. Your loaded conversations are still shown; retrying automatically."
      }
    } finally {
      if (this.inboxRequest === request) this.inboxRequest = null
    }
  }

  async refreshMessages(force = false) {
    if (!this.hasMessagesUrlValue || !this.messagesUrlValue || !this.hasLogTarget) return
    if (this.messagesRequest) {
      if (force) this.messagesRefreshQueued = true
      return
    }
    const request = new AbortController()
    this.messagesRequest = request
    const cursor = this.lastMessageIdValue || 0
    try {
      const separator = this.messagesUrlValue.includes("?") ? "&" : "?"
      const response = await fetch(`${this.messagesUrlValue}${separator}after_id=${cursor}`, {
        headers: { Accept: "application/json" }, credentials: "same-origin",
        cache: "no-store", signal: request.signal
      })
      if (!response.ok || response.redirected) throw new Error("Refresh unavailable")
      const payload = await response.json()
      if (payload.chatroom_id !== this.roomIdValue || !Array.isArray(payload.messages)) throw new Error("Invalid chat response")
      if (request.signal.aborted) return
      this.appendMessages(payload.messages)
      if (payload.messages.length) this.lastMessageIdValue = Math.max(cursor, ...payload.messages.map(message => message.id))
    } catch (error) {
      // Do not clear existing messages on empty/error/login responses.
      if (error.name !== "AbortError" && this.hasRefreshStatusTarget) {
        this.refreshStatusTarget.textContent = "Messages could not refresh. Your conversation is still shown; retrying automatically."
      }
    } finally {
      if (this.messagesRequest === request) this.messagesRequest = null
      if (this.messagesRefreshQueued && !request.signal.aborted) {
        this.messagesRefreshQueued = false
        this.refreshMessages()
      }
    }
  }

  appendMessages(messages) {
    const log = this.logTarget
    // Validate the whole batch before modifying the current conversation.
    const nodes = messages.map(message => {
      if (!Number.isSafeInteger(message.id) || typeof message.html !== "string") throw new Error("Invalid message")
      const parsed = new DOMParser().parseFromString(message.html, "text/html")
      const node = parsed.body.firstElementChild
      if (!node?.matches("article.support-message[data-message-id]") || Number(node.dataset.messageId) !== message.id) {
        throw new Error("Invalid message content")
      }
      return node
    })
    const follow = this.scrollToLatest || log.scrollHeight - log.scrollTop - log.clientHeight < 60
    for (const node of nodes) {
      if (log.querySelector(`[data-message-id="${node.dataset.messageId}"]`)) continue
      const next = Array.from(log.querySelectorAll("[data-message-id]")).find(existing => Number(existing.dataset.messageId) > Number(node.dataset.messageId))
      log.insertBefore(node, next || null)
      log.querySelector("[data-empty-chat]")?.remove()
    }
    if (nodes.length && follow) log.scrollTop = log.scrollHeight
    this.scrollToLatest = false
  }

  restoreScroll() {
    if (this.hasLogTarget && this.scrollToLatest) this.logTarget.scrollTop = this.logTarget.scrollHeight
  }
}
