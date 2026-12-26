import { Controller } from "@hotwired/stimulus"

// Records a voice note in the browser. While recording it shows a pulsing red
// dot, a running timer and Stop / Cancel; afterwards a player to listen back,
// Delete, and Send voice. The recording is added to the form's file input
// (next to any files already chosen) and sent with the form as an upload.
const MAX_SECONDS = 300

export default class extends Controller {
  static targets = ["input", "button", "status", "panel"]
  static values = { idleLabel: { type: String, default: "🎤 Record" }, recordingLabel: { type: String, default: "⏹ Stop" } }

  connect() {
    this.onChange = () => {
      const files = Array.from(this.inputTarget.files || [])
      if (files.length && !this.recording) this.show(files.map(file => file.name).join(", "))
    }
    this.onReset = () => setTimeout(() => this.clearPanel(), 0)
    this.inputTarget.addEventListener("change", this.onChange)
    this.element.addEventListener("reset", this.onReset)
  }

  disconnect() {
    this.inputTarget.removeEventListener("change", this.onChange)
    this.element.removeEventListener("reset", this.onReset)
    this.stopTimer()
    this.stream?.getTracks().forEach(track => track.stop())
    if (this.previewUrl) URL.revokeObjectURL(this.previewUrl)
  }

  async toggle(event) {
    event?.preventDefault()
    if (this.recorder?.state === "recording") {
      this.stop()
      return
    }
    if (!navigator.mediaDevices?.getUserMedia || typeof MediaRecorder === "undefined") {
      this.show("Is browser mein voice record nahi ho sakta. Chrome ya Edge use karein.")
      return
    }
    try {
      this.stream = await navigator.mediaDevices.getUserMedia({ audio: true })
    } catch (_) {
      this.show("Microphone ki permission nahi mili. Browser mein mic allow karein.")
      return
    }
    this.removeRecordedFile()
    // M4A (AAC) first: phones play it everywhere; WebM is the fallback.
    const type = ["audio/mp4;codecs=mp4a.40.2", "audio/mp4", "audio/webm;codecs=opus", "audio/webm", "audio/ogg"].find(candidate => MediaRecorder.isTypeSupported?.(candidate)) || ""
    this.chunks = []
    this.cancelled = false
    this.recorder = new MediaRecorder(this.stream, type ? { mimeType: type } : undefined)
    this.recorder.addEventListener("dataavailable", event => { if (event.data.size) this.chunks.push(event.data) })
    this.recorder.addEventListener("stop", () => this.finish())
    this.recorder.start()
    this.recording = true
    this.startedAt = Date.now()
    this.buttonTarget.textContent = this.recordingLabelValue
    this.buttonTarget.classList.add("is-recording")
    this.renderRecording()
    this.timer = setInterval(() => this.tick(), 250)
    this.show("")
  }

  stop(event) {
    event?.preventDefault()
    if (this.recorder?.state === "recording") this.recorder.stop()
  }

  cancel(event) {
    event?.preventDefault()
    this.cancelled = true
    this.stop()
  }

  finish() {
    this.stopTimer()
    this.stream?.getTracks().forEach(track => track.stop())
    this.recording = false
    this.buttonTarget.textContent = this.idleLabelValue
    this.buttonTarget.classList.remove("is-recording")
    if (this.cancelled) {
      this.clearPanel()
      this.show("Recording cancel ho gayi.")
      return
    }
    const mime = (this.recorder.mimeType || "audio/webm").split(";")[0]
    const extension = mime.includes("ogg") ? "ogg" : mime.includes("mp4") ? "m4a" : "webm"
    const file = new File(this.chunks, `voice-note-${Date.now()}.${extension}`, { type: mime })
    if (!file.size) {
      this.clearPanel()
      this.show("Kuch record nahi hua. Dobara try karein.")
      return
    }
    const transfer = new DataTransfer()
    if (this.inputTarget.multiple) Array.from(this.inputTarget.files).forEach(existing => transfer.items.add(existing))
    transfer.items.add(file)
    this.inputTarget.files = transfer.files
    this.recordedName = file.name
    this.inputTarget.dispatchEvent(new Event("change", { bubbles: true }))
    this.renderRecorded(file)
    this.show("")
  }

  // Removes the recording from the form so it is not sent.
  discard(event) {
    event?.preventDefault()
    this.removeRecordedFile()
    this.inputTarget.dispatchEvent(new Event("change", { bubbles: true }))
    this.clearPanel()
    this.show("Recording hata di gayi.")
  }

  send(event) {
    event?.preventDefault()
    this.element.requestSubmit()
  }

  removeRecordedFile() {
    if (!this.recordedName) return
    const transfer = new DataTransfer()
    Array.from(this.inputTarget.files).filter(file => file.name !== this.recordedName).forEach(file => transfer.items.add(file))
    this.inputTarget.files = transfer.files
    this.recordedName = null
  }

  tick() {
    const seconds = Math.floor((Date.now() - this.startedAt) / 1000)
    const clock = this.hasPanelTarget && this.panelTarget.querySelector("[data-voice-clock]")
    if (clock) clock.textContent = this.formatTime(seconds)
    if (seconds >= MAX_SECONDS) this.stop()
  }

  stopTimer() {
    clearInterval(this.timer)
    this.timer = null
  }

  formatTime(seconds) {
    return `${String(Math.floor(seconds / 60)).padStart(2, "0")}:${String(seconds % 60).padStart(2, "0")}`
  }

  renderRecording() {
    if (!this.hasPanelTarget) return this.show("Recording… bolna shuru karein. Rokne ke liye Stop dabayein.")
    this.panelTarget.hidden = false
    this.panelTarget.className = "voice-panel is-recording"
    this.panelTarget.innerHTML = `
      <span class="voice-dot" aria-hidden="true"></span>
      <strong class="voice-label">Recording…</strong>
      <span class="voice-clock" data-voice-clock role="timer" aria-live="off">00:00</span>
      <span class="voice-hint">Bolna shuru karein</span>
      <button type="button" class="voice-btn voice-btn-stop" data-action="voice-recorder#stop">⏹ Stop</button>
      <button type="button" class="voice-btn voice-btn-ghost" data-action="voice-recorder#cancel">✕ Cancel</button>`
  }

  renderRecorded(file) {
    if (!this.hasPanelTarget) return this.show(`Voice note ready (${Math.max(1, Math.round(file.size / 1024))} KB). Send dabayein.`)
    if (this.previewUrl) URL.revokeObjectURL(this.previewUrl)
    this.previewUrl = URL.createObjectURL(file)
    const seconds = Math.max(1, Math.round((Date.now() - this.startedAt) / 1000))
    this.panelTarget.hidden = false
    this.panelTarget.className = "voice-panel is-ready"
    this.panelTarget.innerHTML = `
      <span class="voice-ready-icon" aria-hidden="true">🎙️</span>
      <strong class="voice-label">Voice note ready · ${this.formatTime(seconds)}</strong>
      <audio controls src="${this.previewUrl}" class="voice-preview"></audio>
      <button type="button" class="voice-btn voice-btn-ghost" data-action="voice-recorder#discard">🗑 Delete</button>
      <button type="button" class="voice-btn voice-btn-send" data-action="voice-recorder#send">➤ Send voice</button>`
  }

  clearPanel() {
    if (this.previewUrl) URL.revokeObjectURL(this.previewUrl)
    this.previewUrl = null
    this.recordedName = null
    if (!this.hasPanelTarget) return
    this.panelTarget.hidden = true
    this.panelTarget.innerHTML = ""
  }

  show(text) {
    if (this.hasStatusTarget) this.statusTarget.textContent = text
  }
}
