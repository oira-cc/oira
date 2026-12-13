{:ok, _} = Application.ensure_all_started(:phoenix_pubsub)
{:ok, pubsub_sup} = Phoenix.PubSub.Supervisor.start_link(name: Oira.PubSub)
Process.unlink(pubsub_sup)

{:ok, access} = Oira.Access.start_link()
Process.unlink(access)

ExUnit.start()

Application.put_env(:oira, :backend, :mock)
Application.put_env(:oira, :dynamixel, port: :mock, baudrate: 1_000_000)
