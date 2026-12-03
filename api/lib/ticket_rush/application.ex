defmodule TicketRush.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      TicketRushWeb.Telemetry,
      TicketRush.Repo,
      {DNSCluster, query: Application.get_env(:ticket_rush, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: TicketRush.PubSub},
      {Registry, keys: :unique, name: TicketRush.ArbiterRegistry},
      {DynamicSupervisor,
       strategy: :one_for_one,
       name: TicketRush.Reservations.ArbiterSupervisor.Dyn,
       max_restarts: 20,
       max_seconds: 5},
      # Start a worker by calling: TicketRush.Worker.start_link(arg)
      # {TicketRush.Worker, arg},
      # Start to serve requests, typically the last entry
      TicketRushWeb.Endpoint
    ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: TicketRush.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    TicketRushWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
