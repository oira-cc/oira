defmodule OiraWeb.AccessLive do
  @moduledoc """
  Minimal public PIN entry surface styled in Oira's paper-and-ink system
  (Light and Dark themes matching https://oira.cc).
  """

  use OiraWeb, :live_view

  alias OiraWeb.AccessAuth

  @impl true
  def mount(params, session, socket) do
    return_to =
      params["return_to"] || Map.get(session, "access_return_to", "/")

    {:ok,
     socket
     |> assign(:page_title, "Connect to Oira")
     |> assign(:return_to, AccessAuth.safe_return_to(return_to))
     |> assign(:entry_error, entry_error(params["error"]))
     |> assign(:form, to_form(%{"pin" => ""}, as: :access))}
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
      </header>

      <main class="flex-1 flex items-center justify-center px-5 py-12">
        <section class="w-full max-w-md border-t-2 border-ink pt-7 space-y-6">
          <div class="space-y-2">
            <p class="font-mono text-sm text-ink-2">Reachy Mini · local access</p>
            <h1 class="text-4xl font-normal tracking-[-0.018em] leading-tight text-ink">
              Let’s connect
            </h1>
            <p class="text-lg leading-relaxed text-ink-2">
              Ask the robot owner for the six-digit pairing PIN, then type it below.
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

          <.form
            for={@form}
            action={~p"/access/pin"}
            method="post"
            class="space-y-5"
          >
            <div>
              <label for={@form[:pin].id} class="block font-mono text-sm text-ink-2 mb-2">
                Pairing PIN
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
                Six digits, no spaces.
              </p>
            </div>
            <input type="hidden" name="access[return_to]" value={@return_to} />
            <button type="submit" class="oira-btn w-full text-lg">
              Connect to Oira
            </button>
          </.form>

          <div class="border-t border-hair pt-4">
            <p class="text-base italic text-ink-2">
              Have a link? Open it directly on this device.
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
    %{title: "That PIN has expired", message: "Ask the robot owner to make a new pairing PIN."}
  end

  defp entry_error(_state), do: nil
end
