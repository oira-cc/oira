defmodule OiraWeb.Layouts do
  @moduledoc """
  This module holds layouts and related functionality
  used by your application.
  """
  use OiraWeb, :html

  # Embed all files in layouts/* within this module.
  # The default root.html.heex file contains the HTML
  # skeleton of your application, namely HTML headers
  # and other static content.
  embed_templates "layouts/*"

  @doc """
  Renders your app layout.

  This function is typically invoked from every template,
  and it often contains your application menu, sidebar,
  or similar.

  ## Examples

      <Layouts.app flash={@flash}>
        <h1>Content</h1>
      </Layouts.app>

  """
  attr :flash, :map, required: true, doc: "the map of flash messages"

  attr :current_scope, :map,
    default: nil,
    doc: "the current [scope](https://hexdocs.pm/phoenix/scopes.html)"

  attr :system_metrics, :map,
    default: nil,
    doc: "real-time system metrics from Pi4"

  slot :inner_block, required: true

  def app(assigns) do
    ~H"""
    <header class="px-4 sm:px-6 lg:px-8">
      <div class="flex items-center justify-between border-b border-zinc-100 py-3 text-sm">
        <div class="flex items-center gap-4">
          <a href="/" class="flex items-center gap-2">
            <svg viewBox="0 0 32 32" class="h-8 w-8" aria-hidden="true">
              <circle cx="16" cy="16" r="14" fill="#4F46E5" />
              <path
                d="M12 10c0-1.1.9-2 2-2h4c1.1 0 2 .9 2 2v2h-8v-2zm-2 4h12v8c0 1.1-.9 2-2 2h-8c-1.1 0-2-.9-2-2v-8z"
                fill="white"
              />
            </svg>
            <span class="font-semibold text-zinc-900">Oira</span>
          </a>
        </div>
        <div class="flex items-center gap-4 font-semibold leading-6 text-zinc-900">
          <a href="https://github.com/oira-cc/oira" class="hover:text-zinc-700">
            GitHub
          </a>
          <a
            href="https://hexdocs.pm/oira"
            class="rounded-lg bg-zinc-100 px-2 py-1 hover:bg-zinc-200/80"
          >
            Docs <span aria-hidden="true">&rarr;</span>
          </a>
        </div>
      </div>
    </header>

    <main class="px-4 py-20 sm:px-6 lg:px-8">
      <div class="mx-auto max-w-2xl">
        {render_slot(@inner_block)}
      </div>
    </main>

    <.flash_group flash={@flash} />
    <.system_metrics_bar metrics={@system_metrics} />
    """
  end

  @doc """
  Renders a fullscreen layout without padding or width constraints.

  Perfect for 3D viewers, dashboards, and immersive experiences.

  ## Examples

      <Layouts.fullscreen flash={@flash}>
        <div class="h-screen">Content fills the screen</div>
      </Layouts.fullscreen>

  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :system_metrics, :map, default: nil, doc: "real-time system metrics from Pi4"
  slot :inner_block, required: true

  def fullscreen(assigns) do
    ~H"""
    <div class="h-screen w-screen overflow-hidden">
      {render_slot(@inner_block)}
    </div>
    <.flash_group flash={@flash} />
    <.system_metrics_bar metrics={@system_metrics} />
    """
  end

  @doc """
  Renders the system metrics status bar.
  Shows CPU, RAM, temperature (Pi4), and BEAM memory.
  """
  attr :metrics, :map, default: nil

  def system_metrics_bar(assigns) do
    ~H"""
    <div
      :if={@metrics}
      class="fixed bottom-0 left-0 right-0 z-50 bg-slate-900/95 backdrop-blur border-t border-slate-700/50 px-4 py-1.5"
    >
      <div class="max-w-7xl mx-auto flex items-center justify-between text-xs font-mono text-slate-400">
        <%!-- Left: Platform & Core Metrics --%>
        <div class="flex items-center gap-4">
          <%!-- Platform indicator --%>
          <div class="flex items-center gap-1.5">
            <%= if @metrics[:is_pi4] do %>
              <span class="w-1.5 h-1.5 rounded-full bg-green-500"></span>
              <span>Pi4</span>
            <% else %>
              <span class="w-1.5 h-1.5 rounded-full bg-blue-500"></span>
              <span>Dev</span>
            <% end %>
          </div>

          <%!-- CPU --%>
          <div class="flex items-center gap-1">
            <span class={metric_color(@metrics[:cpu_percent], 50, 80)}>CPU</span>
            <span class="text-white"><%= format_percent(@metrics[:cpu_percent]) %></span>
            <%= if @metrics[:cpu_freq_mhz] && @metrics[:cpu_freq_mhz] > 0 do %>
              <span class="text-slate-600"><%= @metrics[:cpu_freq_mhz] %>MHz</span>
            <% end %>
          </div>

          <%!-- RAM --%>
          <div class="flex items-center gap-1">
            <span class={metric_color(@metrics[:mem_percent], 60, 85)}>RAM</span>
            <span class="text-white"><%= @metrics[:mem_used_mb] || 0 %>/<%= @metrics[:mem_total_mb] || 0 %>MB</span>
          </div>

          <%!-- Temperature (Pi4 only) --%>
          <%= if @metrics[:is_pi4] && @metrics[:temperature_c] && @metrics[:temperature_c] > 0 do %>
            <div class="flex items-center gap-1">
              <span class={metric_color(@metrics[:temperature_c], 60, 75)}>TEMP</span>
              <span class="text-white"><%= @metrics[:temperature_c] %>C</span>
              <%= if @metrics[:throttling] do %>
                <span class="text-red-400 animate-pulse text-[10px]">THROTTLE</span>
              <% end %>
            </div>
          <% end %>
        </div>

        <%!-- Right: Load & BEAM --%>
        <div class="flex items-center gap-4">
          <div class="flex items-center gap-1">
            <span>Load</span>
            <span class="text-white"><%= @metrics[:load_1m] || 0 %></span>
          </div>

          <div class="flex items-center gap-1">
            <span>BEAM</span>
            <span class="text-white"><%= @metrics[:beam_total_mb] || 0 %>MB</span>
          </div>
        </div>
      </div>
    </div>
    """
  end

  defp format_percent(nil), do: "0%"
  defp format_percent(val) when is_float(val), do: "#{Float.round(val, 1)}%"
  defp format_percent(val), do: "#{val}%"

  defp metric_color(nil, _, _), do: "text-slate-400"
  defp metric_color(val, warn, _crit) when val < warn, do: "text-green-400"
  defp metric_color(val, _warn, crit) when val < crit, do: "text-yellow-400"
  defp metric_color(_, _, _), do: "text-red-400"

  @doc """
  Shows the flash group with standard titles and content.

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :id, :string, default: "flash-group", doc: "the optional id of flash container"

  def flash_group(assigns) do
    ~H"""
    <div id={@id} aria-live="polite">
      <.flash kind={:info} flash={@flash} />
      <.flash kind={:error} flash={@flash} />

      <.flash
        id="client-error"
        kind={:error}
        title={gettext("We can't find the internet")}
        phx-disconnected={show(".phx-client-error #client-error") |> JS.remove_attribute("hidden")}
        phx-connected={hide("#client-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>

      <.flash
        id="server-error"
        kind={:error}
        title={gettext("Something went wrong!")}
        phx-disconnected={show(".phx-server-error #server-error") |> JS.remove_attribute("hidden")}
        phx-connected={hide("#server-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>
    </div>
    """
  end

  @doc """
  Provides dark vs light theme toggle based on themes defined in app.css.

  See <head> in root.html.heex which applies the theme before page load.
  """
  def theme_toggle(assigns) do
    ~H"""
    <div class="flex items-center gap-1 rounded-full bg-zinc-100 p-1">
      <button
        class="flex p-2 cursor-pointer rounded-full hover:bg-zinc-200"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="system"
        title="System theme"
      >
        <.icon name="hero-computer-desktop-micro" class="size-4" />
      </button>

      <button
        class="flex p-2 cursor-pointer rounded-full hover:bg-zinc-200"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="light"
        title="Light theme"
      >
        <.icon name="hero-sun-micro" class="size-4" />
      </button>

      <button
        class="flex p-2 cursor-pointer rounded-full hover:bg-zinc-200"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="dark"
        title="Dark theme"
      >
        <.icon name="hero-moon-micro" class="size-4" />
      </button>
    </div>
    """
  end
end
