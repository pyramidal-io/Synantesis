defmodule TymeslotWeb.BookingApi.CatalogTest do
  @moduledoc """
  What the REST booking API shows of a page before a booking
  (docs/BOOKING_API.md): its meeting types and what each one asks for, and
  a bounded range of free times as UTC instants that book back to
  themselves, across a clock change too.

  Synchronous: brands and the API's on/off switch are application
  configuration.
  """
  use TymeslotWeb.ConnCase, async: false

  @moduletag :bookings

  import Mox
  import Tymeslot.Factory
  import TymeslotWeb.BookingApiTestHelpers

  alias Tymeslot.BookingApi.Slots
  alias Tymeslot.CustomFields.FieldDefinition
  alias Tymeslot.MeetingTypes.LocationOption

  setup :verify_on_exit!
  setup :setup_booking_api

  describe "meeting types" do
    test "lists the page's types with what a booking of each needs", ctx do
      question = %FieldDefinition{
        id: "q-topic",
        type: "short_text",
        label: "Topic",
        required: true,
        position: 0
      }

      phone = %LocationOption{
        id: "loc-phone",
        kind: :phone,
        label: "Phone call",
        collect_from_guest: true,
        position: 0
      }

      asking =
        listed_type(ctx.page, ctx.user,
          name: "Asks things",
          custom_fields: [question],
          locations: [phone],
          requires_approval: true,
          allow_guests: true,
          max_guests_per_booking: 2,
          extra_lengths_minutes: [60]
        )

      group = listed_type(ctx.page, ctx.user, name: "Workshop", max_participants: 5)
      _unlisted = insert(:meeting_type, user: ctx.user, is_active: true, name: "Not on page")

      body =
        ctx.conn
        |> api(ctx.token)
        |> get("/api/v1/pages/#{ctx.page.id}/meeting-types")
        |> json_response(200)

      by_id = Map.new(body["data"], &{&1["id"], &1})
      assert Enum.sort(Map.keys(by_id)) == Enum.sort([ctx.type.id, asking.id, group.id])

      assert %{"bookable" => true, "unsupported_reason" => nil} = by_id[ctx.type.id]

      described = by_id[asking.id]
      assert described["requires_approval"]
      assert described["durations"] == [30, 60]
      assert described["guests"] == %{"allowed" => true, "max" => 2}

      assert [%{"id" => "loc-phone", "kind" => "phone", "asks_for_phone" => true}] =
               described["locations"]

      assert [%{"id" => "q-topic", "type" => "short_text", "required" => true}] =
               described["questions"]

      assert %{"bookable" => false, "unsupported_reason" => "group"} = by_id[group.id]
    end
  end

  describe "availability" do
    test "lists free times as UTC instants", ctx do
      date = Date.to_iso8601(ctx.date)
      conn = availability(ctx, ctx.type.id, %{from: date, to: date, timezone: zone()})

      assert %{"data" => data} = json_response(conn, 200)
      assert data["duration_minutes"] == 30
      starts = Enum.map(data["slots"], & &1["start"])
      assert start_at(ctx.date, ~T[14:00:00]) in starts
      assert starts == Enum.sort(starts)

      assert Enum.all?(data["slots"], fn slot ->
               {:ok, start, 0} = DateTime.from_iso8601(slot["start"])
               {:ok, finish, 0} = DateTime.from_iso8601(slot["end"])
               DateTime.diff(finish, start, :minute) == 30
             end)
    end

    test "leaves out a time already booked", ctx do
      assert ctx.conn |> post_booking(ctx, booking_body(ctx)) |> json_response(201)

      date = Date.to_iso8601(ctx.date)
      conn = availability(ctx, ctx.type.id, %{from: date, to: date, timezone: zone()})

      starts = Enum.map(json_response(conn, 200)["data"]["slots"], & &1["start"])
      refute start_at(ctx.date, ~T[14:00:00]) in starts
    end

    test "bounds the range and checks the query", ctx do
      from = Date.to_iso8601(ctx.date)
      too_far = Date.to_iso8601(Date.add(ctx.date, 31))
      before = Date.to_iso8601(Date.add(ctx.date, -1))

      conn = availability(ctx, ctx.type.id, %{from: from, to: too_far, timezone: zone()})

      assert %{"error" => %{"code" => "validation_failed", "details" => %{"to" => _messages}}} =
               json_response(conn, 422)

      conn = availability(ctx, ctx.type.id, %{from: from, to: before, timezone: zone()})
      assert error_code(conn, 422) == "validation_failed"

      conn = availability(ctx, ctx.type.id, %{from: from, to: from, timezone: "Mars/Olympus"})
      assert %{"error" => %{"details" => %{"timezone" => _messages}}} = json_response(conn, 422)

      conn =
        availability(ctx, ctx.type.id, %{
          from: from,
          to: from,
          timezone: zone(),
          duration_minutes: 45
        })

      assert %{"error" => %{"details" => %{"duration_minutes" => _messages}}} =
               json_response(conn, 422)
    end

    test "has its own per-credential budget, since each range reads the calendars", ctx do
      date = Date.to_iso8601(ctx.date)
      query = %{from: date, to: date, timezone: zone()}

      for _request <- 1..20 do
        assert json_response(availability(ctx, ctx.type.id, query), 200)
      end

      conn = availability(ctx, ctx.type.id, query)
      assert error_code(conn, 429) == "rate_limited"
      assert get_resp_header(conn, "retry-after") == ["60"]

      # The credential's other requests are not held up by it.
      assert ctx.conn
             |> api(ctx.token)
             |> get("/api/v1/pages/#{ctx.page.id}/meeting-types")
             |> json_response(200)
    end

    test "answers only for the page's own supported types", ctx do
      date = Date.to_iso8601(ctx.date)
      foreign = insert(:meeting_type, is_active: true)
      not_listed = insert(:meeting_type, user: ctx.user, is_active: true)
      group = listed_type(ctx.page, ctx.user, max_participants: 4)

      for id <- [foreign.id, not_listed.id, "nope"] do
        conn = availability(ctx, id, %{from: date, to: date, timezone: zone()})
        assert error_code(conn, 404) == "not_found"
      end

      conn = availability(ctx, group.id, %{from: date, to: date, timezone: zone()})

      assert %{
               "error" => %{
                 "code" => "unsupported_meeting_type",
                 "details" => %{"reason" => "group"}
               }
             } = json_response(conn, 422)
    end

    test "across the spring-forward gap, every listed time books back to itself", ctx do
      type = listed_type(ctx.page, ctx.user, advance_booking_days: 365)
      # The next day whose 02:30 does not exist in New York.
      {gap_day, _before, _after} = next_transition(:gap, ~T[02:30:00])

      conn =
        availability(ctx, type.id, %{
          from: Date.to_iso8601(gap_day),
          to: Date.to_iso8601(gap_day),
          timezone: zone()
        })

      starts =
        for %{"start" => start} <- json_response(conn, 200)["data"]["slots"] do
          {:ok, instant, 0} = DateTime.from_iso8601(start)
          instant
        end

      assert starts != []
      assert starts == Enum.uniq(starts)

      assert Enum.all?(starts, fn start ->
               match?({:ok, _date, _label}, Slots.local_slot(start, zone()))
             end)
    end
  end
end
