defmodule OiraWeb.AccessLive do
  @moduledoc """
  Minimal public PIN entry surface. The management UI is provided separately.
  """

  use OiraWeb, :live_view

  alias OiraWeb.AccessAuth

  @impl true
  def mount(params, session, socket) do
    return_to =
      params["return_to"] || Map.get(session, "access_return_to", "/")

    {:ok,
     socket
     |> assign(:page_title, "Access Oira")
     |> assign(:return_to, AccessAuth.safe_return_to(return_to))
     |> assign(:entry_error, entry_error(params["error"]))
     |> assign(:form, to_form(%{"pin" => ""}, as: :access))}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <section class="mx-auto max-w-md overflow-hidden rounded-[2rem] border border-cyan-400/20 bg-gradient-to-b from-slate-800 to-slate-900 p-7 text-center shadow-2xl shadow-cyan-950/40 sm:p-9">
        <div
          class="mx-auto grid size-20 place-items-center rounded-3xl bg-cyan-400/10 text-5xl ring-1 ring-cyan-300/20"
          aria-hidden="true"
        >
          🤖
        </div>
        <p class="mt-6 text-xs font-semibold uppercase tracking-[0.25em] text-cyan-300">
          Oira is ready
        </p>
        <h1 class="mt-2 text-3xl font-bold tracking-tight text-white">Let’s connect</h1>
        <p class="mt-3 text-sm leading-6 text-slate-300">
          Ask the robot owner for the six-digit pairing PIN, then type it below.
        </p>

        <div
          :if={@entry_error}
          id="pin-error"
          class="mt-6 rounded-2xl border border-rose-400/30 bg-rose-400/10 px-4 py-3 text-left"
          role="alert"
        >
          <p class="font-semibold text-rose-200">{@entry_error.title}</p>
          <p class="mt-1 text-sm text-rose-100/80">{@entry_error.message}</p>
        </div>

        <.form
          for={@form}
          action={~p"/access/pin"}
          method="post"
          class="mt-8 space-y-5 [&_label]:text-slate-200"
        >
          <.input
            field={@form[:pin]}
            type="text"
            inputmode="numeric"
            autocomplete="one-time-code"
            maxlength="6"
            pattern="[0-9]{6}"
            label="Pairing PIN"
            aria-describedby="pin-help"
            phx-mounted={JS.focus()}
            class="mt-3 w-full rounded-2xl border-2 border-slate-600 bg-slate-950/80 px-4 py-5 text-center font-mono text-4xl font-bold tracking-[0.35em] text-white caret-cyan-300 shadow-inner outline-none transition placeholder:text-slate-700 focus:border-cyan-400 focus:ring-4 focus:ring-cyan-400/15"
            required
          />
          <p id="pin-help" class="text-xs leading-5 text-slate-400">
            Six numbers only. Spaces are not needed.
          </p>
          <input type="hidden" name="access[return_to]" value={@return_to} />
          <button class="inline-flex w-full items-center justify-center gap-2 rounded-2xl bg-cyan-400 px-5 py-4 text-lg font-bold text-slate-950 shadow-lg shadow-cyan-950/40 transition hover:bg-cyan-300 focus:outline-none focus:ring-4 focus:ring-cyan-200/30">
            Connect to Oira <.icon name="hero-arrow-right" class="size-5" />
          </button>
        </.form>

        <div class="mt-7 border-t border-slate-700 pt-5">
          <p class="text-sm text-slate-400">
            Have a link?
            <span class="font-medium text-slate-200">Open it directly on this device.</span>
          </p>
        </div>
      </section>
    </Layouts.app>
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
