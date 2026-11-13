defmodule TymeslotWeb.BookingApi.RescheduleBookingTest do
  @moduledoc """
  Moving a booking through the REST booking API (docs/BOOKING_API.md): the
  booker's reschedule path, its idempotency, the credential's operation and
  page binding, the refusals of a time or a booking that cannot move, the
  approval gate, and the host's request for another time.

  Synchronous: brands and the API's on/off switch are application
  configuration.
  """
  use TymeslotWeb.ConnCase, async: false

  @moduletag :bookings

  import Ecto.Query, only: [from: 2]
  import Mox
  import Tymeslot.AvailabilityTestHelpers, only: [open_schedule_for: 1]
  import Tymeslot.Factory
  import TymeslotWeb.BookingApiTestHelpers

  alias Ecto.UUID
  alias Tymeslot.BookingApi
  alias Tymeslot.BookingApi.RequestSchema
  alias Tymeslot.Bookings.Create
  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo

  setup :verify_on_exit!
  setup :setup_booking_api

  setup ctx do
    conn = post_booking(build_conn(), ctx, booking_body(ctx))
    %{"data" => booking} = json_response(conn, 201)
    %{booking: booking}
  end

  test "moves the booking to another slot and keeps its id", ctx do
    before = meeting_of(ctx.booking["id"])
    jobs_before = job_count()
    new_start = start_at(ctx.date, ~T[15:00:00])

    conn = post_move(ctx, ctx.booking["id"], move_body(new_start))

    assert %{"data" => data} = json_response(conn, 200)
    assert get_resp_header(conn, "idempotent-replayed") == ["false"]
    assert data["id"] == ctx.booking["id"]
    assert data["status"] == "confirmed"
    assert data["start"] == new_start
    assert data["end"] == start_at(ctx.date, ~T[15:30:00])
    assert data["duration_minutes"] == 30
    assert data["timezone"] == zone()
    assert data["reschedule_requested_at"] == nil
    assert data["links"]["reschedule"] =~ "/riley/meeting/#{before.uid}/reschedule"

    moved = meeting_of(ctx.booking["id"])
    assert moved.id == before.id
    assert moved.uid == before.uid
    assert DateTime.to_iso8601(moved.start_time) == new_start
    assert moved.ical_sequence == before.ical_sequence + 1

    # The move set off its emails, reminders and calendar update, as the
    # booker's reschedule page does.
    assert job_count() > jobs_before

    assert [%RequestSchema{state: :completed, meeting_id: meeting_id}] =
             requests("bookings:reschedule")

    assert meeting_id == before.id

    # The booking reads as moved.
    conn = build_conn() |> api(ctx.token) |> get(booking_path(ctx, ctx.booking["id"]))
    assert json_response(conn, 200)["data"]["start"] == new_start
  end

  test "a duration_minutes equal to the booking's length is accepted", ctx do
    body = Map.put(move_body(start_at(ctx.date, ~T[15:00:00])), "duration_minutes", 30)
    assert %{"data" => %{"duration_minutes" => 30}} = json_response(post_move(ctx, body), 200)
  end

  describe "idempotency" do
    test "a retry with the same key replays the move and moves nothing", ctx do
      key = UUID.generate()
      body = move_body(start_at(ctx.date, ~T[15:00:00]))

      first = post_move(ctx, ctx.booking["id"], body, key)
      assert %{"data" => moved} = json_response(first, 200)
      jobs_after_move = job_count()

      retry = post_move(ctx, ctx.booking["id"], body, key)
      assert %{"data" => replayed} = json_response(retry, 200)
      assert get_resp_header(retry, "idempotent-replayed") == ["true"]
      assert replayed == moved
      assert job_count() == jobs_after_move
      assert length(requests("bookings:reschedule")) == 1
    end

    test "the same key with another time is refused", ctx do
      key = UUID.generate()
      post_move(ctx, ctx.booking["id"], move_body(start_at(ctx.date, ~T[15:00:00])), key)

      conn = post_move(ctx, ctx.booking["id"], move_body(start_at(ctx.date, ~T[16:00:00])), key)
      assert error_code(conn, 422) == "idempotency_key_reused"

      assert DateTime.to_iso8601(meeting_of(ctx.booking["id"]).start_time) ==
               start_at(ctx.date, ~T[15:00:00])
    end

    test "the same key for another booking is refused", ctx do
      %{"data" => other} =
        ctx.conn
        |> post_booking(ctx, booking_body(ctx, %{"start" => start_at(ctx.date, ~T[17:00:00])}))
        |> json_response(201)

      key = UUID.generate()
      body = move_body(start_at(ctx.date, ~T[15:00:00]))
      assert json_response(post_move(ctx, ctx.booking["id"], body, key), 200)

      conn = post_move(ctx, other["id"], body, key)
      assert error_code(conn, 422) == "idempotency_key_reused"
    end

    test "a move without an Idempotency-Key is refused", ctx do
      conn =
        build_conn()
        |> api(ctx.token)
        |> put_req_header("content-type", "application/json")
        |> post(move_path(ctx, ctx.booking["id"]), Jason.encode!(move_body(ctx)))

      assert error_code(conn, 400) == "idempotency_key_required"
    end

    test "a move whose record cannot be written is rolled back", ctx do
      before = meeting_of(ctx.booking["id"])

      assert {:error, :idempotency_claim_lost} =
               Reschedule.execute(
                 before.uid,
                 %{
                   date: Date.to_iso8601(ctx.date),
                   time: "15:00",
                   duration: 30,
                   user_timezone: zone()
                 },
                 ctx.user.id,
                 record: fn _meeting -> {:error, :idempotency_claim_lost} end
               )

      after_failure = meeting_of(ctx.booking["id"])
      assert after_failure.start_time == before.start_time
      assert after_failure.ical_sequence == before.ical_sequence
    end
  end

  describe "who may move a booking" do
    test "a credential without bookings:reschedule is refused", ctx do
      {:ok, _credential, token} =
        BookingApi.issue(ctx.page.id, "Reader", operations: ["bookings:read"])

      conn = post_move(%{ctx | token: token}, ctx.booking["id"], move_body(ctx))

      assert %{"error" => %{"code" => "forbidden_operation"}} = json_response(conn, 403)
      assert requests("bookings:reschedule") == []
    end

    test "another credential of the page may not move it", ctx do
      {:ok, _credential, token} =
        BookingApi.issue(ctx.page.id, "Mover", operations: ["bookings:reschedule"])

      conn = post_move(%{ctx | token: token}, ctx.booking["id"], move_body(ctx))

      assert error_code(conn, 404) == "not_found"
      assert requests("bookings:reschedule") == []

      assert DateTime.to_iso8601(meeting_of(ctx.booking["id"]).start_time) ==
               ctx.booking["start"]
    end

    test "a booking of another page, an unknown id and a page booking are not found", ctx do
      other_user = insert(:user)
      other_profile = insert(:profile, user: other_user, username: "sam")
      open_schedule_for(other_profile)
      other_page = insert(:booking_page, profile: other_profile, slug: "sam-page")
      other_type = listed_type(other_page, other_user, name: "Other call")
      {:ok, _credential, other_token} = BookingApi.issue(other_page.id, "Other")

      other_ctx = %{ctx | page: other_page, type: other_type, token: other_token}

      %{"data" => foreign} =
        build_conn() |> post_booking(other_ctx, booking_body(other_ctx)) |> json_response(201)

      {:ok, page_booking} =
        Create.execute(
          %{
            date: ctx.date,
            time: "18:00",
            duration: 30,
            user_timezone: zone(),
            organizer_user_id: ctx.user.id,
            meeting_type_id: ctx.type.id,
            booking_page_id: ctx.page.id
          },
          %{"name" => "Browser Booker", "email" => "browser@example.com", "message" => ""}
        )

      for id <- [foreign["id"], UUID.generate(), page_booking.uid, page_booking.id, "nope"] do
        conn = post_move(ctx, id, move_body(ctx))
        assert error_code(conn, 404) == "not_found"
      end

      # Another page's id in the path is not this credential's page.
      conn =
        build_conn()
        |> api(ctx.token)
        |> put_req_header("content-type", "application/json")
        |> put_req_header("idempotency-key", UUID.generate())
        |> post(
          "/api/v1/pages/#{other_page.id}/bookings/#{foreign["id"]}/reschedule",
          Jason.encode!(move_body(ctx))
        )

      assert error_code(conn, 404) == "not_found"
      assert requests("bookings:reschedule") == []
    end
  end

  describe "a time or a booking that cannot move" do
    test "a taken slot is a 409, the booking stays and the key is given back", ctx do
      %{"data" => _other} =
        ctx.conn
        |> post_booking(ctx, booking_body(ctx, %{"start" => start_at(ctx.date, ~T[15:00:00])}))
        |> json_response(201)

      key = UUID.generate()
      body = move_body(start_at(ctx.date, ~T[15:00:00]))
      conn = post_move(ctx, ctx.booking["id"], body, key)

      assert %{"error" => %{"code" => "slot_unavailable", "details" => %{"reason" => "taken"}}} =
               json_response(conn, 409)

      assert DateTime.to_iso8601(meeting_of(ctx.booking["id"]).start_time) ==
               ctx.booking["start"]

      assert requests("bookings:reschedule") == []
    end

    test "a time no listed slot starts at is a 409", ctx do
      conn = post_move(ctx, ctx.booking["id"], move_body(start_at(ctx.date, ~T[15:00:30])))

      assert %{"error" => %{"details" => %{"reason" => "not_offered"}}} =
               json_response(conn, 409)
    end

    test "a time in the past is a 409", ctx do
      past = start_at(Date.add(Date.utc_today(), -2), ~T[15:00:00])
      conn = post_move(ctx, ctx.booking["id"], move_body(past))
      assert error_code(conn, 409) == "slot_unavailable"
    end

    test "a cancelled booking cannot move", ctx do
      meeting = meeting_of(ctx.booking["id"])

      Repo.update_all(from(m in MeetingSchema, where: m.id == ^meeting.id),
        set: [status: :cancelled]
      )

      conn = post_move(ctx, ctx.booking["id"], move_body(ctx))

      assert %{
               "error" => %{
                 "code" => "booking_not_reschedulable",
                 "details" => %{"reason" => "cancelled"}
               }
             } = json_response(conn, 409)
    end

    test "the booking's current start is refused", ctx do
      conn = post_move(ctx, ctx.booking["id"], move_body(ctx.booking["start"]))

      assert %{"error" => %{"code" => "validation_failed", "details" => %{"start" => [_message]}}} =
               json_response(conn, 422)
    end

    test "another length is refused", ctx do
      body = Map.put(move_body(ctx), "duration_minutes", 60)
      conn = post_move(ctx, ctx.booking["id"], body)

      assert %{"error" => %{"details" => %{"duration_minutes" => [message]}}} =
               json_response(conn, 422)

      assert message =~ "30 minutes"
    end

    test "a body with unknown or missing fields is refused", ctx do
      conn = post_move(ctx, ctx.booking["id"], %{"when" => "tomorrow"})

      assert %{"error" => %{"details" => details}} = json_response(conn, 422)
      assert Enum.sort(Map.keys(details)) == ["start", "timezone", "when"]
    end
  end

  describe "availability for a move" do
    test "with booking_id, the booking's own time is free, as on the reschedule page", ctx do
      query = %{
        "from" => Date.to_iso8601(ctx.date),
        "to" => Date.to_iso8601(ctx.date),
        "timezone" => zone()
      }

      starts = fn query ->
        ctx
        |> availability(ctx.type.id, query)
        |> json_response(200)
        |> get_in(["data", "slots"])
        |> Enum.map(& &1["start"])
      end

      refute ctx.booking["start"] in starts.(query)

      assert ctx.booking["start"] in starts.(Map.put(query, "booking_id", ctx.booking["id"]))
    end

    test "booking_id must be a booking this credential may move, of the listed type", ctx do
      query = %{
        "from" => Date.to_iso8601(ctx.date),
        "to" => Date.to_iso8601(ctx.date),
        "timezone" => zone()
      }

      conn = availability(ctx, ctx.type.id, Map.put(query, "booking_id", UUID.generate()))
      assert error_code(conn, 404) == "not_found"

      {:ok, _credential, token} = BookingApi.issue(ctx.page.id, "Reader")

      conn =
        availability(
          %{ctx | token: token},
          ctx.type.id,
          Map.put(query, "booking_id", ctx.booking["id"])
        )

      assert error_code(conn, 404) == "not_found"

      other_type = listed_type(ctx.page, ctx.user, name: "Other call")
      conn = availability(ctx, other_type.id, Map.put(query, "booking_id", ctx.booking["id"]))

      assert %{"error" => %{"details" => %{"booking_id" => [_message]}}} =
               json_response(conn, 422)
    end
  end

  test "a held request moves and stays held, with a new deadline", ctx do
    type = listed_type(ctx.page, ctx.user, requires_approval: true, approval_window_hours: 24)

    %{"data" => held} =
      ctx.conn
      |> post_booking(
        ctx,
        booking_body(ctx, %{
          "meeting_type_id" => type.id,
          "start" => start_at(ctx.date, ~T[19:00:00])
        })
      )
      |> json_response(201)

    assert held["status"] == "awaiting_approval"

    conn = post_move(ctx, held["id"], move_body(start_at(ctx.date, ~T[20:00:00])))

    assert %{"data" => %{"status" => "awaiting_approval", "approval" => approval} = data} =
             json_response(conn, 200)

    assert data["start"] == start_at(ctx.date, ~T[20:00:00])
    assert approval["requested_at"]
  end

  test "a booking whose host asked for another time shows it and can be moved back", ctx do
    meeting = meeting_of(ctx.booking["id"])
    requested_at = DateTime.utc_now(:second)

    Repo.update_all(from(m in MeetingSchema, where: m.id == ^meeting.id),
      set: [reschedule_requested_at: requested_at]
    )

    conn = build_conn() |> api(ctx.token) |> get(booking_path(ctx, ctx.booking["id"]))
    shown = json_response(conn, 200)["data"]
    assert shown["status"] == "confirmed"
    assert shown["reschedule_requested_at"] == DateTime.to_iso8601(requested_at)

    conn = post_move(ctx, ctx.booking["id"], move_body(ctx.booking["start"]))

    assert %{"data" => %{"reschedule_requested_at" => nil, "start" => start}} =
             json_response(conn, 200)

    assert start == ctx.booking["start"]
    assert meeting_of(ctx.booking["id"]).reschedule_requested_at == nil
  end

  # -- Helpers ------------------------------------------------------------------

  defp post_move(ctx, body), do: post_move(ctx, ctx.booking["id"], body)

  defp post_move(ctx, id, body, key \\ nil) do
    build_conn()
    |> api(ctx.token)
    |> put_req_header("content-type", "application/json")
    |> put_req_header("idempotency-key", key || UUID.generate())
    |> post(move_path(ctx, id), Jason.encode!(body))
  end

  defp move_body(%{date: date}), do: move_body(start_at(date, ~T[15:00:00]))
  defp move_body(start) when is_binary(start), do: %{"start" => start, "timezone" => zone()}

  defp move_path(ctx, id), do: "/api/v1/pages/#{ctx.page.id}/bookings/#{id}/reschedule"
  defp booking_path(ctx, id), do: "/api/v1/pages/#{ctx.page.id}/bookings/#{id}"

  defp meeting_of(booking_id) do
    %RequestSchema{meeting_id: meeting_id} = Repo.get!(RequestSchema, booking_id)
    Repo.get!(MeetingSchema, meeting_id)
  end

  defp requests(operation),
    do: Repo.all(from(r in RequestSchema, where: r.operation == ^operation))
end
