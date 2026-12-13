import "phoenix_html"
import { Socket } from "phoenix"
import { LiveSocket } from "phoenix_live_view"
import topbar from "@/vendor/topbar"
import CopyToClipboard, { copyTextReliable } from "./hooks/copy_to_clipboard_hook"
import { createPlayerHook } from "membrane_webrtc_plugin"

window.oiraCopyText = copyTextReliable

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

topbar.config({ barColors: { 0: "#34d399" }, shadowColor: "rgba(0, 0, 0, .3)" })
window.addEventListener("phx:page-loading-start", _info => topbar.show(300))
window.addEventListener("phx:page-loading-stop", _info => topbar.hide())

liveSocket.connect()
window.liveSocket = liveSocket
