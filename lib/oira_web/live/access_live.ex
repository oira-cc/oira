defmodule OiraWeb.AccessLive do
  @moduledoc """
  Minimal public PIN entry surface styled in Oira's paper-and-ink system
  (Light and Dark themes matching https://oira.cc), with physical-presence
  spoken pairing PIN recovery directly through Reachy Mini's speaker.
  """

  use OiraWeb, :live_view

  alias Oira.Access
  alias OiraWeb.AccessAuth

  @impl true
  def mount(params, session, socket) do
    return_to =
      params["return_to"] || Map.get(session, "access_return_to", "/")

    {:ok,
     socket
     |> assign(:page_title, "Connect to Oira")
     |> assign(:locale, "en")
     |> assign(:return_to, AccessAuth.safe_return_to(return_to))
     |> assign(:entry_error, entry_error(params["error"]))
     |> assign(:spoken_status, nil)
     |> assign(:spoken_cooldown, 0)
     |> assign(:form, to_form(%{"pin" => ""}, as: :access))}
  end

  @impl true
  def handle_event("set_locale", %{"locale" => lang}, socket) when lang in ["en", "es"] do
    {:noreply, assign(socket, :locale, lang)}
  end

  def handle_event("request_spoken_pin", _params, socket) do
    if socket.assigns.spoken_cooldown > 0 do
      {:noreply, socket}
    else
      case Access.request_spoken_pin(language: socket.assigns.locale) do
        {:ok, %{cooldown_seconds: cooldown_s}} ->
          if connected?(socket), do: Process.send_after(self(), :spoken_cooldown_tick, 1_000)

          {:noreply,
           socket
           |> assign(:entry_error, nil)
           |> assign(:spoken_cooldown, cooldown_s)
           |> assign(:spoken_status, :announced)}

        {:error, {:cooldown, remaining_s}} ->
          if connected?(socket), do: Process.send_after(self(), :spoken_cooldown_tick, 1_000)

          {:noreply,
           socket
           |> assign(:spoken_cooldown, remaining_s)
           |> assign(:spoken_status, :cooldown)}
      end
    end
  end

  @impl true
  def handle_info(:spoken_cooldown_tick, socket) do
    next = max(socket.assigns.spoken_cooldown - 1, 0)
    if next > 0 and connected?(socket), do: Process.send_after(self(), :spoken_cooldown_tick, 1_000)
    {:noreply, assign(socket, :spoken_cooldown, next)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <div class="min-h-screen oira-paper flex flex-col">
      <header class="w-full max-w-[1180px] mx-auto px-5 sm:px-8 py-5 flex items-center justify-between border-b border-rule">
        <a href="/" class="inline-flex items-center gap-2.5 text-ink no-underline">
          <svg class="oira-mark block" viewBox="0 0 120 120" width="30" height="30" aria-hidden="true">
            <rect class="hear" x="15" y="37" width="12" height="46" rx="6" />
            <rect class="see" x="34.5" y="19" width="12" height="82" rx="6" />
            <rect class="move" x="54" y="12" width="12" height="96" rx="6" />
            <rect class="think" x="73.5" y="19" width="12" height="82" rx="6" />
            <rect class="speak" x="93" y="37" width="12" height="46" rx="6" />
          </svg>
          <span class="font-serif font-medium text-[1.7rem] tracking-[-0.02em] leading-none">oira</span>
        </a>
        <div class="flex items-center gap-3">
          <div class="inline-flex items-center gap-1 font-mono text-xs border border-rule rounded-oira p-0.5">
            <button
              type="button"
              phx-click="set_locale"
              phx-value-locale="en"
              class={["px-2 py-1 rounded-[3px] transition-colors", if(@locale == "en", do: "bg-ink text-paper", else: "text-ink-2 hover:text-ink")]}
            >
              EN
            </button>
            <button
              type="button"
              phx-click="set_locale"
              phx-value-locale="es"
              class={["px-2 py-1 rounded-[3px] transition-colors", if(@locale == "es", do: "bg-ink text-paper", else: "text-ink-2 hover:text-ink")]}
            >
              ES
            </button>
          </div>
          <button
            id="access-theme-btn"
            type="button"
            class="oira-theme-btn"
            data-theme-btn
            phx-update="ignore"
            onclick="window.oiraToggleTheme && window.oiraToggleTheme()"
            aria-pressed="false"
            aria-label="Dark theme"
            title="Dark theme"
          >
            <svg viewBox="0 0 24 24" width="22" height="22" aria-hidden="true">
              <circle cx="12" cy="12" r="8.25" fill="none" stroke="currentColor" stroke-width="1.5" />
              <path d="M12 3.75a8.25 8.25 0 0 1 0 16.5z" fill="currentColor" />
            </svg>
          </button>
        </div>
      </header>

      <main class="flex-1 flex items-center justify-center px-5 py-12">
        <section class="w-full max-w-md border-t-2 border-ink pt-7 space-y-6">
          <div class="space-y-2">
            <p class="font-mono text-sm text-ink-2">
              {if @locale == "es", do: "Reachy Mini · acceso local", else: "Reachy Mini · local access"}
            </p>
            <h1 class="text-4xl font-normal tracking-[-0.018em] leading-tight text-ink">
              {if @locale == "es", do: "Conectemos", else: "Let’s connect"}
            </h1>
            <p class="text-lg leading-relaxed text-ink-2">
              {if @locale == "es",
                do: "Introduce el código de seis dígitos o pídele a Oira que te lo diga en voz alta si estás en la habitación.",
                else: "Enter your six-digit pairing PIN, or ask Oira to speak a fresh code aloud if you’re in the room."}
            </p>
          </div>

          <div
            :if={@entry_error}
            id="pin-error"
            class="pen-you pl-4 py-2 space-y-1"
            role="alert"
          >
            <p class="font-semibold text-lg text-ink">{@entry_error.title}</p>
            <p class="text-base text-ink-2">{@entry_error.message}</p>
          </div>

          <div
            :if={@spoken_status == :announced}
            id="spoken-pin-notice"
            class="pen-speak pl-4 py-2 space-y-1"
            role="status"
            aria-live="polite"
          >
            <p class="font-semibold text-base text-ink">
              {if @locale == "es",
                do: "Escucha a Reachy Mini — Oira está diciendo tu código en voz alta",
                else: "Listen to Reachy Mini — Oira is speaking your code aloud"}
            </p>
            <p class="text-sm text-ink-2">
              {if @locale == "es",
                do: "Válido 5 minutos, de un solo uso y nunca mostrado en pantalla.",
                else: "Valid for 5 minutes, single-use, and never shown on screen."}
            </p>
          </div>

          <div
            :if={@spoken_status == :cooldown}
            id="spoken-pin-cooldown"
            class="pen-think pl-4 py-2 space-y-1"
            role="status"
          >
            <p class="text-sm text-ink-2">
              {if @locale == "es",
                do: "Espera #{@spoken_cooldown} s antes de pedir otro código hablado.",
                else: "Please wait #{@spoken_cooldown}s before asking Oira to speak another code."}
            </p>
          </div>

          <.form
            for={@form}
            action={~p"/access/pin"}
            method="post"
            class="space-y-5"
          >
            <div>
              <label for={@form[:pin].id} class="block font-mono text-sm text-ink-2 mb-2">
                {if @locale == "es", do: "Código de enlace", else: "Pairing PIN"}
              </label>
              <input
                id={@form[:pin].id}
                name={@form[:pin].name}
                value={@form[:pin].value}
                type="text"
                inputmode="numeric"
                autocomplete="one-time-code"
                maxlength="6"
                pattern="[0-9]{6}"
                aria-describedby="pin-help"
                phx-mounted={JS.focus()}
                placeholder="000000"
                class="w-full rounded-oira border border-ink bg-wash px-4 py-4 text-center font-mono text-3xl tracking-[0.35em] text-ink placeholder:text-rule focus:outline-none"
                required
              />
              <p id="pin-help" class="mt-2 font-mono text-xs text-ink-2">
                {if @locale == "es", do: "Seis dígitos, sin espacios.", else: "Six digits, no spaces."}
              </p>
            </div>
            <input type="hidden" name="access[return_to]" value={@return_to} />
            <button type="submit" class="oira-btn w-full text-lg">
              {if @locale == "es", do: "Conectar con Oira", else: "Connect to Oira"}
            </button>
          </.form>

          <div class="border-t border-hair pt-5 space-y-3">
            <div class="flex items-center justify-between gap-2">
              <p class="font-mono text-xs uppercase tracking-[0.08em] text-ink-2">
                {if @locale == "es", do: "¿Estás junto a Oira?", else: "In the room with Oira?"}
              </p>
              <span class="font-mono text-[11px] text-ink-2">
                {if @locale == "es", do: "solo por altavoz", else: "speaker-only"}
              </span>
            </div>
            <button
              id="speak-pin-btn"
              type="button"
              phx-click="request_spoken_pin"
              disabled={@spoken_cooldown > 0}
              class={[
                "oira-btn-ghost w-full justify-center py-3 text-base",
                @spoken_cooldown > 0 && "opacity-55 cursor-not-allowed"
              ]}
            >
              <%= if @spoken_cooldown > 0 do %>
                {if @locale == "es",
                  do: "Código hablado · espera #{@spoken_cooldown}s",
                  else: "Code spoken · wait #{@spoken_cooldown}s"}
              <% else %>
                {if @locale == "es",
                  do: "Pedir a Oira que diga un PIN de 6 dígitos",
                  else: "Ask Oira to speak a 6-digit PIN"}
              <% end %>
            </button>
            <p class="text-sm text-ink-2 leading-relaxed">
              {if @locale == "es",
                do: "Prueba física de presencia: solo quien escucha al robot en la sala oye el código. ¿Tienes un enlace? Ábrelo directamente en este dispositivo.",
                else: "Physical-presence proof: only someone hearing the robot in the room receives the digits. Have a link? Open it directly on this device."}
            </p>
          </div>
        </section>
      </main>
    </div>
    """
  end

  defp entry_error("invalid") do
    %{title: "That PIN didn’t work", message: "Check all six numbers and try again."}
  end

  defp entry_error("expired") do
    %{title: "That PIN has expired", message: "Ask the robot owner or ask Oira to speak a new pairing PIN."}
  end

  defp entry_error("rate_limited") do
    %{title: "Too many attempts", message: "Wait a minute before trying another pairing PIN."}
  end

  defp entry_error(_state), do: nil
end
