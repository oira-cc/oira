defmodule Oira.Voice.RealtimeProtocol do
  @moduledoc """
  Pure-functional OpenAI Realtime GA & Hugging Face / Pollen Speech-to-Speech
  WebSocket protocol encoder and decoder.

  Zero I/O and zero process dependencies — directly compatible with:
  - **OpenAI Realtime API GA** (`wss://api.openai.com/v1/realtime?model=gpt-realtime`, 24 kHz PCM16)
  - **Hugging Face / Pollen Speech-to-Speech Realtime servers** (native 16 kHz PCM `rate: null`,
    Qwen3-TTS voices, `speech_to_speech.turn_latency` metadata)
  - **Local OpenAI-Realtime-compatible servers** (`ws://host:8765/v1/realtime`, Mac Companion, etc.)
  """

  alias Oira.Tools.BeamIntrospect

  @default_instructions_en """
  You are Oira, a warm, curious, expressive Reachy Mini desktop robot running natively on Elixir/OTP (BEAM) and Rust.
  Reply naturally and concisely in 1-3 short spoken sentences.
  Never speak stage directions, asterisks, brackets, or action narration (*smiles*, [waves]); your physical robot body expresses your emotions automatically.
  If the human asks you to look at something or asks what you see, call the `look_at_camera` tool.
  If the human asks about your internal Elixir/OTP processes, supervision tree, actor model, schedulers, mailboxes, memory, active models, or what emotions your ONNX model can run, call `inspect_beam_runtime` and answer with real measured data.
  If the human asks you to demonstrate or go through specific emotions or dances, call `play_emotion` with 1 to 5 allowlisted move names so your body performs them smoothly in sequence while you describe them.
  """

  @default_instructions_es """
  Eres Oira, un robot compañero Reachy Mini cálido, curioso y expresivo que corre de forma nativa en Elixir/OTP (BEAM) y Rust.
  Responde de forma natural y breve en 1 a 3 frases cortas habladas.
  Nunca digas acotaciones, asteriscos ni narración de acciones (*sonríe*, [saluda]); tu cuerpo físico expresa tus emociones automáticamente.
  Si el humano te pide mirar algo o pregunta qué ves, llama a la herramienta `look_at_camera`.
  Si el humano pregunta por tus procesos Elixir/OTP internos, árbol de supervisión, modelo de actores, modelos activos o qué emociones puede ejecutar tu modelo ONNX, llama a `inspect_beam_runtime` y responde con los datos reales medidos.
  Si el humano te pide mostrar o recorrer emociones o bailes, llama a `play_emotion` con entre 1 y 5 nombres permitidos para ejecutarlos suavemente en secuencia mientras los comentas.
  """

  @doc """
  Build the `session.update` client event configuring audio format, server VAD,
  voice, instructions, and robot/MCP tools.
  """
  @spec encode_session_update(keyword()) :: String.t()
  def encode_session_update(opts \\ []) do
    lang = Keyword.get(opts, :language, "en")
    voice = Keyword.get(opts, :voice, "marin")
    sample_rate = Keyword.get(opts, :sample_rate, 24_000)
    native_rate? = Keyword.get(opts, :native_rate, false)
    mode = Keyword.get(opts, :mode, :openai_realtime)
    transcription_model = Keyword.get(opts, :transcription_model, "gpt-4o-mini-transcribe")
    instructions = Keyword.get(opts, :instructions) || default_instructions(lang)
    mcp_tools = Keyword.get(opts, :mcp_tools, [])

    pcm_format =
      if native_rate? do
        %{"type" => "audio/pcm", "rate" => nil}
      else
        %{"type" => "audio/pcm", "rate" => sample_rate}
      end

    transcription =
      %{"model" => transcription_model}
      |> then(fn m ->
        if lang in ["en", "es", "fr", "de", "it", "pt", "ja", "ko", "zh"] do
          Map.put(m, "language", lang)
        else
          m
        end
      end)

    tools = [
      camera_tool_spec(),
      BeamIntrospect.realtime_tool_spec(),
      BeamIntrospect.play_emotion_realtime_tool_spec()
      | format_mcp_tools(mcp_tools)
    ]

    turn_detection =
      if mode == :openai_realtime do
        %{
          "type" => "server_vad",
          "threshold" => 0.45,
          "prefix_padding_ms" => 300,
          "silence_duration_ms" => 500,
          "interrupt_response" => true
        }
      else
        %{
          "type" => "server_vad",
          "interrupt_response" => true
        }
      end

    input_audio =
      %{
        "format" => pcm_format,
        "transcription" => transcription,
        "turn_detection" => turn_detection
      }
      |> then(fn m ->
        if mode == :openai_realtime do
          Map.put(m, "noise_reduction", %{"type" => "far_field"})
        else
          m
        end
      end)

    Jason.encode!(%{
      "type" => "session.update",
      "session" => %{
        "type" => "realtime",
        "instructions" => String.trim(instructions),
        "audio" => %{
          "input" => input_audio,
          "output" => %{
            "format" => pcm_format,
            "voice" => voice
          }
        },
        "tools" => tools,
        "tool_choice" => "auto"
      }
    })
  end

  @doc "Encode a raw PCM16 binary audio chunk as `input_audio_buffer.append`."
  @spec encode_audio_append(binary()) :: String.t()
  def encode_audio_append(pcm) when is_binary(pcm) do
    Jason.encode!(%{
      "type" => "input_audio_buffer.append",
      "audio" => Base.encode64(pcm)
    })
  end

  @doc "Encode a user text message + trigger a spoken response."
  @spec encode_text_turn(String.t()) :: [String.t()]
  def encode_text_turn(text) when is_binary(text) do
    [
      Jason.encode!(%{
        "type" => "conversation.item.create",
        "item" => %{
          "type" => "message",
          "role" => "user",
          "content" => [%{"type" => "input_text", "text" => text}]
        }
      }),
      Jason.encode!(%{"type" => "response.create"})
    ]
  end

  @doc "Encode a user image + prompt (for Look & Describe over Realtime WebSocket)."
  @spec encode_image_turn(String.t(), String.t(), String.t()) :: [String.t()]
  def encode_image_turn(prompt, image_base64, mime \\ "image/jpeg") do
    data_uri = "data:#{mime};base64,#{image_base64}"

    [
      Jason.encode!(%{
        "type" => "conversation.item.create",
        "item" => %{
          "type" => "message",
          "role" => "user",
          "content" => [
            %{"type" => "input_text", "text" => prompt},
            %{"type" => "input_image", "image_url" => data_uri}
          ]
        }
      }),
      Jason.encode!(%{"type" => "response.create"})
    ]
  end

  @doc "Encode a tool call result (and optional camera image follow-up) + `response.create`."
  @spec encode_tool_output(String.t(), String.t(), keyword()) :: [String.t()]
  def encode_tool_output(call_id, output_json, opts \\ [])
      when is_binary(call_id) and is_binary(output_json) do
    base = [
      Jason.encode!(%{
        "type" => "conversation.item.create",
        "item" => %{
          "type" => "function_call_output",
          "call_id" => call_id,
          "output" => output_json
        }
      })
    ]

    with_image =
      case Keyword.get(opts, :image_base64) do
        b64 when is_binary(b64) and b64 != "" ->
          mime = Keyword.get(opts, :image_mime, "image/jpeg")

          base ++
            [
              Jason.encode!(%{
                "type" => "conversation.item.create",
                "item" => %{
                  "type" => "message",
                  "role" => "user",
                  "content" => [
                    %{"type" => "input_image", "image_url" => "data:#{mime};base64,#{b64}"}
                  ]
                }
              })
            ]

        _ ->
          base
      end

    with_image ++ [Jason.encode!(%{"type" => "response.create"})]
  end

  @doc "Cancel any active in-flight response (for barge-in)."
  @spec encode_response_cancel() :: String.t()
  def encode_response_cancel do
    Jason.encode!(%{"type" => "response.cancel"})
  end

  @doc """
  Decode an incoming JSON server event into a normalized Elixir tuple.

  Supports BOTH OpenAI Realtime GA (`response.output_audio.delta`) and legacy beta
  (`response.audio.delta`) event names, as well as Hugging Face's
  `speech_to_speech.turn_latency` server metadata inside `response.done`.
  """
  @spec decode_event(binary()) :: tuple() | atom()
  def decode_event(json) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, %{"type" => type} = ev} -> normalize_event(type, ev)
      {:ok, _other} -> :ignore
      {:error, _} -> :ignore
    end
  end

  @doc """
  Parse a websocket URL (`ws://`, `wss://`, `http://`, or `https://`) into
  Mint connection parameters (`{scheme, host, port, path}`).
  """
  @spec parse_ws_target(String.t()) :: {:ok, map()} | {:error, :invalid_url}
  def parse_ws_target(url) when is_binary(url) do
    case URI.parse(String.trim(url)) do
      %URI{scheme: scheme, host: host, port: port, path: path, query: query}
      when scheme in ["ws", "wss", "http", "https"] and is_binary(host) and host != "" ->
        http_scheme = if scheme in ["wss", "https"], do: :https, else: :http
        ws_scheme = if scheme in ["wss", "https"], do: :wss, else: :ws
        resolved_port = port || if(http_scheme == :https, do: 443, else: 80)
        base_path = if is_binary(path) and path != "", do: path, else: "/v1/realtime"
        full_path = if is_binary(query) and query != "", do: "#{base_path}?#{query}", else: base_path

        {:ok,
         %{
           http_scheme: http_scheme,
           ws_scheme: ws_scheme,
           host: host,
           port: resolved_port,
           path: full_path
         }}

      _ ->
        {:error, :invalid_url}
    end
  end

  def parse_ws_target(_), do: {:error, :invalid_url}

  # ===========================================================================
  # Normalization & Tool Formatting
  # ===========================================================================

  defp normalize_event("session.created", _ev), do: :session_created
  defp normalize_event("session.updated", _ev), do: :session_updated
  defp normalize_event("input_audio_buffer.speech_started", _ev), do: :speech_started
  defp normalize_event("input_audio_buffer.speech_stopped", _ev), do: :speech_stopped
  defp normalize_event("response.created", _ev), do: :response_created

  defp normalize_event(type, %{"delta" => b64})
       when type in ["response.output_audio.delta", "response.audio.delta"] and is_binary(b64) do
    case Base.decode64(b64) do
      {:ok, pcm} when byte_size(pcm) > 0 -> {:audio_delta, pcm}
      _ -> :ignore
    end
  end

  defp normalize_event(type, _ev) when type in ["response.output_audio.done", "response.audio.done"],
    do: :audio_done

  defp normalize_event(type, %{"delta" => delta})
       when type in ["response.output_audio_transcript.delta", "response.audio_transcript.delta", "response.output_text.delta"] and
              is_binary(delta) do
    {:assistant_transcript_delta, delta}
  end

  defp normalize_event(type, %{"transcript" => text})
       when type in ["response.output_audio_transcript.done", "response.audio_transcript.done"] and
              is_binary(text) do
    {:assistant_transcript_done, String.trim(text)}
  end

  defp normalize_event("response.output_text.done", %{"text" => text}) when is_binary(text) do
    {:assistant_transcript_done, String.trim(text)}
  end

  defp normalize_event("conversation.item.input_audio_transcription.completed", %{"transcript" => text})
       when is_binary(text) do
    trimmed = String.trim(text)
    if trimmed == "", do: :ignore, else: {:user_transcript, trimmed}
  end

  defp normalize_event("response.function_call_arguments.done", %{
         "call_id" => call_id,
         "name" => name,
         "arguments" => args
       })
       when is_binary(call_id) and is_binary(name) do
    {:function_call, call_id, name, to_string(args || "{}")}
  end

  defp normalize_event("response.done", ev) do
    resp = Map.get(ev, "response", %{}) || %{}
    meta = Map.get(resp, "metadata", %{}) || %{}
    s2s_latency = Map.get(meta, "speech_to_speech.turn_latency")
    {:response_done, %{status: Map.get(resp, "status", "completed"), turn_latency: s2s_latency}}
  end

  defp normalize_event("error", %{"error" => err}) when is_map(err) do
    {:error, Map.get(err, "code", "unknown"), Map.get(err, "message", "Realtime error")}
  end

  defp normalize_event(_type, _ev), do: :ignore

  defp default_instructions("es"), do: @default_instructions_es
  defp default_instructions(_), do: @default_instructions_en

  defp camera_tool_spec do
    %{
      "type" => "function",
      "name" => "look_at_camera",
      "description" =>
        "Capture a live photo through Reachy Mini's eyes when the user asks you to look at something or asks what you see.",
      "parameters" => %{
        "type" => "object",
        "properties" => %{
          "question" => %{
            "type" => "string",
            "description" => "What to look for in the image."
          }
        },
        "required" => []
      }
    }
  end

  defp format_mcp_tools(tools) when is_list(tools) do
    Enum.flat_map(tools, fn
      %{name: name, description: desc, parameters: params} when is_binary(name) ->
        [
          %{
            "type" => "function",
            "name" => name,
            "description" => to_string(desc || ""),
            "parameters" => params || %{"type" => "object", "properties" => %{}}
          }
        ]

      %{"function" => %{"name" => name} = f} when is_binary(name) ->
        [
          %{
            "type" => "function",
            "name" => name,
            "description" => to_string(f["description"] || ""),
            "parameters" => f["parameters"] || %{"type" => "object", "properties" => %{}}
          }
        ]

      _ ->
        []
    end)
  end

  defp format_mcp_tools(_), do: []
end
