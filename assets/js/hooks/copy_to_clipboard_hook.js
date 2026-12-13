export function copyTextReliable(text) {
  if (!text) return Promise.resolve(false)

  if (navigator.clipboard && typeof navigator.clipboard.writeText === "function") {
    return navigator.clipboard
      .writeText(text)
      .then(() => true)
      .catch(() => fallbackCopyText(text))
  }

  return Promise.resolve(fallbackCopyText(text))
}

function fallbackCopyText(text) {
  try {
    const ta = document.createElement("textarea")
    ta.value = text
    ta.setAttribute("readonly", "")
    ta.style.position = "fixed"
    ta.style.top = "0"
    ta.style.left = "-9999px"
    document.body.appendChild(ta)
    ta.focus()
    ta.select()
    ta.setSelectionRange(0, text.length)
    const ok = document.execCommand("copy")
    document.body.removeChild(ta)
    return Boolean(ok)
  } catch (_error) {
    return false
  }
}

const CopyToClipboard = {
  mounted() {
    this.copy = async () => {
      const target = document.querySelector(this.el.dataset.copyTarget)
      const label = this.el.querySelector("[data-copy-label]")

      if (!target || !label) return

      const original = label.dataset.originalLabel || label.textContent
      label.dataset.originalLabel = original

      const ok = await copyTextReliable(target.textContent.trim())
      if (ok) {
        label.textContent = "Copied!"
        this.el.dataset.copyState = "copied"
        clearTimeout(this._resetTimer)
        this._resetTimer = setTimeout(() => {
          label.textContent = original
          delete this.el.dataset.copyState
        }, 2500)
      } else {
        label.textContent = "Select & Copy"
        this.el.dataset.copyState = "failed"
      }
    }

    this.el.addEventListener("click", this.copy)
  },

  destroyed() {
    clearTimeout(this._resetTimer)
    this.el.removeEventListener("click", this.copy)
  }
}

export default CopyToClipboard
