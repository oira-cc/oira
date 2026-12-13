defmodule Oira.Voice.SentenceStreamer do
  @moduledoc """
  Incremental sentence splitter & concurrent BEAM speech pipeline for
  sub-second Time-To-First-Audio (`ttfa_ms`).

  Instead of waiting for an entire multi-sentence LLM reply *and* a monolithic
  multi-sentence TTS synthesis before speaking a single word, `SentenceStreamer`:

  1. Consumes streaming tokens from any `Oira.Brain.stream_reply/3` adapter
     (Hugging Face Inference Providers or custom adapters),
     stripping any `<think>...</think>` blocks on the fly.
  2. Emits sentence #1 at the first natural EN/ES punctuation boundary (`.`, `?`, `!`, `…`).
  3. Runs a linked 2-stage BEAM pipeline (`synthesizer -> speaker`): while
     sentence #N plays through the 5W speaker with WAV-synced `HeadWobbler`,
     sentence #N+1 is already synthesizing in parallel!
  4. Because both workers are linked to the turn task, instant barge-in kills
     the entire pipeline cleanly with zero leaked processes.
  """

  @min_sentence_chars 18
  @abbreviations ~w(dr mr mrs ms sr sra srta prof vs etc e.g i.e st)

  defstruct buffer: "", in_think: false

  @type t :: %__MODULE__{buffer: String.t(), in_think: boolean()}

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Feed a streaming text chunk into the incremental splitter.
  Returns `{ready_sentences, updated_state}`.
  """
  @spec feed(t(), String.t()) :: {[String.t()], t()}
  def feed(%__MODULE__{} = state, chunk) when is_binary(chunk) do
    {visible, in_think} = filter_think(state.buffer <> chunk, state.in_think)
    extract_sentences(visible, in_think, [])
  end

  @doc "Flush any trailing text at the end of a stream."
  @spec flush(t()) :: {[String.t()], t()}
  def flush(%__MODULE__{buffer: buf, in_think: true}) do
    # Discard unclosed <think> tail
    {_kept, _} = filter_think(buf, true)
    {[], %__MODULE__{}}
  end

  def flush(%__MODULE__{buffer: buf}) do
    trimmed = String.trim(buf)
    if trimmed == "", do: {[], %__MODULE__{}}, else: {[trimmed], %__MODULE__{}}
  end

  @doc """
  Execute a full streaming turn with concurrent TTS synthesis + ordered playback.

  ## Required options
  - `:stream_fn` — `(on_chunk :: (String.t() -> any())) -> {:ok, Oira.Brain.Response.t() | map()} | {:error, term()}`
  - `:synth_fn` — `(sentence :: String.t()) -> {:ok, binary()} | {:error, term()}`
  - `:play_fn` — `(sentence :: String.t(), wav :: binary(), index :: non_neg_integer()) -> any()`

  ## Optional options
  - `:sanitize_fn` — `(String.t() -> String.t())` (defaults to `&String.trim/1`)
  - `:on_first_sentence` — `(String.t() -> any())` invoked as soon as sentence #0 is ready
  - `:prepare_fn` — `(String.t() -> any())` run concurrently with `:synth_fn` for each sentence
    (e.g. DirtyCPU Rust ONNX emotion prediction hidden inside TTS network latency) and passed
    as the 4th argument when `:play_fn` has arity 4 (`play_fn.(sentence, wav, idx, meta)`).
  """
  @spec run_pipelined(keyword()) :: {:ok, map()} | {:error, term()}
  def run_pipelined(opts) when is_list(opts) do
    stream_fn = Keyword.fetch!(opts, :stream_fn)
    synth_fn = Keyword.fetch!(opts, :synth_fn)
    play_fn = Keyword.fetch!(opts, :play_fn)
    sanitize_fn = Keyword.get(opts, :sanitize_fn, &String.trim/1)
    on_first_sentence = Keyword.get(opts, :on_first_sentence)
    prepare_fn = Keyword.get(opts, :prepare_fn)

    t0 = System.monotonic_time(:millisecond)
    caller = self()
    ref = make_ref()

    # Stage 2 worker: ordered audio playback + TTFA measurement
    play_pid =
      spawn_link(fn ->
        play_loop(play_fn, t0, nil, 0, caller, ref)
      end)

    # Stage 1 worker: concurrent TTS synthesis (+ optional parallel prepare_fn) feeding play_pid
    synth_pid =
      spawn_link(fn ->
        synth_loop(synth_fn, prepare_fn, play_pid, t0, nil)
      end)

    # Producer: stream LLM tokens -> incremental sentences -> synth_pid
    state_agent = %{
      splitter: new(),
      idx: 0,
      ttft_ms: nil,
      emitted: []
    }

    Process.put({__MODULE__, ref}, state_agent)

    on_chunk = fn chunk ->
      if is_binary(chunk) and chunk != "" do
        acc = Process.get({__MODULE__, ref})
        ttft = acc.ttft_ms || System.monotonic_time(:millisecond) - t0
        {sentences, splitter} = feed(acc.splitter, chunk)

        {idx, emitted} =
          dispatch_sentences(sentences, acc.idx, acc.emitted, sanitize_fn, on_first_sentence, synth_pid)

        Process.put({__MODULE__, ref}, %{
          splitter: splitter,
          idx: idx,
          ttft_ms: ttft,
          emitted: emitted
        })
      end
    end

    result =
      try do
        stream_fn.(on_chunk)
      after
        :ok
      end

    acc = Process.delete({__MODULE__, ref}) || state_agent
    llm_ms = System.monotonic_time(:millisecond) - t0

    case result do
      {:ok, resp} ->
        {tail_sentences, _} = flush(acc.splitter)

        {final_idx, final_emitted} =
          dispatch_sentences(tail_sentences, acc.idx, acc.emitted, sanitize_fn, on_first_sentence, synth_pid)

        # Fallback if a non-streaming adapter returned text without invoking on_chunk
        {final_idx, final_emitted} =
          if final_idx == 0 do
            resp_text = extract_response_text(resp) |> sanitize_fn.()

            if resp_text != "" do
              dispatch_sentences([resp_text], 0, [], sanitize_fn, on_first_sentence, synth_pid)
            else
              {0, []}
            end
          else
            {final_idx, final_emitted}
          end

        send(synth_pid, {:done, ref})

        receive do
          {:pipeline_done, ^ref, play_metrics} ->
            full_text =
              case extract_response_text(resp) do
                "" -> final_emitted |> Enum.reverse() |> Enum.join(" ")
                text -> sanitize_fn.(text)
              end

            {:ok,
             %{
               response: resp,
               spoken_text: full_text,
               sentences_count: final_idx,
               sentences_played: play_metrics.played,
               ttft_ms: acc.ttft_ms || llm_ms,
               ttfa_ms: play_metrics.ttfa_ms,
               first_tts_ms: play_metrics.first_tts_ms,
               llm_ms: llm_ms
             }}
        end

      {:error, reason} ->
        Process.unlink(synth_pid)
        Process.unlink(play_pid)
        Process.exit(synth_pid, :kill)
        Process.exit(play_pid, :kill)
        {:error, reason}
    end
  end

  # ===========================================================================
  # Pipeline Workers
  # ===========================================================================

  defp dispatch_sentences([], idx, emitted, _san, _on_first, _synth_pid), do: {idx, emitted}

  defp dispatch_sentences(sentences, idx, emitted, sanitize_fn, on_first_sentence, synth_pid) do
    Enum.reduce(sentences, {idx, emitted}, fn raw, {i, acc} ->
      clean = sanitize_fn.(raw)

      if clean != "" do
        if i == 0 and is_function(on_first_sentence, 1) do
          try do
            on_first_sentence.(clean)
          rescue
            _ -> :ok
          end
        end

        send(synth_pid, {:sentence, i, clean})
        {i + 1, [clean | acc]}
      else
        {i, acc}
      end
    end)
  end

  defp synth_loop(synth_fn, prepare_fn, play_pid, t0, first_tts_ms) do
    receive do
      {:sentence, idx, text} ->
        ts = System.monotonic_time(:millisecond)

        prep_task =
          if is_function(prepare_fn, 1) do
            Task.async(fn -> safe_prepare(prepare_fn, text) end)
          else
            nil
          end

        synth_res = synth_fn.(text)
        meta = if prep_task, do: safe_await(prep_task), else: nil

        case synth_res do
          {:ok, wav} when is_binary(wav) and byte_size(wav) > 0 ->
            dur = System.monotonic_time(:millisecond) - ts
            send(play_pid, {:audio, idx, text, wav, meta})
            synth_loop(synth_fn, prepare_fn, play_pid, t0, first_tts_ms || dur)

          _other ->
            synth_loop(synth_fn, prepare_fn, play_pid, t0, first_tts_ms)
        end

      {:done, ref} ->
        send(play_pid, {:done, ref, first_tts_ms})
    end
  end

  defp safe_prepare(prepare_fn, text) do
    prepare_fn.(text)
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  defp safe_await(task) do
    Task.await(task, 5_000)
  catch
    :exit, _ -> nil
  end

  defp play_loop(play_fn, t0, ttfa_ms, played, caller, ref) do
    receive do
      {:audio, idx, text, wav, meta} ->
        first_audio = ttfa_ms || System.monotonic_time(:millisecond) - t0

        if is_function(play_fn, 4) do
          play_fn.(text, wav, idx, meta)
        else
          play_fn.(text, wav, idx)
        end

        play_loop(play_fn, t0, first_audio, played + 1, caller, ref)

      {:done, ^ref, first_tts_ms} ->
        send(caller, {:pipeline_done, ref, %{ttfa_ms: ttfa_ms, played: played, first_tts_ms: first_tts_ms}})
    end
  end

  # ===========================================================================
  # Pure Splitting & <think> Filtering
  # ===========================================================================

  defp filter_think(text, false) do
    case String.split(text, "<think>", parts: 2) do
      [before, after_open] ->
        {rest_visible, still_thinking} = filter_think(after_open, true)
        {before <> rest_visible, still_thinking}

      [plain] ->
        {plain, false}
    end
  end

  defp filter_think(text, true) do
    case String.split(text, "</think>", parts: 2) do
      [_thought, after_close] ->
        filter_think(after_close, false)

      [_still_thinking] ->
        {"", true}
    end
  end

  defp extract_sentences(buf, in_think, acc) do
    case find_boundary(buf) do
      {:split, sentence, rest} ->
        extract_sentences(rest, in_think, [sentence | acc])

      :none ->
        {Enum.reverse(acc), %__MODULE__{buffer: buf, in_think: in_think}}
    end
  end

  defp find_boundary(buf) do
    ~r/[?!.…]["”»\)\]]?(?=\s)/u
    |> Regex.scan(buf, return: :index)
    |> Enum.find_value(:none, fn [{start, len}] ->
      split_at = start + len
      candidate = binary_part(buf, 0, split_at) |> String.trim()
      rest = binary_part(buf, split_at, byte_size(buf) - split_at) |> String.trim_leading()

      cond do
        String.length(candidate) < @min_sentence_chars ->
          false

        ends_with_abbreviation_or_decimal?(candidate) ->
          false

        true ->
          {:split, candidate, rest}
      end
    end)
  end

  defp ends_with_abbreviation_or_decimal?(text) do
    cond do
      Regex.match?(~r/\d\.$/u, text) ->
        true

      true ->
        last_word =
          text
          |> String.trim_trailing(".")
          |> String.split(~r/\s+/)
          |> List.last("")
          |> String.downcase()

        String.ends_with?(text, ".") and last_word in @abbreviations
    end
  end

  defp extract_response_text(%{response: %{text: t}}) when is_binary(t), do: t
  defp extract_response_text(%{text: t}) when is_binary(t), do: t
  defp extract_response_text(_), do: ""
end
