defmodule Oira.Voice.TurnCoordinator do
  @moduledoc """
  Full-duplex voice & conversation turn coordinator backed by the Lean-proved
  `Oira.Voice.TurnMachine`.

  Coordinates:
  - `Oira.Voice.STT` (audio → transcript)
  - `Oira.Brain` (messages → streaming response)
  - `Oira.Voice.TTS` (sentence-chunked streaming speech synthesis)
  - Instant barge-in (`< 200ms` budget; typically `< 5ms`): kills active Brain &
    TTS tasks, stops `AudioPlayer`, increments `turn_id`, drops all stale chunks,
    and broadcasts `{:turn_phase, ...}` + `{:barge_in, ...}` on `"voice:turn"`.
  """

  use GenServer
  require Logger

  alias Oira.Authority
  alias Oira.Brain
  alias Oira.Voice.{AudioPlayer, STT, TTS, TurnMachine}
  alias Phoenix.PubSub

  @pubsub Oira.PubSub
  @turn_topic "voice:turn"

  defstruct phase: :idle,
            turn_id: 0,
            language: "en",
            actor: :kid,
            history: [],
            stt_adapter: nil,
            tts_adapter: nil,
            brain_adapter: nil,
            stt_opts: [],
            tts_opts: [],
            brain_opts: [],
            active_task: nil,
            last_barge_in_us: nil,
            last_reply: nil

  @spec turn_topic() :: String.t()
  def turn_topic, do: @turn_topic

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)

    case name do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc "Inspect current coordinator state (phase, turn_id, history, last_barge_in_us)."
  @spec status(GenServer.server()) :: map()
  def status(server \\ __MODULE__) do
    GenServer.call(server, :status)
  end

  @doc "Update conversation language (`\"en\"` or `\"es\"`)."
  @spec set_language(GenServer.server(), String.t()) :: :ok
  def set_language(server \\ __MODULE__, lang) when lang in ["en", "es"] do
    GenServer.call(server, {:set_language, lang})
  end

  @doc "Submit a user text turn (with optional `:image_base64` from on-demand snapshot)."
  @spec submit_text(GenServer.server(), String.t(), keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def submit_text(server \\ __MODULE__, text, opts \\ []) when is_binary(text) do
    GenServer.call(server, {:submit_text, text, opts})
  end

  @doc "Submit raw PCM16 or WAV audio for STT -> Brain -> streaming TTS."
  @spec submit_audio(GenServer.server(), binary(), keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def submit_audio(server \\ __MODULE__, audio, opts \\ []) when is_binary(audio) do
    GenServer.call(server, {:submit_audio, audio, opts})
  end

  @doc """
  Trigger immediate barge-in (e.g. from VAD `:speech_start` or Kid UI tap).
  Returns `{:ok, %{turn_id: id, latency_us: us, phase: :listening}}`.
  """
  @spec barge_in(GenServer.server()) :: {:ok, map()}
  def barge_in(server \\ __MODULE__) do
    GenServer.call(server, :barge_in)
  end

  @doc "Cancel any active turn and return cleanly to `:idle`."
  @spec cancel(GenServer.server()) :: :ok
  def cancel(server \\ __MODULE__) do
    GenServer.call(server, :cancel)
  end

  # ===========================================================================
  # GenServer Callbacks
  # ===========================================================================

  @impl true
  def init(opts) do
    state = %__MODULE__{
      language: Keyword.get(opts, :language, "en"),
      actor: Keyword.get(opts, :actor, :kid),
      stt_adapter: Keyword.get(opts, :stt_adapter),
      tts_adapter: Keyword.get(opts, :tts_adapter),
      brain_adapter: Keyword.get(opts, :brain_adapter),
      stt_opts: Keyword.get(opts, :stt_opts, []),
      tts_opts: Keyword.get(opts, :tts_opts, []),
      brain_opts: Keyword.get(opts, :brain_opts, [])
    }

    {:ok, state}
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply,
     %{
       phase: state.phase,
       turn_id: state.turn_id,
       language: state.language,
       history_count: length(state.history),
       last_barge_in_us: state.last_barge_in_us,
       last_reply: state.last_reply
     }, state}
  end

  def handle_call({:set_language, lang}, _from, state) do
    {:reply, :ok, %{state | language: lang}}
  end

  def handle_call(:barge_in, _from, state) do
    t0 = System.monotonic_time(:microsecond)
    {next_phase, next_turn_id, actions} = TurnMachine.transition(state.phase, state.turn_id, :barge_in)
    state = execute_actions(actions, %{state | phase: next_phase, turn_id: next_turn_id})
    latency_us = System.monotonic_time(:microsecond) - t0

    emit_telemetry([:oira, :voice, :barge_in], %{latency_us: latency_us}, %{
      turn_id: next_turn_id,
      previous_phase: state.phase
    })

    broadcast({:barge_in, %{turn_id: next_turn_id, latency_us: latency_us}})

    {:reply, {:ok, %{turn_id: next_turn_id, latency_us: latency_us, phase: next_phase}},
     %{state | last_barge_in_us: latency_us}}
  end

  def handle_call(:cancel, _from, state) do
    {next_phase, next_turn_id, actions} = TurnMachine.transition(state.phase, state.turn_id, :cancel)
    state = execute_actions(actions, %{state | phase: next_phase, turn_id: next_turn_id})
    {:reply, :ok, state}
  end

  def handle_call({:submit_text, text, opts}, _from, state) do
    case Authority.authorize(state.actor, :speak, %{surface: :turn_coordinator}) do
      :ok ->
        # Transition through listening -> thinking (interrupting any active turn cleanly)
        {p1, t1, a1} = TurnMachine.transition(state.phase, state.turn_id, :speech_start)
        state = execute_actions(a1, %{state | phase: p1, turn_id: t1})

        {p2, t2, a2} = TurnMachine.transition(state.phase, state.turn_id, :speech_end)
        state = execute_actions(a2, %{state | phase: p2, turn_id: t2})

        user_msg =
          %{
            role: :user,
            content: text,
            image_base64: Keyword.get(opts, :image_base64),
            image_mime: Keyword.get(opts, :image_mime, "image/jpeg")
          }

        history = Enum.take(state.history ++ [user_msg], -16)
        state = %{state | history: history}

        broadcast({:turn_user, %{turn_id: t2, text: text, has_image: is_binary(user_msg.image_base64)}})
        state = spawn_brain_and_tts(state, t2, opts)

        {:reply, {:ok, t2}, state}

      {:error, _} = err ->
        {:reply, err, state}
    end
  end

  def handle_call({:submit_audio, audio, opts}, _from, state) do
    with :ok <- Authority.authorize(state.actor, :listen, %{surface: :turn_coordinator}),
         stt_opts = merge_adapter_opts(state.stt_adapter, state.stt_opts, opts, state.language),
         {:ok, %STT.Transcript{text: text, language: lang}} <- STT.transcribe(audio, stt_opts) do
      lang_to_use = if lang in ["en", "es"], do: lang, else: state.language
      state = %{state | language: lang_to_use}

      {p1, t1, a1} = TurnMachine.transition(state.phase, state.turn_id, :speech_start)
      state = execute_actions(a1, %{state | phase: p1, turn_id: t1})

      {p2, t2, a2} = TurnMachine.transition(state.phase, state.turn_id, :speech_end)
      state = execute_actions(a2, %{state | phase: p2, turn_id: t2})

      user_msg = %{role: :user, content: text}
      history = Enum.take(state.history ++ [user_msg], -16)
      state = %{state | history: history}

      broadcast({:turn_user, %{turn_id: t2, text: text, language: lang_to_use, has_image: false}})
      state = spawn_brain_and_tts(state, t2, Keyword.put(opts, :language, lang_to_use))

      {:reply, {:ok, t2}, state}
    else
      {:error, _} = err -> {:reply, err, state}
    end
  end

  @impl true
  def handle_info({:turn_brain_chunk, chunk_turn_id, delta}, state) do
    if TurnMachine.accept_chunk?(state.turn_id, chunk_turn_id) do
      broadcast({:turn_brain_chunk, %{turn_id: chunk_turn_id, delta: delta}})
    end

    {:noreply, state}
  end

  def handle_info({:turn_reply_ready, chunk_turn_id, %Brain.Response{} = resp}, state) do
    if TurnMachine.accept_chunk?(state.turn_id, chunk_turn_id) do
      {next_phase, next_turn_id, actions} =
        TurnMachine.transition(state.phase, state.turn_id, :reply_ready)

      assistant_msg = %{role: :assistant, content: resp.text}
      history = Enum.take(state.history ++ [assistant_msg], -16)

      state =
        %{state | phase: next_phase, turn_id: next_turn_id, history: history, last_reply: resp}
        |> then(&execute_actions(actions, &1))

      broadcast({:turn_reply, %{turn_id: chunk_turn_id, response: resp}})
      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  def handle_info({:turn_tts_chunk, chunk_turn_id, sentence, audio_result}, state) do
    if TurnMachine.accept_chunk?(state.turn_id, chunk_turn_id) do
      broadcast(
        {:turn_tts_chunk,
         %{turn_id: chunk_turn_id, sentence: sentence, audio: audio_result}}
      )
    end

    {:noreply, state}
  end

  def handle_info({:turn_tts_done, chunk_turn_id}, state) do
    if TurnMachine.accept_chunk?(state.turn_id, chunk_turn_id) do
      {next_phase, next_turn_id, actions} =
        TurnMachine.transition(state.phase, state.turn_id, :tts_done)

      state =
        %{state | phase: next_phase, turn_id: next_turn_id, active_task: nil}
        |> then(&execute_actions(actions, &1))

      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  def handle_info({:turn_error, chunk_turn_id, reason}, state) do
    if TurnMachine.accept_chunk?(state.turn_id, chunk_turn_id) do
      Logger.warning("[TurnCoordinator] Turn #{chunk_turn_id} error: #{inspect(reason)}")
      {next_phase, next_turn_id, actions} = TurnMachine.transition(state.phase, state.turn_id, :error)

      state =
        %{state | phase: next_phase, turn_id: next_turn_id, active_task: nil}
        |> then(&execute_actions(actions, &1))

      broadcast({:turn_error, %{turn_id: chunk_turn_id, reason: reason}})
      {:noreply, state}
    else
      {:noreply, state}
    end
  end

  def handle_info({:DOWN, _ref, :process, pid, _reason}, %{active_task: %Task{pid: pid}} = state) do
    {:noreply, %{state | active_task: nil}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # ===========================================================================
  # Private Helpers
  # ===========================================================================

  defp spawn_brain_and_tts(state, turn_id, opts) do
    parent = self()
    messages = build_messages(state.history, opts)
    brain_opts = merge_adapter_opts(state.brain_adapter, state.brain_opts, opts, state.language)
    tts_opts = merge_adapter_opts(state.tts_adapter, state.tts_opts, opts, state.language)
    speak? = Keyword.get(opts, :speak, true)

    runner = fn ->
      on_chunk = fn delta ->
        send(parent, {:turn_brain_chunk, turn_id, delta})
      end

      case Brain.stream_reply(messages, on_chunk, brain_opts) do
        {:ok, %Brain.Response{} = resp} ->
          send(parent, {:turn_reply_ready, turn_id, resp})

          if speak? and resp.text != "" do
            case TTS.stream(resp.text, tts_opts) do
              {:ok, audio_stream} ->
                Enum.each(audio_stream, fn
                  {:ok, sentence, audio_res} ->
                    send(parent, {:turn_tts_chunk, turn_id, sentence, audio_res})

                  {:error, _sentence, reason} ->
                    Logger.warning("[TurnCoordinator] TTS chunk failed: #{inspect(reason)}")
                end)

              {:error, reason} ->
                Logger.warning("[TurnCoordinator] TTS stream failed: #{inspect(reason)}")
            end
          end

          send(parent, {:turn_tts_done, turn_id})

        {:error, reason} ->
          send(parent, {:turn_error, turn_id, reason})
      end
    end

    task =
      if Process.whereis(Oira.IOTasks) do
        Task.Supervisor.async_nolink(Oira.IOTasks, runner)
      else
        Task.async(runner)
      end

    %{state | active_task: task}
  end

  defp build_messages(history, opts) do
    case Keyword.get(opts, :system_prompt) do
      prompt when is_binary(prompt) and prompt != "" ->
        [%{role: :system, content: prompt} | history]

      _ ->
        history
    end
  end

  defp execute_actions(actions, state) do
    Enum.reduce(actions, state, &execute_action/2)
  end

  defp execute_action(:stop_tts, state) do
    if Process.whereis(AudioPlayer), do: AudioPlayer.stop()

    case Application.get_env(:oira, :backend) do
      :reachy_daemon ->
        if Process.whereis(Oira.IOTasks) do
          :ok
        end

      :hardware ->
        Oira.Sound.stop_all()

      _ ->
        :ok
    end

    state
  end

  defp execute_action(:cancel_brain, %{active_task: %Task{} = task} = state) do
    Task.shutdown(task, :brutal_kill)
    %{state | active_task: nil}
  end

  defp execute_action(:cancel_brain, state), do: state

  defp execute_action(prosody, state)
       when prosody in [
              :prosody_idle,
              :prosody_listening,
              :prosody_thinking,
              :prosody_speaking,
              :prosody_interrupted
            ] do
    broadcast({:turn_phase, %{phase: state.phase, turn_id: state.turn_id, prosody: prosody}})
    state
  end

  defp execute_action(_other, state), do: state

  defp merge_adapter_opts(nil, base_opts, call_opts, lang) do
    base_opts
    |> Keyword.merge(call_opts)
    |> Keyword.put_new(:language, lang)
  end

  defp merge_adapter_opts(adapter, base_opts, call_opts, lang) do
    base_opts
    |> Keyword.merge(call_opts)
    |> Keyword.put_new(:adapter, adapter)
    |> Keyword.put_new(:language, lang)
  end

  defp broadcast(event) do
    if Process.whereis(@pubsub) do
      PubSub.broadcast(@pubsub, @turn_topic, event)
    end
  end

  defp emit_telemetry(event, measurements, metadata) do
    if :ets.whereis(:telemetry_handler_table) != :undefined do
      :telemetry.execute(event, measurements, metadata)
    end
  end
end
