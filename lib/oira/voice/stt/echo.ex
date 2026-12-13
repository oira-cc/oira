defmodule Oira.Voice.STT.Echo do
  @moduledoc """
  Deterministic offline `Oira.Voice.STT` adapter for simulator runs and tests.

  Returns `opts[:transcript]` when provided, or decodes UTF-8 text payloads,
  falling back to a friendly bilingual prompt when given silent/binary PCM.
  """

  @behaviour Oira.Voice.STT

  alias Oira.Voice.STT.Transcript

  @impl true
  def capabilities do
    %{
      streaming: false,
      languages: ["en", "es"],
      local: true,
      deterministic: true
    }
  end

  @impl true
  def transcribe(audio, opts \\ []) when is_binary(audio) do
    lang = Keyword.get(opts, :language, "en")

    text =
      cond do
        is_binary(opts[:transcript]) ->
          opts[:transcript]

        String.printable?(audio) and String.trim(audio) != "" and not String.starts_with?(audio, "RIFF") ->
          String.trim(audio)

        lang == "es" ->
          "Hola Oira, ¿qué podemos explorar hoy?"

        true ->
          "Hi Oira, what can we explore today?"
      end

    {:ok,
     %Transcript{
       text: text,
       language: lang,
       confidence: 1.0,
       duration_ms: 1,
       provider: :echo_stt
     }}
  end
end
