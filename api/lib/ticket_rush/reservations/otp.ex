defmodule TicketRush.Reservations.Otp do
  @moduledoc """
  Strategy A reservation implementation backed by per-event EventArbiter GenServers.
  """

  @behaviour TicketRush.Reservations.Strategy

  import Ecto.Query

  alias TicketRush.Events.Event
  alias TicketRush.Events.Seat
  alias TicketRush.Repo
  alias TicketRush.Reservations.ArbiterSupervisor
  alias TicketRush.Reservations.EventArbiter
  alias TicketRush.Reservations.Postgres

  @impl true
  def hold(event_id, seat_id, user_id, opts) do
    with {:ok, validated} <- EventArbiter.validate_hold(seat_id, user_id, opts),
         {:ok, pid} <- resolve_arbiter(event_id) do
      call_arbiter(event_id, pid, validated)
    end
  end

  @impl true
  def confirm(reservation_id, user_id) do
    with {:ok, res} <- Postgres.confirm(reservation_id, user_id) do
      if event_id = seat_event_id(res.seat_id) do
        EventArbiter.mark_confirmed(event_id, res.seat_id, res.id)
      end

      {:ok, res}
    end
  end

  @impl true
  def release(reservation_id, user_id) do
    with {:ok, res} <- Postgres.release(reservation_id, user_id) do
      if event_id = seat_event_id(res.seat_id) do
        EventArbiter.forget(event_id, res.seat_id, res.id)
      end

      {:ok, res}
    end
  end

  defp resolve_arbiter(event_id) when not is_integer(event_id), do: {:error, :seat_not_found}

  defp resolve_arbiter(event_id) do
    case EventArbiter.whereis(event_id) do
      pid when is_pid(pid) ->
        {:ok, pid}

      nil ->
        if Repo.exists?(from e in Event, where: e.id == ^event_id) do
          {:ok, start_arbiter!(event_id)}
        else
          {:error, :seat_not_found}
        end
    end
  end

  defp start_arbiter!(event_id) do
    case ArbiterSupervisor.ensure_started(event_id) do
      {:ok, pid} -> pid
      {:error, reason} -> exit({:arbiter_start_failed, reason})
    end
  end

  defp call_arbiter(event_id, pid, validated) do
    EventArbiter.hold_validated(pid, validated)
  catch
    :exit, {:noproc, _} ->
      new_pid = start_arbiter!(event_id)
      EventArbiter.hold_validated(new_pid, validated)
  end

  defp seat_event_id(seat_id) do
    Repo.one(from s in Seat, where: s.id == ^seat_id, select: s.event_id)
  end
end
