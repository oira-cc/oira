defmodule Oira.Voice.AudioPlayer do
  @moduledoc """
  Plays cached audio files via PubSub messages.

  ## Local Organ Architecture

  Subscribes to `voice:play` topic and plays audio from disk.
  Uses the existing `Oira.Sound` module for playback.

  ## PubSub Messages

  - `{:play, cache_key}` - Play audio file from cache
  - `{:play, cache_key, opts}` - Play with options
  - `:stop` - Stop all playing audio

  ## Audio Format

  Cached audio is raw int16 PCM at 24kHz mono.
  Converted to WAV on-the-fly for playback.
  """

  use GenServer
  require Logger

  alias Oira.Voice.Cache
  alias Phoenix.PubSub

  @pubsub Oira.PubSub
  @voice_topic "voice:play"
  @tmp_dir "/tmp/oira_voice"

  defstruct [
    :current_task,
    :playing_key
  ]

  # ==========================================================================
  # Public API
  # ==========================================================================

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Play audio from cache key directly (bypasses PubSub).
  """
  @spec play(String.t(), keyword()) :: :ok | {:error, term()}
  def play(cache_key, opts \\ []) do
    GenServer.call(__MODULE__, {:play, cache_key, opts})
  end

  @doc """
  Stop current playback.
  """
  @spec stop() :: :ok
  def stop do
    GenServer.call(__MODULE__, :stop)
  end

  @doc """
  Check if currently playing.
  """
  @spec playing?() :: boolean()
  def playing? do
    GenServer.call(__MODULE__, :playing?)
  end

  # ==========================================================================
  # GenServer Callbacks
  # ==========================================================================

  @impl true
  def init(_opts) do
    # Ensure tmp dir exists
    File.mkdir_p!(@tmp_dir)

    # Subscribe to voice:play topic
    PubSub.subscribe(@pubsub, @voice_topic)

    state = %__MODULE__{
      current_task: nil,
      playing_key: nil
    }

    {:ok, state}
  end

  @impl true
  def handle_call({:play, cache_key, _opts}, _from, state) do
    state = stop_current(state)

    case do_play(cache_key) do
      {:ok, task} ->
        {:reply, :ok, %{state | current_task: task, playing_key: cache_key}}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_call(:stop, _from, state) do
    state = stop_current(state)
    Oira.Sound.stop_all()
    {:reply, :ok, state}
  end

  @impl true
  def handle_call(:playing?, _from, state) do
    playing = state.current_task != nil
    {:reply, playing, state}
  end

  # PubSub handlers

  @impl true
  def handle_info({:play, cache_key}, state) do
    state = stop_current(state)

    case do_play(cache_key) do
      {:ok, task} ->
        {:noreply, %{state | current_task: task, playing_key: cache_key}}

      {:error, reason} ->
        Logger.warning("[AudioPlayer] Failed to play #{cache_key}: #{inspect(reason)}")
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:play, cache_key, _opts}, state) do
    # Same as above
    state = stop_current(state)

    case do_play(cache_key) do
      {:ok, task} ->
        {:noreply, %{state | current_task: task, playing_key: cache_key}}

      {:error, _reason} ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info(:stop, state) do
    state = stop_current(state)
    Oira.Sound.stop_all()
    {:noreply, state}
  end

  @impl true
  def handle_info({ref, _result}, %{current_task: %Task{ref: ref}} = state) do
    # Task completed
    Process.demonitor(ref, [:flush])
    Logger.debug("[AudioPlayer] Playback finished: #{state.playing_key}")
    PubSub.broadcast(@pubsub, "voice:events", {:voice, :finished, state.playing_key})
    {:noreply, %{state | current_task: nil, playing_key: nil}}
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, _pid, _reason}, state) do
    {:noreply, %{state | current_task: nil, playing_key: nil}}
  end

  @impl true
  def handle_info(_msg, state) do
    {:noreply, state}
  end

  # ==========================================================================
  # Private: Playback
  # ==========================================================================

  defp do_play(cache_key) do
    case Cache.get(cache_key) do
      {:ok, audio_data, meta} ->
        # Write raw PCM to temp file
        raw_path = Path.join(@tmp_dir, "#{cache_key}_raw.pcm")
        out_path = Path.join(@tmp_dir, "#{cache_key}_out.raw")
        sample_rate = meta["sample_rate"] || 24000

        File.write!(raw_path, audio_data)

        # Convert to Reachy Mini Audio format (16kHz stereo)
        # using sox: 24kHz mono -> 16kHz stereo
        task = Task.async(fn ->
          case System.cmd("sox", [
            "-t", "raw", "-r", Integer.to_string(sample_rate), "-e", "signed", "-b", "16", "-c", "1", raw_path,
            "-t", "raw", "-r", "16000", "-c", "2", out_path
          ], stderr_to_stdout: true) do
            {_, 0} ->
              # Play on Reachy Mini Audio device
              System.cmd("aplay", [
                "-D", "hw:0,0",
                "-t", "raw",
                "-f", "S16_LE",
                "-r", "16000",
                "-c", "2",
                out_path
              ], stderr_to_stdout: true)

            {error, code} ->
              Logger.warning("[AudioPlayer] sox failed (#{code}): #{error}")
          end

          # Cleanup
          File.rm(raw_path)
          File.rm(out_path)
        end)

        Logger.debug("[AudioPlayer] Playing: #{cache_key}")
        {:ok, task}

      :miss ->
        Logger.warning("[AudioPlayer] Cache miss for: #{cache_key}")
        {:error, :not_cached}
    end
  end

  defp stop_current(%{current_task: nil} = state), do: state

  defp stop_current(%{current_task: task} = state) when is_struct(task, Task) do
    Task.shutdown(task, :brutal_kill)
    %{state | current_task: nil, playing_key: nil}
  end

  defp stop_current(state), do: state
end
