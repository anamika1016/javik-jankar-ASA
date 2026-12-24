import { Controller } from "@hotwired/stimulus"

// Records a voice note in the browser and adds it to the form's file input,
// next to any files already chosen, so it is sent with the form as an upload.
export default class extends Controller {
  static targets = ["input", "button", "status"]
  static values = { idleLabel: { type: String, default: "🎤 Record" }, recordingLabel: { type: String, default: "⏹ Stop" } }

  connect() {
    // Show the chosen file's name, whether picked by hand or recorded.
    this.onChange = () => {
      const files = Array.from(this.inputTarget.files || [])
      if (files.length && !this.recording) this.show(files.map(file => file.name).join(", "))
    }
    this.inputTarget.addEventListener("change", this.onChange)
  }

  disconnect() {
    this.inputTarget.removeEventListener("change", this.onChange)
    this.stream?.getTracks().forEach(track => track.stop())
  }

  async toggle(event) {
    event.preventDefault()
    if (this.recorder?.state === "recording") {
      this.recorder.stop()
      return
    }
    if (!navigator.mediaDevices?.getUserMedia || typeof MediaRecorder === "undefined") {
      this.show("Is browser mein voice record nahi ho sakta.")
      return
    }
    try {
      this.stream = await navigator.mediaDevices.getUserMedia({ audio: true })
    } catch (_) {
      this.show("Microphone ki permission nahi mili.")
      return
    }
    const type = ["audio/webm", "audio/ogg", "audio/mp4"].find(candidate => MediaRecorder.isTypeSupported?.(candidate)) || ""
    this.chunks = []
    this.recorder = new MediaRecorder(this.stream, type ? { mimeType: type } : undefined)
    this.recorder.addEventListener("dataavailable", event => { if (event.data.size) this.chunks.push(event.data) })
    this.recorder.addEventListener("stop", () => this.finish())
    this.recorder.start()
    this.recording = true
    this.buttonTarget.textContent = this.recordingLabelValue
    this.buttonTarget.classList.add("is-recording")
    this.show("Recording… bolna shuru karein")
  }

  finish() {
    this.stream?.getTracks().forEach(track => track.stop())
    this.recording = false
    this.buttonTarget.textContent = this.idleLabelValue
    this.buttonTarget.classList.remove("is-recording")
    const mime = (this.recorder.mimeType || "audio/webm").split(";")[0]
    const extension = mime.includes("ogg") ? "ogg" : mime.includes("mp4") ? "m4a" : "webm"
    const file = new File(this.chunks, `voice-note-${Date.now()}.${extension}`, { type: mime })
    if (!file.size) {
      this.show("Kuch record nahi hua. Dobara try karein.")
      return
    }
    const transfer = new DataTransfer()
    if (this.inputTarget.multiple) Array.from(this.inputTarget.files).forEach(existing => transfer.items.add(existing))
    transfer.items.add(file)
    this.inputTarget.files = transfer.files
    this.inputTarget.dispatchEvent(new Event("change", { bubbles: true }))
    this.show(`Voice note ready (${Math.max(1, Math.round(file.size / 1024))} KB). Send dabayein.`)
  }

  show(text) {
    if (this.hasStatusTarget) this.statusTarget.textContent = text
  }
}
