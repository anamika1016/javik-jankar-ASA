import { Controller } from "@hotwired/stimulus"

export default class extends Controller {
  static targets = ["frame", "inbox", "refreshStatus", "sendStatus", "fileNames", "pendingCount"]
  static values = { inboxUrl: String }

  connect() {
    this.scrollToLatest = true
    this.timer = setInterval(() => {
      if (!document.hidden && this.hasInboxTarget) this.refreshInbox()
      if (!document.hidden && this.hasFrameTarget && !this.frameTarget.hasAttribute("busy")) {
        // Replacing the message frame would interrupt a voice note in progress.
        if (Array.from(this.frameTarget.querySelectorAll("audio")).some(audio => !audio.paused && !audio.ended)) return
        const log = this.frameTarget.querySelector("[role=log]")
        if (log) {
          this.scrollToLatest = log.scrollHeight - log.scrollTop - log.clientHeight < 60
          this.scrollPosition = log.scrollTop
        }
        this.frameTarget.reload()
      }
    }, 5000)
  }

  disconnect() {
    clearInterval(this.timer)
    this.inboxRequest?.abort()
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
      if (this.hasFileNamesTarget) this.fileNamesTarget.textContent = "Photos & voice notes · up to 5 files, 10 MB each"
      if (this.hasSendStatusTarget) this.sendStatusTarget.textContent = "✓ Saved in the farmer's chat"
      this.scrollToLatest = true
      if (this.hasFrameTarget) this.frameTarget.reload()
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

  restoreScroll() {
    const log = this.hasFrameTarget && this.frameTarget.querySelector("[role=log]")
    if (log) log.scrollTop = this.scrollToLatest ? log.scrollHeight : (this.scrollPosition || 0)
  }
}
