defmodule TicketRush.Reservations.ArbiterSupervisor do
  @moduledoc "Starts and locates per-event EventArbiter processes under a DynamicSupervisor."

  alias TicketRush.Reservations.EventArbiter

  @dyn __MODULE__.Dyn

  def ensure_started(event_id) when is_integer(event_id) do
    case EventArbiter.whereis(event_id) do
      pid when is_pid(pid) ->
        {:ok, pid}

      nil ->
        case DynamicSupervisor.start_child(@dyn, {EventArbiter, event_id}) do
          {:ok, pid} -> {:ok, pid}
          {:error, {:already_started, pid}} -> {:ok, pid}
          other -> other
        end
    end
  end
end
