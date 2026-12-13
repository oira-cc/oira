defmodule Oira.Voice.AudioFormat do
  @moduledoc """
  Pure functions for audio format conversion.

  No side effects. Same input always gives same output.

  ## José Valim Pattern: Pure Functions in Modules

  This module contains only pure functions. No GenServer,
  no state, no side effects. All audio processing logic
  lives here, making it trivially testable.

  ## Audio Format

  Internal format is s16le (signed 16-bit little-endian) mono.
  Sample rates: 16kHz (capture) or 24kHz (TTS playback).
  """

  @doc """
  Detect silence (Voice Activity Detection).

  Returns true if the RMS amplitude is below threshold.

  ## Options

  - `:threshold` - RMS threshold (default: 500)

  ## Examples

      iex> silence = :binary.copy(<<0, 0>>, 100)  # 100 zero samples
      iex> AudioFormat.silence?(silence)
      true

      iex> loud = :binary.copy(<<255, 127>>, 100)  # ~32767 samples
      iex> AudioFormat.silence?(loud)
      false
  """
  @spec silence?(binary(), keyword()) :: boolean()
  def silence?(pcm_data, opts \\ []) do
    threshold = Keyword.get(opts, :threshold, 500)
    rms(pcm_data) < threshold
  end

  @doc """
  Calculate RMS (Root Mean Square) amplitude.

  RMS is the standard measure of audio loudness.
  For silence, returns 0.0.

  ## Examples

      iex> AudioFormat.rms(<<>>)
      0.0
  """
  @spec rms(binary()) :: float()
  def rms(<<>>), do: 0.0

  def rms(pcm_data) do
    samples = for <<sample::16-signed-little <- pcm_data>>, do: sample
    count = length(samples)

    if count == 0 do
      0.0
    else
      sum_squares = Enum.reduce(samples, 0, fn s, acc -> acc + s * s end)
      :math.sqrt(sum_squares / count)
    end
  end

  @doc """
  Calculate peak amplitude (maximum absolute value).
  """
  @spec peak(binary()) :: non_neg_integer()
  def peak(<<>>), do: 0

  def peak(pcm_data) do
    pcm_data
    |> samples_from_binary()
    |> Enum.map(&abs/1)
    |> Enum.max(fn -> 0 end)
  end

  @doc """
  Resample PCM data using linear interpolation.

  Pure function - no external dependencies.
  Non-empty input with at least one complete sample always yields at least one sample.

  ## Examples

      # No-op when rates match
      iex> data = <<1, 0, 2, 0>>
      iex> AudioFormat.resample(data, 16000, 16000)
      <<1, 0, 2, 0>>
  """
  @spec resample(binary(), from_rate :: pos_integer(), to_rate :: pos_integer()) :: binary()
  def resample(pcm_data, from_rate, from_rate), do: pcm_data

  def resample(pcm_data, from_rate, to_rate) do
    samples = samples_from_binary(pcm_data)
    count = length(samples)

    if count == 0 do
      <<>>
    else
      ratio = from_rate / to_rate
      new_count = max(trunc(count / ratio), 1)

      resampled =
        0..(new_count - 1)
        |> Enum.map(fn i ->
          pos = i * ratio
          idx = trunc(pos)
          frac = pos - idx

          s1 = Enum.at(samples, idx, 0)
          s2 = Enum.at(samples, min(idx + 1, count - 1), s1)

          trunc(s1 + frac * (s2 - s1))
        end)

      samples_to_binary(resampled)
    end
  end

  @doc """
  Convert mono to stereo by duplicating samples.
  """
  @spec mono_to_stereo(binary()) :: binary()
  def mono_to_stereo(pcm_data) do
    for <<sample::16-signed-little <- pcm_data>>, into: <<>> do
      <<sample::16-signed-little, sample::16-signed-little>>
    end
  end

  @doc """
  Convert stereo to mono by averaging channels.
  """
  @spec stereo_to_mono(binary()) :: binary()
  def stereo_to_mono(pcm_data) do
    stereo_to_mono(pcm_data, <<>>)
  end

  defp stereo_to_mono(<<>>, acc), do: acc

  defp stereo_to_mono(<<left::16-signed-little, right::16-signed-little, rest::binary>>, acc) do
    mono = div(left + right, 2)
    stereo_to_mono(rest, acc <> <<mono::16-signed-little>>)
  end

  defp stereo_to_mono(_incomplete, acc), do: acc

  @doc """
  Normalize audio to target peak amplitude.

  ## Options

  - `:target_peak` - Target peak value (default: 30000)
  """
  @spec normalize(binary(), keyword()) :: binary()
  def normalize(pcm_data, opts \\ [])
  def normalize(<<>>, _opts), do: <<>>

  def normalize(pcm_data, opts) do
    target_peak = Keyword.get(opts, :target_peak, 30_000)
    current_peak = peak(pcm_data)

    if current_peak == 0 do
      pcm_data
    else
      scale = target_peak / current_peak

      pcm_data
      |> samples_from_binary()
      |> Enum.map(fn s -> clamp(trunc(s * scale), -32768, 32767) end)
      |> samples_to_binary()
    end
  end

  @doc """
  Apply simple gain to audio.
  """
  @spec apply_gain(binary(), float()) :: binary()
  def apply_gain(pcm_data, gain) do
    pcm_data
    |> samples_from_binary()
    |> Enum.map(fn s -> clamp(trunc(s * gain), -32768, 32767) end)
    |> samples_to_binary()
  end

  # ────────────────────────────────────────────────────────────
  # Private helpers
  # ────────────────────────────────────────────────────────────

  defp samples_from_binary(pcm_data) do
    for <<sample::16-signed-little <- pcm_data>>, do: sample
  end

  defp samples_to_binary(samples) do
    for s <- samples, into: <<>>, do: <<s::16-signed-little>>
  end

  defp clamp(value, min_val, max_val) do
    value
    |> max(min_val)
    |> min(max_val)
  end
end
