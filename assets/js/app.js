import "phoenix_html"
import { Socket } from "phoenix"
import { LiveSocket } from "phoenix_live_view"
import topbar from "@/vendor/topbar"
import CopyToClipboard, { copyTextReliable } from "./hooks/copy_to_clipboard_hook"
import { createPlayerHook } from "membrane_webrtc_plugin"

window.oiraCopyText = copyTextReliable

window.oiraSyncThemeButtons = function () {
  const dark = document.documentElement.dataset.theme === "dark"
  document.querySelectorAll("[data-theme-btn]").forEach(btn => {
    btn.setAttribute("aria-pressed", String(dark))
  })
}

window.oiraToggleTheme = function () {
  const root = document.documentElement
  const next = root.dataset.theme === "dark" ? "light" : "dark"
  root.dataset.theme = next
  try { localStorage.setItem("oira-theme", next) } catch {}
  window.oiraSyncThemeButtons()
}

window.addEventListener("DOMContentLoaded", window.oiraSyncThemeButtons)
window.addEventListener("phx:page-loading-stop", window.oiraSyncThemeButtons)

const iceServers = [{ urls: "stun:stun.l.google.com:19302" }]

let Hooks = {
  CopyToClipboard: CopyToClipboard,
  Player: {
    mounted() {
      return createPlayerHook(iceServers).mounted.call(this)
    },
    destroyed() {
      if (this.pc) {
        this.pc.onicecandidate = this.pc.ontrack = null
        this.pc.close()
      }
      this.el.srcObject?.getTracks().forEach(track => track.stop())
      this.el.srcObject = null
    }
  }
}

let csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")
let liveSocket = new LiveSocket("/live", Socket, {
  params: { _csrf_token: csrfToken },
  hooks: Hooks
})

topbar.config({ barColors: { 0: "#C2330F" }, shadowColor: "transparent" })
window.addEventListener("phx:page-loading-start", _info => topbar.show(300))
window.addEventListener("phx:page-loading-stop", _info => topbar.hide())

liveSocket.connect()
window.liveSocket = liveSocket
