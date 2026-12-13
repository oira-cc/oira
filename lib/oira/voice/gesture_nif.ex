defmodule Oira.Voice.GestureNif do
  @moduledoc """
  Zero-Python Rustler NIF bindings to `native/reachy_gestures_nif` (`ort` +
  pure-Rust SentencePiece Unigram Viterbi tokenizer + pure-Rust NPZ heads).

  Executes Hugging Face's `HuggingFaceM4/reachy-gestures` multilingual INT8
  ONNX model directly on BEAM Dirty CPU schedulers (`DirtyCpu`), keeping the
  Reachy Mini CM4 **100% Python-free** while never blocking BEAM's 50 Hz
  real-time motor control loop.
  """

  use Rustler,
    otp_app: :oira,
    crate: "reachy_gestures_nif",
    path: "native/reachy_gestures_nif"

  # NIF stubs replaced at load time
  def gesture_init(_lib, _onnx, _heads, _labels, _spm, _opt), do: :erlang.nif_error(:nif_not_loaded)
  def gesture_is_initialized(), do: :erlang.nif_error(:nif_not_loaded)
  def gesture_predict(_text, _kind, _level), do: :erlang.nif_error(:nif_not_loaded)

  @spec initialized?() :: boolean()
  def initialized?, do: gesture_is_initialized()

  @doc """
  Discover cached `HuggingFaceM4/reachy-gestures` assets + `libonnxruntime`
  and initialize the native Rust ONNX classifier.
  """
  @spec auto_init() :: {:ok, map()} | {:error, term()}
  def auto_init do
    with {:ok, assets} <- discover_assets(),
         {:ok, {say_n, react_n, load_ms}} <-
           gesture_init(
             assets.lib_path,
             assets.onnx_path,
             assets.heads_path,
             assets.labels_path,
             assets.spm_path,
             assets.optimized
           ) do
      {:ok,
       %{
         say_labels: say_n,
         react_labels: react_n,
         load_ms: Float.round(load_ms, 1),
         onnx_path: assets.onnx_path
       }}
    end
  end

  @spec predict(String.t(), :say | :react, String.t()) :: {:ok, map()} | {:error, term()}
  def predict(text, kind \\ :say, level \\ "when_sure")
      when is_binary(text) and kind in [:say, :react] do
    case gesture_predict(text, Atom.to_string(kind), level) do
      {:ok, {move, conf, none_prob, latency_ms}} ->
        {:ok,
         %{
           move: move,
           confidence: Float.round(conf, 4),
           none_prob: Float.round(none_prob, 4),
           latency_ms: Float.round(latency_ms, 1),
           source: :rust_onnx
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Locate `libonnxruntime` shared library and Hugging Face cached model files."
  @spec discover_assets() :: {:ok, map()} | {:error, String.t()}
  def discover_assets do
    home = System.user_home() || ""
    hub = Path.join([home, ".cache", "huggingface", "hub"])

    with {:ok, lib_path} <- find_ort_dylib(home),
         {:ok, {onnx_path, optimized}} <- find_onnx_model(home, hub),
         {:ok, heads_path} <-
           find_first(
             [System.get_env("OIRA_GESTURE_HEADS")] ++
               wildcard_desc(Path.join([hub, "models--HuggingFaceM4--reachy-gestures", "snapshots", "*", "gesture_heads.npz"])),
             "gesture_heads.npz not found"
           ),
         {:ok, labels_path} <-
           find_first(
             [System.get_env("OIRA_GESTURE_LABELS")] ++
               wildcard_desc(Path.join([hub, "models--HuggingFaceM4--reachy-gestures", "snapshots", "*", "gesture_labels.json"])),
             "gesture_labels.json not found"
           ),
         {:ok, spm_path} <-
           find_first(
             [System.get_env("OIRA_GESTURE_SPM")] ++
               wildcard_desc(Path.join([hub, "models--sentence-transformers--paraphrase-multilingual-MiniLM-L12-v2", "snapshots", "*", "sentencepiece.bpe.model"])),
             "sentencepiece.bpe.model not found"
           ) do
      {:ok,
       %{
         lib_path: lib_path,
         onnx_path: onnx_path,
         optimized: optimized,
         heads_path: heads_path,
         labels_path: labels_path,
         spm_path: spm_path
       }}
    end
  end

  defp find_ort_dylib(home) do
    explicit = [
      System.get_env("ORT_DYLIB_PATH"),
      System.get_env("OIRA_ORT_DYLIB_PATH"),
      Path.join([home, ".local", "oira-tools", "lib", "libonnxruntime.so"])
    ]

    case Enum.find(explicit, fn p -> is_binary(p) and File.regular?(p) end) do
      nil ->
        # Discover all shared libraries and prefer the newest compatible ORT (>= 1.24)
        discovered =
          (wildcard_desc("/venvs/apps_venv/lib/python*/site-packages/onnxruntime/capi/libonnxruntime.so.*") ++
             wildcard_desc("/usr/local/lib/libonnxruntime.so.*") ++
             wildcard_desc("/usr/lib/aarch64-linux-gnu/libonnxruntime.so.*") ++
             wildcard_desc("/opt/homebrew/lib/libonnxruntime*.dylib") ++
             [
               "/usr/local/lib/libonnxruntime.so",
               "/opt/homebrew/lib/libonnxruntime.dylib",
               "/usr/lib/aarch64-linux-gnu/libonnxruntime.so"
             ])
          |> Enum.filter(&File.regular?/1)
          |> Enum.reject(&old_ort_version?/1)
          |> Enum.sort_by(&ort_version_tuple/1, :desc)

        find_first(discovered, "compatible libonnxruntime (>= 1.24) shared library not found")

      path ->
        {:ok, path}
    end
  end

  defp ort_version_tuple(path) do
    case Regex.run(~r/libonnxruntime(?:\.so\.|\.)(\d+)\.(\d+)\.(\d+)/, Path.basename(path)) do
      [_, maj, min, pat] -> {String.to_integer(maj), String.to_integer(min), String.to_integer(pat)}
      _ -> {1, 24, 0}
    end
  end

  defp old_ort_version?(path) do
    case Regex.run(~r/libonnxruntime\.so\.(\d+)\.(\d+)/, Path.basename(path)) do
      [_, maj, min] -> {String.to_integer(maj), String.to_integer(min)} < {1, 24}
      _ -> false
    end
  end

  defp find_onnx_model(home, hub) do
    env_onnx = System.get_env("OIRA_GESTURE_ONNX")
    opt_dir = Path.join([home, ".cache", "reachy_mini_conversation_app", "gesture-model"])

    opt_candidates =
      wildcard_desc(Path.join([opt_dir, "*", "model_qint8_extended.onnx"]))
      |> Enum.filter(fn p -> File.regular?(p <> ".data") end)

    orig_candidates =
      wildcard_desc(Path.join([hub, "models--HuggingFaceM4--reachy-gestures", "snapshots", "*", "model_qint8.onnx"]))

    cond do
      is_binary(env_onnx) and File.regular?(env_onnx) ->
        {:ok, {env_onnx, String.contains?(Path.basename(env_onnx), "extended")}}

      opt_candidates != [] ->
        {:ok, {hd(opt_candidates), true}}

      orig_candidates != [] ->
        {:ok, {hd(orig_candidates), false}}

      true ->
        {:error, "HuggingFaceM4/reachy-gestures ONNX model not found in local cache"}
    end
  end

  defp wildcard_desc(pattern) do
    pattern
    |> Path.wildcard()
    |> Enum.sort(:desc)
  end

  defp find_first(candidates, err_msg) do
    case Enum.find(candidates, fn p -> is_binary(p) and File.regular?(p) end) do
      nil -> {:error, err_msg}
      path -> {:ok, path}
    end
  end
end
