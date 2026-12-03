defmodule TicketRush.Reservations.OtpTest do
  use TicketRush.ReservationStrategyCase, strategy: TicketRush.Reservations.Otp

  alias TicketRush.Reservations.ArbiterSupervisor
  alias TicketRush.Reservations.EventArbiter
  alias TicketRush.Reservations.Otp
  alias TicketRush.Reservations.Reservation

  @arbiter_dyn TicketRush.Reservations.ArbiterSupervisor.Dyn

  setup do
    on_exit(fn ->
      for {_, pid, _, _} <- DynamicSupervisor.which_children(@arbiter_dyn), is_pid(pid) do
        _ = DynamicSupervisor.terminate_child(@arbiter_dyn, pid)
      end
    end)

    :ok
  end

  test "arbiter crash restarts under supervisor and rehydrates taken seats", %{seat: seat} do
    assert {:ok, res} = Otp.hold(seat.event_id, seat.id, 1, idempotency_key: "k-rehydrate")

    pid = EventArbiter.whereis(seat.event_id)
    assert is_pid(pid)

    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 1_000

    new_pid = wait_for_restart(seat.event_id, pid)
    state = :sys.get_state(new_pid)

    assert Map.has_key?(state.taken, seat.id)
    assert {res_id, %DateTime{}} = state.taken[seat.id]
    assert res_id == res.id

    assert {:error, :taken} = Otp.hold(seat.event_id, seat.id, 2, idempotency_key: "kd")
  end

  test "replaying an expired key after restart preserves expired status", %{seat: seat} do
    assert {:ok, r1} =
             Otp.hold(seat.event_id, seat.id, 1, idempotency_key: "k-exp", ttl_seconds: -60)

    assert {:ok, _} = Otp.hold(seat.event_id, seat.id, 2, idempotency_key: "k-takeover")

    pid = EventArbiter.whereis(seat.event_id)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}, 1_000

    _new_pid = wait_for_restart(seat.event_id, pid)

    assert {:replayed, %{id: replayed_id, status: :expired}} =
             Otp.hold(seat.event_id, seat.id, 1, idempotency_key: "k-exp")

    assert replayed_id == r1.id
  end

  test "release forgets seat in memory with cross-process visibility", %{seat: seat} do
    assert {:ok, res} = Otp.hold(seat.event_id, seat.id, 1, idempotency_key: "k-rel")
    pid = EventArbiter.whereis(seat.event_id)

    assert {:ok, %{status: :cancelled}} = Otp.release(res.id, 1)
    refute Map.has_key?(:sys.get_state(pid).taken, seat.id)

    task =
      Task.async(fn ->
        Otp.hold(seat.event_id, seat.id, 2, idempotency_key: "k-after-release")
      end)

    assert {:ok, _} = Task.await(task)

    assert {:replayed, %{id: replayed_id, status: :cancelled}} =
             Otp.hold(seat.event_id, seat.id, 1, idempotency_key: "k-rel")

    assert replayed_id == res.id
  end

  test "confirm updates in-memory state to :confirmed", %{seat: seat} do
    assert {:ok, res} = Otp.hold(seat.event_id, seat.id, 1, idempotency_key: "k-confirm")
    pid = EventArbiter.whereis(seat.event_id)

    assert {:ok, %{status: :confirmed}} = Otp.confirm(res.id, 1)

    state = :sys.get_state(pid)
    assert state.taken[seat.id] == {res.id, :confirmed}
    assert {:error, :taken} = Otp.hold(seat.event_id, seat.id, 2, idempotency_key: "k-sold")
  end

  test "external expiration does not permanently lock out a seat", %{seat: seat} do
    assert {:ok, res} =
             Otp.hold(seat.event_id, seat.id, 1, idempotency_key: "k-oban", ttl_seconds: -60)

    {1, _} =
      from(r in Reservation, where: r.id == ^res.id)
      |> Repo.update_all(set: [status: :expired])

    assert {:ok, new_res} = Otp.hold(seat.event_id, seat.id, 2, idempotency_key: "k-after-oban")
    refute new_res.id == res.id
  end

  test "cross-event replay and missing seat return :seat_not_found", %{seat: seat} do
    assert {:ok, _} = Otp.hold(seat.event_id, seat.id, 1, idempotency_key: "k-scope")
    other_event = Fixtures.event!()

    assert {:error, :seat_not_found} =
             Otp.hold(other_event.id, seat.id, 1, idempotency_key: "k-scope")

    assert {:error, :seat_not_found} =
             Otp.hold(seat.event_id, -1, 1, idempotency_key: "k-scope")
  end

  test "nonexistent event_id returns :seat_not_found without spawning an arbiter" do
    assert {:error, :seat_not_found} = Otp.hold(-1, -1, 1, idempotency_key: "k-no-event")
    assert EventArbiter.whereis(-1) == nil
  end

  test "ArbiterSupervisor.ensure_started/1 is idempotent sequentially and concurrently", %{
    seat: seat
  } do
    assert {:ok, pid1} = ArbiterSupervisor.ensure_started(seat.event_id)
    assert {:ok, pid2} = ArbiterSupervisor.ensure_started(seat.event_id)
    assert pid1 == pid2

    cold_event = Fixtures.event!()

    pids =
      1..8
      |> Task.async_stream(
        fn _ ->
          ArbiterSupervisor.ensure_started(cold_event.id)
        end,
        ordered: false
      )
      |> Enum.map(fn {:ok, {:ok, pid}} -> pid end)

    assert length(Enum.uniq(pids)) == 1
    assert hd(pids) == EventArbiter.whereis(cold_event.id)
  end

  defp wait_for_restart(event_id, old_pid, attempts \\ 100)

  defp wait_for_restart(event_id, old_pid, attempts) when attempts > 0 do
    case EventArbiter.whereis(event_id) do
      pid when is_pid(pid) and pid != old_pid ->
        pid

      _ ->
        Process.sleep(10)
        wait_for_restart(event_id, old_pid, attempts - 1)
    end
  end

  defp wait_for_restart(event_id, old_pid, 0) do
    flunk("EventArbiter for event #{event_id} did not restart (old pid: #{inspect(old_pid)})")
  end
end
