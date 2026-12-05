defmodule SrrP1.Supervisor do
  @moduledoc """
  OTP Supervisor pairing `SRR.Client` and `SrrP1.Web` under `:one_for_one`.
  If the `SRR.Client` process crashes (or is killed live on stage), OTP restarts it
  automatically while the web UI stays up.
  """

  use Supervisor

  def start_link(opts \\ []) do
    {sup_opts, init_opts} = Keyword.split(opts, [:name])
    Supervisor.start_link(__MODULE__, init_opts, sup_opts)
  end

  @impl true
  def init(opts) do
    client_name = Keyword.get(opts, :client_name, SrrP1.Client)
    transport = Keyword.get(opts, :transport, SrrP1.default_transport())
    port = Keyword.get(opts, :port, SrrP1.default_web_port())
    web_name = Keyword.get(opts, :web_name, SrrP1.Web)

    children = [
      {SRR.Client, name: client_name, transport: transport, profile: :full, wire_tap: true},
      {SrrP1.Web, name: web_name, port: port, client: client_name}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end
end
