defmodule Oira.Media.CameraInfo do
  @moduledoc """
  Detects available cameras on the system.

  Uses `rpicam-vid --list-cameras` on Pi4/Debian to enumerate connected cameras.
  Provides camera information for UI selection.
  """

  require Logger

  @type camera :: %{
          id: non_neg_integer(),
          name: String.t(),
          modes: list(String.t())
        }

  @doc """
  Lists all available cameras.

  Returns a list of camera maps with :id, :name, and :modes.
  On dev/test systems without cameras, returns a mock camera.
  """
  @spec list_cameras() :: {:ok, list(camera())} | {:error, term()}
  def list_cameras do
    executable = find_camera_executable()

    if executable do
      parse_camera_list(executable)
    else
      # Mock camera for development
      {:ok, [%{id: 0, name: "Test Camera (No hardware)", modes: ["1280x720@30"]}]}
    end
  end

  @doc """
  Gets info for a specific camera by ID.
  """
  @spec get_camera(non_neg_integer()) :: {:ok, camera()} | {:error, :not_found}
  def get_camera(id) do
    case list_cameras() do
      {:ok, cameras} ->
        case Enum.find(cameras, &(&1.id == id)) do
          nil -> {:error, :not_found}
          camera -> {:ok, camera}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Check if any cameras are available.
  """
  @spec cameras_available?() :: boolean()
  def cameras_available? do
    case list_cameras() do
      {:ok, [_ | _]} -> true
      _ -> false
    end
  end

  # ============================================================================
  # Private
  # ============================================================================

  defp find_camera_executable do
    System.find_executable("rpicam-vid") || System.find_executable("libcamera-vid")
  end

  defp parse_camera_list(executable) do
    cmd = "#{executable} --list-cameras 2>&1"

    case System.cmd("sh", ["-c", cmd]) do
      {output, 0} ->
        cameras = parse_output(output)
        {:ok, cameras}

      {output, _exit_code} ->
        # rpicam-vid might return non-zero but still output camera info
        cameras = parse_output(output)

        if Enum.empty?(cameras) do
          Logger.warning("[CameraInfo] No cameras detected: #{String.slice(output, 0, 200)}")
          {:ok, []}
        else
          {:ok, cameras}
        end
    end
  rescue
    e ->
      Logger.error("[CameraInfo] Failed to list cameras: #{inspect(e)}")
      {:error, {:list_failed, e}}
  end

  defp parse_output(output) do
    # Parse rpicam-vid --list-cameras output
    # Example format:
    # Available cameras
    # -----------------
    # 0 : imx708 [4608x2592 10-bit RGGB] (/base/soc/i2c0mux/i2c@1/imx708@1a)
    #     Modes: 'SRGGB10_CSI2P' : 1536x864 [120.13 fps - (768, 432)/3072x1728 crop]
    #                             2304x1296 [56.03 fps - (0, 0)/4608x2592 crop]
    #                             4608x2592 [14.35 fps - (0, 0)/4608x2592 crop]

    output
    |> String.split("\n")
    |> Enum.reduce({[], nil}, fn line, {cameras, current_camera} ->
      cond do
        # New camera entry: "0 : imx708 [...]"
        String.match?(line, ~r/^\d+\s*:\s*\w+/) ->
          camera = parse_camera_line(line)
          cameras =
            if current_camera do
              [current_camera | cameras]
            else
              cameras
            end
          {cameras, camera}

        # Mode line: "  Modes: ..." or "  1280x720 [30 fps ..."
        current_camera && String.contains?(line, "x") && String.contains?(line, "fps") ->
          mode = parse_mode_line(line)

          if mode do
            updated = %{current_camera | modes: current_camera.modes ++ [mode]}
            {cameras, updated}
          else
            {cameras, current_camera}
          end

        # Other lines
        true ->
          {cameras, current_camera}
      end
    end)
    |> finalize_cameras()
  end

  defp parse_camera_line(line) do
    case Regex.run(~r/^(\d+)\s*:\s*(\w+)/, line) do
      [_, id_str, name] ->
        %{
          id: String.to_integer(id_str),
          name: name,
          modes: []
        }

      _ ->
        nil
    end
  end

  defp parse_mode_line(line) do
    # Extract resolution and fps: "1280x720 [30 fps" or "2304x1296 [56.03 fps"
    case Regex.run(~r/(\d+x\d+)\s*\[(\d+(?:\.\d+)?)\s*fps/, line) do
      [_, resolution, fps] ->
        "#{resolution}@#{fps}"

      _ ->
        nil
    end
  end

  defp finalize_cameras({cameras, current_camera}) do
    cameras =
      if current_camera do
        [current_camera | cameras]
      else
        cameras
      end

    cameras
    |> Enum.reverse()
    |> Enum.map(fn camera ->
      # If no modes parsed, add a default
      if Enum.empty?(camera.modes) do
        %{camera | modes: ["1280x720@30"]}
      else
        camera
      end
    end)
  end
end
