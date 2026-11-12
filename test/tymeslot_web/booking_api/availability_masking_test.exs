defmodule TymeslotWeb.BookingApi.AvailabilityMaskingTest do
  @moduledoc """
  Availability masking through the REST booking API: the availability route
  lists exactly the masked set (the one `Offer.slots_for_range/4` gives, a
  strict subset of what the same type lists with masking off, and the same on
  every call), and a booking onto a hidden time is refused with the answer of
  a time already booked (409 `slot_unavailable`).

  Synchronous: brands and the API's on/off switch are application
  configuration.
  """
  use TymeslotWeb.ConnCase, async: false

  @moduletag :bookings
  @moduletag :availability

  import Mox
  import TymeslotWeb.BookingApiTestHelpers

  alias Tymeslot.Availability.Offer
  alias Tymeslot.BookingApi.Slots
  alias Tymeslot.Infrastructure.AvailabilityCache

  setup :verify_on_exit!
  setup :setup_booking_api

  setup ctx do
    plain = listed_type(ctx.page, ctx.user, name: "Plain call")

    masked =
      listed_type(ctx.page, ctx.user,
        name: "Masked call",
        availability_mask_percent: 50,
        availability_mask_floor: 3,
        availability_mask_seed: "rest-seed"
      )

    %{plain: plain, masked: masked}
  end

  defp starts(conn, ctx, type) do
    AvailabilityCache.clear_all()
    date = Date.to_iso8601(ctx.date)
    conn = availability(%{ctx | conn: conn}, type.id, %{from: date, to: date, timezone: zone()})

    conn |> json_response(200) |> get_in(["data", "slots"]) |> Enum.map(& &1["start"])
  end

  # What the booking page's own pipeline offers for the type on the date,
  # as the instants the API writes.
  defp offered(ctx, type) do
    AvailabilityCache.clear_all()
    request = %{profile: ctx.profile, user_timezone: zone(), meeting_type: type}
    {:ok, labels} = Offer.slots_for_date(request, Date.to_iso8601(ctx.date), 30)

    for label <- labels do
      {:ok, start} = Slots.instant(ctx.date, label, zone())
      DateTime.to_iso8601(start)
    end
  end

  describe "the availability route" do
    test "lists exactly the masked set, a strict subset of the unmasked one", ctx do
      full = starts(ctx.conn, ctx, ctx.plain)
      masked = starts(build_conn(), ctx, ctx.masked)

      assert masked != []
      assert length(masked) < length(full)
      assert masked -- full == []
      assert masked == Enum.sort(masked)
      assert masked == Enum.sort(offered(ctx, ctx.masked))
    end

    test "answers the same on a second call", ctx do
      first = starts(ctx.conn, ctx, ctx.masked)

      assert starts(build_conn(), ctx, ctx.masked) == first
    end

    test "masks every day of a range alike", ctx do
      last = Date.add(ctx.date, 2)

      AvailabilityCache.clear_all()

      conn =
        availability(ctx, ctx.masked.id, %{
          from: Date.to_iso8601(ctx.date),
          to: Date.to_iso8601(last),
          timezone: zone()
        })

      listed = conn |> json_response(200) |> get_in(["data", "slots"]) |> Enum.map(& &1["start"])

      AvailabilityCache.clear_all()
      request = %{profile: ctx.profile, user_timezone: zone(), meeting_type: ctx.masked}
      {:ok, days} = Offer.slots_for_range(request, ctx.date, last, 30)

      expected =
        for {date, labels} <- days, label <- labels do
          {:ok, start} = Slots.instant(Date.from_iso8601!(date), label, zone())
          DateTime.to_iso8601(start)
        end

      assert listed == Enum.sort(expected)
    end
  end

  describe "booking through the API" do
    setup ctx do
      full = starts(ctx.conn, ctx, ctx.plain)
      visible = starts(build_conn(), ctx, ctx.masked)
      %{hidden: full -- visible, visible: visible}
    end

    test "a hidden time is refused with the answer of a time already booked", ctx do
      booked = hd(ctx.visible)

      conn =
        post_booking(
          build_conn(),
          ctx,
          booking_body(ctx, %{"meeting_type_id" => ctx.masked.id, "start" => booked})
        )

      assert json_response(conn, 201)

      conn =
        post_booking(
          build_conn(),
          ctx,
          booking_body(ctx, %{"meeting_type_id" => ctx.masked.id, "start" => booked})
        )

      assert %{"error" => %{"code" => "slot_unavailable"}} = taken = json_response(conn, 409)

      conn =
        post_booking(
          build_conn(),
          ctx,
          booking_body(ctx, %{"meeting_type_id" => ctx.masked.id, "start" => hd(ctx.hidden)})
        )

      assert json_response(conn, 409) == taken
      assert meetings_of(ctx.user.id) == 1
    end

    test "every hidden time is refused, none booked", ctx do
      for hidden <- Enum.take(ctx.hidden, 5) do
        conn =
          post_booking(
            build_conn(),
            ctx,
            booking_body(ctx, %{"meeting_type_id" => ctx.masked.id, "start" => hidden})
          )

        assert error_code(conn, 409) == "slot_unavailable"
      end

      assert meetings_of(ctx.user.id) == 0
    end

    test "the same time books on the type with masking off", ctx do
      conn =
        post_booking(
          build_conn(),
          ctx,
          booking_body(ctx, %{"meeting_type_id" => ctx.plain.id, "start" => hd(ctx.hidden)})
        )

      assert %{"data" => %{"status" => "confirmed"}} = json_response(conn, 201)
    end

    test "a visible time books", ctx do
      visible = hd(ctx.visible)

      conn =
        post_booking(
          build_conn(),
          ctx,
          booking_body(ctx, %{"meeting_type_id" => ctx.masked.id, "start" => visible})
        )

      assert %{"data" => %{"status" => "confirmed", "start" => ^visible}} =
               json_response(conn, 201)

      assert meetings_of(ctx.user.id) == 1
    end
  end
end
