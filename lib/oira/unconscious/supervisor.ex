defmodule Oira.Unconscious.Supervisor do
  @moduledoc """
  Supervisor for unconscious background processes.

  These processes run continuously in the background, providing:
  - Subtle idle movements (breathing) - makes robot look alive
  - Safety monitoring (reflexes) - automatic protection
  - Thermal management - temperature monitoring

  ## Consciousness Hierarchy

  ```
  Brain (Mind)        → Decisions, intentions
  Behaviors           → Conscious actions (nod, celebrate)
  Body                → Physical execution
  Unconscious (this)  → Background life, always running
  ```

  Unconscious processes yield to conscious actions. When Body broadcasts
  `:busy`, breathing pauses. When Body broadcasts `:idle`, breathing resumes.

  Like human breathing - runs automatically, but pauses when you speak.
  """

  use Supervisor

  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    children = [
      # Subtle idle movements
      Oira.Unconscious.Breathing,

      # Safety reflexes (temperature, limits)
      Oira.Unconscious.Safety,

      # Disk space monitoring (proactive alerting)
      # Prevents crashes like libcamera-vid dying on full disk
      {Oira.Unconscious.DiskMonitor, [
        warning_percent: 80,
        critical_percent: 95,
        check_interval_ms: 30_000
      ]}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end
