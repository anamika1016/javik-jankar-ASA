import { Controller } from "@hotwired/stimulus"

export default class extends Controller {
  static targets = ["select", "error"]
  static values = { url: String }

  disconnect() { this.request?.abort() }

  async change(event) {
    const start = this.selectTargets.indexOf(event.target)
    this.request?.abort()
    this.request = new AbortController()
    this.errorTarget.textContent = ""
    this.selectTargets.slice(start + 1).forEach(select => {
      select.replaceChildren(new Option(select.options[0].text, ""))
      select.disabled = true
    })
    const query = new URLSearchParams()
    this.selectTargets.forEach(select => query.set(select.dataset.field, select.value))
    try {
      const response = await fetch(`${this.urlValue}?${query}`, { signal: this.request.signal, headers: { Accept: "application/json" } })
      if (!response.ok) throw new Error("Location lookup failed")
      const data = await response.json()
      this.selectTargets.slice(start + 1).forEach(select => {
        for (const [label, value] of data.options[select.dataset.field] || []) select.add(new Option(label, value))
        select.disabled = false
      })
      if (query.get("block_name") && (data.options.gram_panchayat_name || []).length === 0) {
        this.errorTarget.textContent = "No Gram Panchayats available for this block. You can select a village directly."
      }
    } catch (error) {
      if (error.name === "AbortError") return
      this.selectTargets.forEach(select => { select.disabled = false })
      this.errorTarget.textContent = "Locations could not be loaded. Change the selection to retry."
    }
  }
}
