defmodule OiraWeb.SleepControl do
  use Phoenix.Component
  alias Oira.Sleep

  def request(socket, command, lang) do
    result =
      case {socket.assigns[:access_grant], command} do
        {%{role: :admin}, "sleep"} -> Sleep.sleep(lang)
        {%{role: :admin}, "wake"} -> Sleep.wake()
        _ -> {:error, :forbidden}
      end

    notice =
      case result do
        :ok -> nil
        {:error, :forbidden} -> label(:admin, lang)
        {:error, :not_ready} -> label(:arm, lang)
        {:error, _} -> label(:failed, lang)
      end

    {:noreply, assign(socket, :notice, notice)}
  end

  def update(socket, :failed), do: assign(socket, :notice, label(:failed, socket.assigns.locale))
  def update(socket, :greeting), do: socket
  def update(socket, phase), do: assign(socket, :sleep_phase, phase)

  attr :phase, :atom, required: true
  attr :locale, :string, required: true
  attr :admin, :boolean, required: true
  attr :id, :string, required: true

  def button(assigns) do
    ~H"""
    <span role="status" aria-live="polite" class="sleep-control">
      <button
        :if={@admin}
        id={@id}
        type="button"
        phx-click="rest"
        phx-value-command={if @phase == :sleeping, do: "wake", else: "sleep"}
        disabled={@phase not in [:awake, :sleeping]}
      >
        {label(@phase, @locale)}
      </button>
      <span :if={@phase == :sleeping}>{label(:touch, @locale)}</span>
    </span>
    """
  end

  defp label(key, locale) do
    {en, es} =
      Map.fetch!(
        %{
          awake: {"Sleep", "Dormir"},
          falling_asleep: {"Settling…", "A dormir…"},
          sleeping: {"Wake", "Despertar"},
          waking: {"Waking…", "Despertando…"},
          unavailable: {"Offline", "Sin conexión"},
          touch: {"Touch an antenna to wake me", "Toca una antena para despertarme"},
          admin: {"Ask a parent to use this control.", "Pide ayuda a un adulto."},
          arm:
            {"Arm Oira in Studio before sleep.", "Activa los motores en Studio antes de dormir."},
          failed:
            {"Check the motors in Studio before retrying.",
             "Revisa los motores en Studio antes de volver a intentarlo."}
        },
        key
      )

    if locale == "es", do: es, else: en
  end
end
