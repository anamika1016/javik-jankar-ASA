import { Controller } from "@hotwired/stimulus"

export default class extends Controller {
  static targets = ["frame"]

  connect() {
    this.scrollToLatest = true
    this.timer = setInterval(() => {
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
  }

  restoreScroll() {
    const log = this.hasFrameTarget && this.frameTarget.querySelector("[role=log]")
    if (log) log.scrollTop = this.scrollToLatest ? log.scrollHeight : (this.scrollPosition || 0)
  }
}
