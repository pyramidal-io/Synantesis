defmodule Tymeslot.Availability.MaskingOfferTest do
  @moduledoc """
  Availability masking through the offer and the submit: every way of asking
  what a masked meeting type offers answers with the same set, and a booking or
  a move onto a hidden time is refused like one the type never offered.
  """

  use Tymeslot.DataCase, async: false
  use Oban.Testing, repo: Tymeslot.Repo

  @moduletag :availability
  @moduletag :bookings

  import Mox
  import Tymeslot.AvailabilityTestHelpers
  import Tymeslot.MeetingTestHelpers

  alias Tymeslot.Availability.Masking
  alias Tymeslot.Availability.Offer
  alias Tymeslot.Availability.TimeSlots
  alias Tymeslot.Bookings.Create
  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.Infrastructure.AvailabilityCache
  alias Tymeslot.MeetingTypes
  alias Tymeslot.TestMocks

  setup :verify_on_exit!

  @timezone "Etc/UTC"
  @form_data %{"name" => "Test Attendee", "email" => "attendee@test.com", "message" => ""}

  setup do
    TestMocks.setup_all_mocks()
    TestMocks.stub_no_calendar_events()
    AvailabilityCache.clear_all()

    %{user: user, profile: profile} = create_always_bookable_profile(timezone: @timezone)

    plain = insert(:meeting_type, user: user, duration_minutes: 30)

    masked =
      insert(:meeting_type,
        user: user,
        duration_minutes: 30,
        availability_mask_percent: 50,
        availability_mask_floor: 2,
        availability_mask_seed: "test-seed"
      )

    %{user: user, profile: profile, plain: plain, masked: masked, date: next_bookable_weekday()}
  end

  defp request(profile, meeting_type),
    do: %{profile: profile, user_timezone: @timezone, meeting_type: meeting_type}

  defp slots_for_date(profile, type, date) do
    AvailabilityCache.clear_all()
    {:ok, slots} = Offer.slots_for_date(request(profile, type), Date.to_iso8601(date), 30)
    slots
  end

  defp params(user, type, date, time) do
    %{
      date: date,
      time: time,
      duration: 30,
      user_timezone: @timezone,
      organizer_user_id: user.id,
      meeting_type_id: type.id
    }
  end

  describe "the offer" do
    test "a type with masking off offers every time", ctx do
      assert length(slots_for_date(ctx.profile, ctx.plain, ctx.date)) > 40
    end

    test "a masked type offers a smaller subset of the same times", ctx do
      full = slots_for_date(ctx.profile, ctx.plain, ctx.date)
      masked = slots_for_date(ctx.profile, ctx.masked, ctx.date)

      assert masked != []
      assert length(masked) < length(full)
      assert masked -- full == []
    end

    test "a refresh shows the same times", ctx do
      first = slots_for_date(ctx.profile, ctx.masked, ctx.date)

      assert slots_for_date(ctx.profile, ctx.masked, ctx.date) == first
    end

    test "slots_for_date/3 and slots_for_range/4 answer with the same masked set", ctx do
      last = Date.add(ctx.date, 2)

      AvailabilityCache.clear_all()

      assert {:ok, range} =
               Offer.slots_for_range(request(ctx.profile, ctx.masked), ctx.date, last, 30)

      for date <- Date.range(ctx.date, last) do
        assert range[Date.to_iso8601(date)] == slots_for_date(ctx.profile, ctx.masked, date)
      end

      assert {:ok, plain_range} =
               Offer.slots_for_range(request(ctx.profile, ctx.plain), ctx.date, last, 30)

      for date <- Date.range(ctx.date, last) do
        key = Date.to_iso8601(date)
        assert length(range[key]) < length(plain_range[key])
      end
    end

    test "the range view's starts are the masked ones", ctx do
      AvailabilityCache.clear_all()

      assert {:ok, %{slots: slots, starts: starts}} =
               Offer.slots_and_busy_for_range(
                 request(ctx.profile, ctx.masked),
                 ctx.date,
                 ctx.date,
                 30
               )

      key = Date.to_iso8601(ctx.date)
      assert length(slots[key]) == length(starts[key])
    end

    test "the floor holds when most of the day is masked", ctx do
      type =
        insert(:meeting_type,
          user: ctx.user,
          duration_minutes: 30,
          availability_mask_percent: 70,
          availability_mask_floor: 24,
          availability_mask_seed: "floor-seed"
        )

      assert length(slots_for_date(ctx.profile, type, ctx.date)) >= 24
    end

    test "days_in_range/4 still lists every day that has a time", ctx do
      AvailabilityCache.clear_all()
      last = Date.add(ctx.date, 6)

      assert {:ok, plain} =
               Offer.days_in_range(request(ctx.profile, ctx.plain), ctx.date, last, 30)

      AvailabilityCache.clear_all()

      assert {:ok, masked} =
               Offer.days_in_range(request(ctx.profile, ctx.masked), ctx.date, last, 30)

      assert masked == plain
    end

    test "a group type and a fixed-dates type are never masked", ctx do
      for attrs <- [%{max_participants: 5}, %{fixed_dates: true}] do
        base = Map.merge(%{user: ctx.user, duration_minutes: 30}, attrs)
        off = insert(:meeting_type, Map.to_list(base))
        on = insert(:meeting_type, Map.to_list(Map.merge(base, %{availability_mask_percent: 60})))

        assert slots_for_date(ctx.profile, on, ctx.date) ==
                 slots_for_date(ctx.profile, off, ctx.date)
      end
    end

    test "a host's edit takes effect on the next request", ctx do
      full = slots_for_date(ctx.profile, ctx.plain, ctx.date)

      assert {:ok, updated} =
               MeetingTypes.update_meeting_type(ctx.plain, %{availability_mask_percent: 40})

      assert byte_size(updated.availability_mask_seed) > 0

      masked = slots_for_date(ctx.profile, updated, ctx.date)
      assert length(masked) < length(full)

      assert {:ok, off} =
               MeetingTypes.update_meeting_type(updated, %{availability_mask_percent: 0})

      assert slots_for_date(ctx.profile, off, ctx.date) == full
    end
  end

  describe "the booking submit" do
    setup ctx do
      full = slots_for_date(ctx.profile, ctx.plain, ctx.date)
      visible = slots_for_date(ctx.profile, ctx.masked, ctx.date)
      %{full: full, visible: visible, hidden: full -- visible}
    end

    test "refuses a hidden time like one the type never offered", ctx do
      hidden = hd(ctx.hidden)

      assert {:error, :slot_taken} =
               Create.execute(params(ctx.user, ctx.masked, ctx.date, hidden), @form_data)

      # Off the half-hour grid: the schedule check refuses it.
      assert {:error, :slot_taken} =
               Create.execute(params(ctx.user, ctx.masked, ctx.date, "10:15 AM"), @form_data)
    end

    test "refuses every hidden time of the day", ctx do
      for hidden <- Enum.take(ctx.hidden, 5) do
        assert {:error, :slot_taken} =
                 Create.execute(params(ctx.user, ctx.masked, ctx.date, hidden), @form_data)
      end
    end

    test "accepts a visible time, and keeps the other hidden times hidden", ctx do
      visible = hd(ctx.visible)

      assert {:ok, _meeting} =
               Create.execute(params(ctx.user, ctx.masked, ctx.date, visible), @form_data)

      remaining = slots_for_date(ctx.profile, ctx.masked, ctx.date)

      refute visible in remaining
      assert Enum.all?(ctx.hidden, &(&1 not in remaining))
    end

    test "books a time the type with masking off offers, hidden or not", ctx do
      hidden = hd(ctx.hidden)

      assert {:ok, _meeting} =
               Create.execute(params(ctx.user, ctx.plain, ctx.date, hidden), @form_data)
    end

    test "refuses a move onto a hidden time and allows one onto a visible time", ctx do
      meeting = insert_meeting_for_user(ctx.user, %{meeting_type_id: ctx.masked.id})

      move = fn time ->
        Reschedule.execute(
          meeting.uid,
          %{
            date: Date.to_string(ctx.date),
            time: time,
            duration: "30min",
            user_timezone: @timezone
          },
          ctx.user.id
        )
      end

      assert {:error, :slot_taken} = move.(hd(ctx.hidden))
      assert {:ok, _moved} = move.(hd(ctx.visible))
    end
  end

  test "Masking.hidden?/3 over the day's real starts agrees with what the offer lists", ctx do
    AvailabilityCache.clear_all()
    {:ok, starts} = Offer.day_starts(request(ctx.profile, ctx.masked), ctx.date, 30)
    visible = slots_for_date(ctx.profile, ctx.masked, ctx.date)

    listed =
      for start <- starts,
          not Masking.hidden?(starts, start, ctx.masked),
          do: TimeSlots.format_datetime_slot(start)

    assert listed == visible
  end
end
