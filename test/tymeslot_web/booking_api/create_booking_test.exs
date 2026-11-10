defmodule TymeslotWeb.BookingApi.CreateBookingTest do
  @moduledoc """
  Creating a booking through the REST booking API (docs/BOOKING_API.md):
  confirmed and held-for-approval bookings, the 409s of a time that cannot
  be booked (taken, off the grid, the second pass through a repeated hour),
  and the server-side checks of the request, its answers, location, length,
  guests and meeting type.

  Synchronous: brands and the API's on/off switch are application
  configuration.
  """
  use TymeslotWeb.ConnCase, async: false

  @moduletag :bookings

  import Ecto.Query, only: [from: 2]
  import Mox
  import Tymeslot.Factory
  import TymeslotWeb.BookingApiTestHelpers

  alias Ecto.UUID
  alias Tymeslot.BookingApi.RequestSchema
  alias Tymeslot.Bookings.Create
  alias Tymeslot.CustomFields.FieldDefinition
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.MeetingTypes.LocationOption
  alias Tymeslot.Repo

  setup :verify_on_exit!
  setup :setup_booking_api

  test "books a confirmed meeting and returns its status and links", ctx do
    jobs_before = job_count()
    conn = post_booking(ctx.conn, ctx, booking_body(ctx))

    assert %{"data" => data} = json_response(conn, 201)
    assert get_resp_header(conn, "idempotent-replayed") == ["false"]

    assert get_resp_header(conn, "location") == [
             "/api/v1/pages/#{ctx.page.id}/bookings/#{data["id"]}"
           ]

    assert data["status"] == "confirmed"
    assert data["approval"] == nil
    assert data["start"] == start_at(ctx.date, ~T[14:00:00])
    assert data["timezone"] == zone()
    assert data["meeting_type"] == %{"id" => ctx.type.id, "name" => "Intro call"}

    meeting = Repo.one!(from(m in MeetingSchema, where: m.organizer_user_id == ^ctx.user.id))
    assert meeting.booking_page_id == ctx.page.id
    assert meeting.brand_key == nil
    refute data["id"] == meeting.uid
    refute Map.has_key?(data, "attendee")

    assert data["links"]["cancel"] =~ "/riley/meeting/#{meeting.uid}/cancel"
    assert data["links"]["calendar"] =~ "/riley/meeting/#{meeting.uid}/calendar.ics"

    # The booking set off its emails, reminders and calendar work, as a
    # booking on the page does.
    assert job_count() > jobs_before

    assert %RequestSchema{state: :completed, meeting_id: meeting_id} =
             Repo.get!(RequestSchema, data["id"])

    assert meeting_id == meeting.id
  end

  test "a type that needs the host's approval is booked as a held request", ctx do
    type = listed_type(ctx.page, ctx.user, requires_approval: true, approval_window_hours: 24)

    conn = post_booking(ctx.conn, ctx, booking_body(ctx, %{"meeting_type_id" => type.id}))

    assert %{"data" => %{"status" => "awaiting_approval", "approval" => approval}} =
             json_response(conn, 201)

    assert {:ok, _requested, 0} = DateTime.from_iso8601(approval["requested_at"])
    assert {:ok, _deadline, 0} = DateTime.from_iso8601(approval["deadline_at"])
  end

  describe "a time that cannot be booked" do
    test "a slot already taken is a 409, and the key stays free for a retry", ctx do
      {:ok, _taken} =
        Create.execute(
          %{
            date: ctx.date,
            time: "14:00",
            duration: 30,
            user_timezone: zone(),
            organizer_user_id: ctx.user.id,
            meeting_type_id: ctx.type.id,
            booking_page_id: ctx.page.id
          },
          %{"name" => "Browser Booker", "email" => "browser@example.com", "message" => ""}
        )

      body = booking_body(ctx)
      key = UUID.generate()

      conn = post_booking(ctx.conn, ctx, body, key)

      assert %{"error" => %{"code" => "slot_unavailable", "details" => %{"reason" => "taken"}}} =
               json_response(conn, 409)

      conn = post_booking(build_conn(), ctx, body, key)
      assert error_code(conn, 409) == "slot_unavailable"
      assert Repo.aggregate(RequestSchema, :count) == 0
      assert meetings_of(ctx.user.id) == 1
    end

    test "a time no listed slot starts at is a 409", ctx do
      off_grid = start_at(ctx.date, ~T[14:00:30])
      conn = post_booking(ctx.conn, ctx, booking_body(ctx, %{"start" => off_grid}))

      assert %{
               "error" => %{
                 "code" => "slot_unavailable",
                 "details" => %{"reason" => "not_offered"}
               }
             } = json_response(conn, 409)
    end

    test "the second pass through a repeated hour is refused, the first is booked", ctx do
      type = listed_type(ctx.page, ctx.user, advance_booking_days: 365)
      # The next day whose 01:30 happens twice in New York: EDT, then EST.
      {_day, first_pass, second_pass} = next_transition(:ambiguous, ~T[01:30:00])
      first = first_pass |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_iso8601()
      second = second_pass |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_iso8601()

      body = booking_body(ctx, %{"meeting_type_id" => type.id, "start" => second})
      conn = post_booking(ctx.conn, ctx, body)

      assert %{"error" => %{"details" => %{"reason" => "not_offered"}}} = json_response(conn, 409)

      body = booking_body(ctx, %{"meeting_type_id" => type.id, "start" => first})
      conn = post_booking(build_conn(), ctx, body)

      assert %{"data" => %{"start" => ^first}} = json_response(conn, 201)
    end
  end

  describe "server-side checks" do
    test "checks the request's shape and the booker's fields", ctx do
      body =
        ctx
        |> booking_body(%{"attendee" => %{"name" => "Ada", "email" => "not-an-email"}})
        |> Map.put("colour", "blue")
        |> Map.delete("timezone")

      conn = post_booking(ctx.conn, ctx, body)

      assert %{"error" => %{"code" => "validation_failed", "details" => details}} =
               json_response(conn, 422)

      assert Map.has_key?(details, "attendee.email")
      assert details["colour"] == ["is not a known field"]
      assert details["timezone"] == ["is required"]
    end

    test "required questions must be answered, and only the type's own", ctx do
      question = %FieldDefinition{id: "q-goal", type: "short_text", label: "Goal", required: true}
      type = listed_type(ctx.page, ctx.user, custom_fields: [question])
      base = booking_body(ctx, %{"meeting_type_id" => type.id})

      conn = post_booking(ctx.conn, ctx, base)

      assert %{"error" => %{"details" => %{"answers.q-goal" => _messages}}} =
               json_response(conn, 422)

      unknown = Map.put(base, "answers", %{"q-goal" => "Ship it", "q-x" => "?"})
      conn = post_booking(build_conn(), ctx, unknown)

      assert %{"error" => %{"details" => %{"answers.q-x" => _messages}}} =
               json_response(conn, 422)

      conn = post_booking(build_conn(), ctx, Map.put(base, "answers", %{"q-goal" => "Ship it"}))
      assert json_response(conn, 201)

      meeting = Repo.one!(from(m in MeetingSchema, where: m.meeting_type_id == ^type.id))
      assert meeting.custom_field_answers == %{"q-goal" => "Ship it"}
      assert [%{"id" => "q-goal"}] = meeting.custom_fields_snapshot
    end

    test "the location, length and guests must be ones the type offers", ctx do
      phone = %LocationOption{
        id: "loc-phone",
        kind: :phone,
        label: "Call",
        collect_from_guest: true
      }

      custom = %LocationOption{
        id: "loc-office",
        kind: :custom,
        label: "Office",
        details: "HQ",
        position: 1
      }

      type =
        listed_type(ctx.page, ctx.user, locations: [phone, custom], extra_lengths_minutes: [60])

      base = booking_body(ctx, %{"meeting_type_id" => type.id})

      for {overrides, field} <- [
            {%{}, "location.option_id"},
            {%{"location" => %{"option_id" => "loc-mars"}}, "location.option_id"},
            {%{"location" => %{"option_id" => "loc-phone"}}, "location.phone"},
            {%{"location" => %{"option_id" => "loc-office", "phone" => "+15550100"}},
             "location.phone"},
            {%{"location" => %{"option_id" => "loc-office"}, "duration_minutes" => 45},
             "duration_minutes"},
            {%{"location" => %{"option_id" => "loc-office"}, "guests" => ["g@example.com"]},
             "guests"}
          ] do
        conn = post_booking(build_conn(), ctx, Map.merge(base, overrides))

        assert %{"error" => %{"code" => "validation_failed", "details" => details}} =
                 json_response(conn, 422),
               "expected #{field} to be refused for #{inspect(overrides)}"

        assert Map.has_key?(details, field), "expected #{field} in #{inspect(details)}"
      end

      ok =
        Map.merge(base, %{
          "location" => %{"option_id" => "loc-phone", "phone" => "+1 212 555 0100"},
          "duration_minutes" => 60
        })

      assert %{"data" => %{"duration_minutes" => 60, "location" => %{"kind" => "phone"}}} =
               json_response(post_booking(build_conn(), ctx, ok), 201)
    end

    test "a group type is listed but not booked", ctx do
      group = listed_type(ctx.page, ctx.user, max_participants: 4)
      conn = post_booking(ctx.conn, ctx, booking_body(ctx, %{"meeting_type_id" => group.id}))

      assert %{
               "error" => %{
                 "code" => "unsupported_meeting_type",
                 "details" => %{"reason" => "group"}
               }
             } = json_response(conn, 422)

      assert meetings_of(ctx.user.id) == 0
    end

    test "a meeting type of another page or owner is not found", ctx do
      foreign = insert(:meeting_type, is_active: true)
      conn = post_booking(ctx.conn, ctx, booking_body(ctx, %{"meeting_type_id" => foreign.id}))
      assert error_code(conn, 404) == "not_found"
    end
  end

  describe "the request itself" do
    test "a body that is not valid JSON gets the API's error shape", ctx do
      {status, _headers, body} =
        assert_error_sent(400, fn ->
          ctx.conn
          |> api(ctx.token)
          |> put_req_header("accept", "application/json")
          |> put_req_header("content-type", "application/json")
          |> put_req_header("idempotency-key", "k")
          |> post("/api/v1/pages/#{ctx.page.id}/bookings", "{not json")
        end)

      assert status == 400
      assert %{"error" => %{"code" => "bad_request"}} = Jason.decode!(body)
    end

    test "a body that is a JSON array is refused", ctx do
      conn = post_booking(ctx.conn, ctx, [booking_body(ctx)])
      assert %{"error" => %{"details" => %{"" => _messages}}} = json_response(conn, 422)
    end

    test "needs a JSON body and an idempotency key", ctx do
      body = Jason.encode!(booking_body(ctx))
      path = "/api/v1/pages/#{ctx.page.id}/bookings"

      conn =
        ctx.conn
        |> api(ctx.token)
        |> put_req_header("content-type", "application/json")
        |> post(path, body)

      assert error_code(conn, 400) == "idempotency_key_required"

      conn =
        build_conn()
        |> api(ctx.token)
        |> put_req_header("content-type", "application/json")
        |> put_req_header("idempotency-key", "has spaces")
        |> post(path, body)

      assert error_code(conn, 400) == "invalid_idempotency_key"

      conn =
        build_conn()
        |> api(ctx.token)
        |> put_req_header("idempotency-key", "k1")
        |> post(path, booking_body(ctx))

      assert error_code(conn, 415) == "unsupported_media_type"
    end
  end
end
