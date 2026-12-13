defmodule Oira.Motor.Config do
  @moduledoc """
  Static configuration for motors. Immutable after creation.

  ## Jose Valim Pattern: Data Structures First

  Define the data before processes that use it.

  ## Motor Layout (Reachy Mini 9-DOF)

  - Motor 10: Base yaw (rotation)
  - Motors 11-16: Stewart platform (6 parallel actuators)
  - Motors 17-18: Antennas (left, right)

  ## Position Limits

  Dynamixel XL-330 has 0-4095 range (360°).
  Limits are conservative to prevent mechanical interference.
  Motor 12 error 6 (position limit) was caused by commanding ~2900 when limit is ~2800.
  """

  @type t :: %__MODULE__{
          id: non_neg_integer(),
          name: atom(),
          group: atom(),
          min_position: integer(),
          max_position: integer(),
          offset: integer()
        }

  @enforce_keys [:id, :name, :group]
  defstruct [
    :id,
    :name,
    :group,
    min_position: 0,
    max_position: 4095,
    offset: 0
  ]

  @doc """
  All motor configurations for Reachy Mini.

  Limits from hardware reference (reachy_mini_hardware_reference.md).
  Stewart motors have ±1024 tick offsets for kinematics conversion.

  Source: Pollen SDK motor_config.json and physical testing.
  """
  def all do
    [
      # Base - full range for yaw rotation
      %__MODULE__{
        id: 10,
        name: :body_rotation,
        group: :base,
        min_position: 0,
        max_position: 4095,
        offset: 0
      },
      # Stewart platform - constrained by parallel kinematics
      # Odd motors (11, 13, 15) have +1024 offset
      # Even motors (12, 14, 16) have -1024 offset
      %__MODULE__{
        id: 11,
        name: :stewart_1,
        group: :stewart,
        min_position: 1502,
        max_position: 2958,
        offset: 1024
      },
      %__MODULE__{
        id: 12,
        name: :stewart_2,
        group: :stewart,
        min_position: 1138,
        max_position: 2844,
        offset: -1024
      },
      %__MODULE__{
        id: 13,
        name: :stewart_3,
        group: :stewart,
        min_position: 1502,
        max_position: 2958,
        offset: 1024
      },
      %__MODULE__{
        id: 14,
        name: :stewart_4,
        group: :stewart,
        min_position: 1138,
        max_position: 2594,
        offset: -1024
      },
      %__MODULE__{
        id: 15,
        name: :stewart_5,
        group: :stewart,
        min_position: 1252,
        max_position: 2958,
        offset: 1024
      },
      %__MODULE__{
        id: 16,
        name: :stewart_6,
        group: :stewart,
        min_position: 1138,
        max_position: 2594,
        offset: -1024
      },
      # Antennas - full range allowed (right=17, left=18 per Pollen convention)
      %__MODULE__{
        id: 17,
        name: :right_antenna,
        group: :antenna,
        min_position: 0,
        max_position: 4095,
        offset: 0
      },
      %__MODULE__{
        id: 18,
        name: :left_antenna,
        group: :antenna,
        min_position: 0,
        max_position: 4095,
        offset: 0
      }
    ]
  end

  @doc "Get configuration for a motor ID"
  @spec get(non_neg_integer()) :: t() | nil
  def get(id) when is_integer(id) do
    Enum.find(all(), &(&1.id == id))
  end

  @doc "Get motor IDs for a group (:base, :stewart, :antenna)"
  @spec ids_for_group(atom()) :: [non_neg_integer()]
  def ids_for_group(group) do
    all()
    |> Enum.filter(&(&1.group == group))
    |> Enum.map(& &1.id)
  end

  @doc "Get all motor IDs"
  @spec all_ids() :: [non_neg_integer()]
  def all_ids do
    Enum.map(all(), & &1.id)
  end

  @doc "Get configurations for a group"
  @spec for_group(atom()) :: [t()]
  def for_group(group) do
    Enum.filter(all(), &(&1.group == group))
  end

  @doc "Get motor ID by name"
  @spec name_to_id(atom()) :: non_neg_integer() | nil
  def name_to_id(name) when is_atom(name) do
    case Enum.find(all(), &(&1.name == name)) do
      %__MODULE__{id: id} -> id
      nil ->
        # Try legacy name mapping
        legacy_name_to_id(name)
    end
  end

  # Legacy name mappings for backward compatibility
  defp legacy_name_to_id(:body_yaw), do: 10
  defp legacy_name_to_id(:antenna_right), do: 17
  defp legacy_name_to_id(:antenna_left), do: 18
  defp legacy_name_to_id(_), do: nil
end
