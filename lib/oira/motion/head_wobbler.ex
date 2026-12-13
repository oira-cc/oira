defmodule Oira.Motion.HeadWobbler do
  @moduledoc """
  Audio-envelope speech-reactive head & antenna wobbler.

  Computes the real syllable energy envelope directly from synthesized WAV PCM16
  bytes (e.g., Qwen3-TTS or Kokoro output) and streams smooth additive
  `FullBodyPose` offsets to `Oira.Motion.Manager.set_offset(:speech, pose)` so
  Reachy Mini's head nods and antennas bounce in natural rhythm with its own voice.
  """

  alias Oira.Motion.{FullBodyPose, Manager}

  @frame_ms 40

  @doc """
  Extract a normalized `[0.0..1.0]` RMS speech envelope from a 16-bit PCM WAV binary.
  Returns a list of `{time_ms, energy}` tuples sampled every `frame_ms` (default 40 ms).
  """
  @spec envelope_from_wav(binary(), pos_integer()) :: [{non_neg_integer(), float()}]
  def envelope_from_wav(wav_bytes, frame_ms \\ @frame_ms) when is_binary(wav_bytes) do
    case parse_wav(wav_bytes) do
      {:ok, sample_rate, channels, pcm} ->
        samples_per_frame = max(div(sample_rate * frame_ms, 1000) * channels, 1)
        bytes_per_frame = samples_per_frame * 2

        pcm
        |> chunk_pcm(bytes_per_frame, [])
        |> Enum.with_index()
        |> Enum.map(fn {chunk, idx} ->
          rms = pcm16_rms(chunk)
          # Soft-compress speech loudness (~500..9000 RMS -> 0.0..1.0)
          energy = max(rms - 350.0, 0.0) / 6_500.0
          {idx * frame_ms, min(energy, 1.0)}
        end)

      :error ->
        []
    end
  end

  @doc "Compute an additive `FullBodyPose` speech wobble offset for `(time_ms, energy)`."
  @spec wobble_pose(non_neg_integer(), float()) :: FullBodyPose.t()
  def wobble_pose(time_ms, energy) when is_number(time_ms) and is_number(energy) do
    t = time_ms / 1000.0
    amp = max(min(energy, 1.0), 0.0)

    %FullBodyPose{
      head_z: 0.004 * amp * :math.sin(t * 9.0),
      head_pitch: -0.02 * amp + 0.075 * amp * :math.sin(t * 7.5),
      head_roll: 0.055 * amp * :math.sin(t * 4.2),
      head_yaw: 0.065 * amp * :math.cos(t * 3.1),
      antenna_right: 0.14 * amp * :math.sin(t * 8.0),
      antenna_left: -0.14 * amp * :math.sin(t * 8.0)
    }
  end

  @doc """
  Start streaming audio-envelope speech offsets to `Oira.Motion.Manager` in a
  linked/killable process synchronized to `wav_bytes`. Returns the wobbler PID.
  """
  @spec start_for_wav(binary(), keyword()) :: pid()
  def start_for_wav(wav_bytes, opts \\ []) when is_binary(wav_bytes) do
    manager = Keyword.get(opts, :manager, Manager)
    envelope = envelope_from_wav(wav_bytes, @frame_ms)

    spawn(fn ->
      try do
        Enum.each(envelope, fn {time_ms, energy} ->
          if manager_alive?(manager) do
            Manager.set_offset(:speech, wobble_pose(time_ms, energy), manager)
          end

          Process.sleep(@frame_ms)
        end)
      after
        if manager_alive?(manager) do
          Manager.clear_offset(:speech, manager)
        end
      end
    end)
  end

  @doc "Stop an active wobbler process immediately and clear `:speech` offset."
  @spec stop(pid() | nil, GenServer.server()) :: :ok
  def stop(pid, manager \\ Manager) do
    if is_pid(pid) and Process.alive?(pid), do: Process.exit(pid, :normal)
    if manager_alive?(manager), do: Manager.clear_offset(:speech, manager)
    :ok
  end

  defp manager_alive?(pid) when is_pid(pid), do: Process.alive?(pid)
  defp manager_alive?(name), do: Process.whereis(name) != nil

  # ===========================================================================
  # Minimal RIFF WAV Parser
  # ===========================================================================

  defp parse_wav(<<"RIFF", _size::little-32, "WAVE", rest::binary>>) do
    parse_chunks(rest, 24_000, 1)
  end

  defp parse_wav(_), do: :error

  defp parse_chunks(<<"fmt ", size::little-32, chunk::binary-size(size), rest::binary>>, sr, ch) do
    {new_sr, new_ch} =
      case chunk do
        <<_fmt::little-16, channels::little-16, sample_rate::little-32, _::binary>>
        when sample_rate > 0 and channels > 0 ->
          {sample_rate, channels}

        _ ->
          {sr, ch}
      end

    parse_chunks(rest, new_sr, new_ch)
  end

  defp parse_chunks(<<"data", size::little-32, pcm::binary>>, sr, ch) do
    actual = min(size, byte_size(pcm))
    {:ok, sr, ch, binary_part(pcm, 0, actual)}
  end

  defp parse_chunks(<<_id::binary-size(4), size::little-32, rest::binary>>, sr, ch)
       when byte_size(rest) >= size do
    skip = size + rem(size, 2)

    if byte_size(rest) >= skip do
      <<_::binary-size(^skip), next::binary>> = rest
      parse_chunks(next, sr, ch)
    else
      :error
    end
  end

  defp parse_chunks(_, _, _), do: :error

  defp chunk_pcm(bin, frame_bytes, acc) when byte_size(bin) >= frame_bytes do
    <<frame::binary-size(^frame_bytes), rest::binary>> = bin
    chunk_pcm(rest, frame_bytes, [frame | acc])
  end

  defp chunk_pcm(_, _, acc), do: Enum.reverse(acc)

  defp pcm16_rms(<<>>), do: 0.0

  defp pcm16_rms(bin) do
    {sum_sq, count} = sum_squares(bin, 0, 0)
    if count > 0, do: :math.sqrt(sum_sq / count), else: 0.0
  end

  defp sum_squares(<<sample::little-signed-16, rest::binary>>, sum, n) do
    sum_squares(rest, sum + sample * sample, n + 1)
  end

  defp sum_squares(_, sum, n), do: {sum, n}
end
