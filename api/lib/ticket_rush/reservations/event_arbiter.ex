defmodule TicketRush.Reservations.EventArbiter do
  @moduledoc """
  Per-event GenServer that serializes seat holds in memory with synchronous
  write-through persistence to Postgres and database rehydration on startup.
  """

  use GenServer, restart: :transient

  import Ecto.Query

  alias TicketRush.Events.Seat
  alias TicketRush.Repo
  alias TicketRush.Reservations.Postgres
  alias TicketRush.Reservations.Reservation

  @call_timeout 5_000
  @default_ttl_seconds 300

  def start_link(event_id) do
    GenServer.start_link(__MODULE__, event_id, name: via(event_id))
  end

  def via(event_id), do: {:via, Registry, {TicketRush.ArbiterRegistry, event_id}}

  def whereis(event_id), do: GenServer.whereis(via(event_id))

  def validate_hold(seat_id, user_id, opts) do
    key = Keyword.get(opts, :idempotency_key)
    ttl = Keyword.get(opts, :ttl_seconds, @default_ttl_seconds)

    expires_at =
      if is_integer(ttl) do
        DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.add(ttl, :second)
      end

    cs =
      Reservation.hold_changeset(%Reservation{}, %{
        seat_id: seat_id,
        user_id: user_id,
        idempotency_key: key,
        expires_at: expires_at
      })

    if cs.valid? do
      validated = %{
        seat_id: Ecto.Changeset.get_field(cs, :seat_id),
        user_id: Ecto.Changeset.get_field(cs, :user_id),
        idempotency_key: Ecto.Changeset.get_field(cs, :idempotency_key),
        opts: opts
      }

      {:ok, validated}
    else
      {:error, cs}
    end
  end

  def hold(event_id, seat_id, user_id, opts) do
    with {:ok, validated} <- validate_hold(seat_id, user_id, opts) do
      hold_validated(whereis(event_id) || via(event_id), validated)
    end
  end

  def hold_validated(server, validated) when is_map(validated) do
    %{seat_id: seat_id, user_id: user_id, idempotency_key: key, opts: opts} = validated
    GenServer.call(server, {:hold, seat_id, user_id, key, opts}, @call_timeout)
  end

  def forget(event_id, seat_id, reservation_id) do
    case whereis(event_id) do
      nil ->
        :ok

      pid ->
        try do
          GenServer.call(pid, {:forget, seat_id, reservation_id}, @call_timeout)
        catch
          :exit, _ -> :ok
        end
    end
  end

  def mark_confirmed(event_id, seat_id, reservation_id) do
    case whereis(event_id) do
      nil -> :ok
      pid -> GenServer.cast(pid, {:confirm, seat_id, reservation_id})
    end
  end

  @impl true
  def init(event_id) do
    {:ok, %{event_id: event_id, taken: %{}}, {:continue, :rehydrate}}
  end

  @impl true
  def handle_continue(:rehydrate, %{event_id: event_id} = state) do
    taken =
      event_id
      |> active_reservations_for_event()
      |> Map.new(fn
        {seat_id, res_id, :confirmed, _expires_at} -> {seat_id, {res_id, :confirmed}}
        {seat_id, res_id, :held, expires_at} -> {seat_id, {res_id, expires_at}}
      end)

    {:noreply, %{state | taken: taken}}
  rescue
    e in [DBConnection.ConnectionError, Postgrex.Error] ->
      {:stop, {:shutdown, {:rehydrate_failed, e}}, state}
  end

  @impl true
  def handle_call({:hold, seat_id, user_id, key, opts}, _from, %{event_id: event_id} = state) do
    case lookup_idempotency(user_id, key) do
      {%Reservation{seat_id: ^seat_id} = existing, ^event_id} ->
        {:reply, {:replayed, existing}, state}

      {%Reservation{seat_id: ^seat_id}, _other_event_id} ->
        {:reply, {:error, :seat_not_found}, state}

      {%Reservation{}, _any_event_id} ->
        reply =
          if seat_in_event?(event_id, seat_id) do
            {:error, :idempotency_conflict}
          else
            {:error, :seat_not_found}
          end

        {:reply, reply, state}

      nil ->
        check_taken_and_hold(event_id, seat_id, user_id, opts, state)
    end
  end

  def handle_call({:forget, seat_id, reservation_id}, _from, state) do
    taken =
      case Map.get(state.taken, seat_id) do
        {^reservation_id, _} -> Map.delete(state.taken, seat_id)
        _ -> state.taken
      end

    {:reply, :ok, %{state | taken: taken}}
  end

  @impl true
  def handle_cast({:confirm, seat_id, reservation_id}, state) do
    taken =
      case Map.get(state.taken, seat_id) do
        {^reservation_id, _} -> Map.put(state.taken, seat_id, {reservation_id, :confirmed})
        nil -> Map.put(state.taken, seat_id, {reservation_id, :confirmed})
        _ -> state.taken
      end

    {:noreply, %{state | taken: taken}}
  end

  defp check_taken_and_hold(event_id, seat_id, user_id, opts, state) do
    case Map.get(state.taken, seat_id) do
      {_res_id, :confirmed} ->
        {:reply, {:error, :taken}, state}

      {_res_id, %DateTime{} = expires_at} ->
        if DateTime.compare(expires_at, DateTime.utc_now()) == :gt do
          {:reply, {:error, :taken}, state}
        else
          evicted_state = %{state | taken: Map.delete(state.taken, seat_id)}
          persist_hold(event_id, seat_id, user_id, opts, evicted_state)
        end

      nil ->
        persist_hold(event_id, seat_id, user_id, opts, state)
    end
  end

  defp persist_hold(event_id, seat_id, user_id, opts, state) do
    case Postgres.hold(event_id, seat_id, user_id, opts) do
      {:ok, %Reservation{} = res} ->
        taken = Map.put(state.taken, seat_id, {res.id, res.expires_at})
        {:reply, {:ok, res}, %{state | taken: taken}}

      {:error, :taken} ->
        taken = sync_taken_from_db(state.taken, seat_id)
        {:reply, {:error, :taken}, %{state | taken: taken}}

      other ->
        {:reply, other, state}
    end
  end

  defp sync_taken_from_db(taken, seat_id) do
    case fetch_active_reservation(seat_id) do
      {res_id, :confirmed, _expires_at} -> Map.put(taken, seat_id, {res_id, :confirmed})
      {res_id, :held, expires_at} -> Map.put(taken, seat_id, {res_id, expires_at})
      nil -> Map.delete(taken, seat_id)
    end
  end

  defp active_reservations_for_event(event_id) do
    from(r in Reservation,
      join: s in Seat,
      on: s.id == r.seat_id,
      where: s.event_id == ^event_id,
      where: r.status == :confirmed or (r.status == :held and r.expires_at > fragment("now()")),
      select: {r.seat_id, r.id, r.status, r.expires_at}
    )
    |> Repo.all()
  end

  defp lookup_idempotency(user_id, key) do
    from(r in Reservation,
      join: s in Seat,
      on: s.id == r.seat_id,
      where: r.user_id == ^user_id and r.idempotency_key == ^key,
      select: {r, s.event_id}
    )
    |> Repo.one()
  end

  defp fetch_active_reservation(seat_id) do
    from(r in Reservation,
      where: r.seat_id == ^seat_id,
      where: r.status == :confirmed or (r.status == :held and r.expires_at > fragment("now()")),
      select: {r.id, r.status, r.expires_at}
    )
    |> Repo.one()
  end

  defp seat_in_event?(event_id, seat_id) do
    Repo.exists?(from s in Seat, where: s.id == ^seat_id and s.event_id == ^event_id)
  end
end
