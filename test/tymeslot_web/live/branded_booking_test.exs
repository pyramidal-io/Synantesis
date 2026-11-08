defmodule TymeslotWeb.BrandedBookingTest do
  @moduledoc """
  Booking through the booking page on two brands' hosts of one organiser
  (`Tymeslot.Brands`): each booking records the brand of the host it was
  made on and that brand's page, and both draw on one schedule.
  """

  # Brands are application configuration.
  use TymeslotWeb.LiveCase, async: false

  @moduletag :bookings
  @moduletag :scheduling

  import Mox
  import Tymeslot.BrandTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.BookingPages
  alias Tymeslot.Infrastructure.AvailabilityCache
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks
  alias TymeslotWeb.BookingDriver

  setup :verify_on_exit!

  @timezone "America/New_York"

  setup tags do
    Mox.set_mox_from_context(tags)
    AvailabilityCache.clear_all()
    TestMocks.setup_all_mocks()

    user = insert(:user)

    profile =
      insert(:profile, user: user, username: "riley", booking_theme: "1", timezone: @timezone)

    schedule =
      insert(:availability_schedule,
        profile: profile,
        is_default: true,
        advance_booking_days: 30,
        min_advance_hours: 0,
        buffer_before_minutes: 0,
        buffer_after_minutes: 0
      )

    Enum.each(1..7, fn day_of_week ->
      insert(:weekly_availability,
        schedule: schedule,
        day_of_week: day_of_week,
        is_available: true,
        start_time: ~T[09:00:00],
        end_time: ~T[17:00:00]
      )
    end)

    insert(:calendar_integration, user: user, is_active: true)
    type = insert(:meeting_type, user: user, name: "Intro call", duration_minutes: 30)
    acme_page = insert(:booking_page, profile: profile, slug: "acme-page")
    beta_page = insert(:booking_page, profile: profile, slug: "beta-page")
    :ok = BookingPages.set_meeting_type(acme_page, type.id, true)
    :ok = BookingPages.set_meeting_type(beta_page, type.id, true)

    configure_brands([
      "acme" |> brand(acme_page.id) |> verify(),
      "beta" |> brand(beta_page.id) |> verify()
    ])

    %{user: user, acme_page: acme_page, beta_page: beta_page}
  end

  @tag :capture_log
  test "each brand's host books its own page, under its brand", ctx do
    {:ok, view, _html} =
      live(%{ctx.conn | host: "acme.brand.test"}, ~p"/riley/acme-page?timezone=#{@timezone}")

    BookingDriver.book(view, attendee: attendee("acme-booker@example.com"))

    {:ok, view, _html} =
      live(%{ctx.conn | host: "beta.brand.test"}, ~p"/riley/beta-page?timezone=#{@timezone}")

    BookingDriver.book(view, attendee: attendee("beta-booker@example.com"))

    acme = Repo.get_by!(MeetingSchema, attendee_email: "acme-booker@example.com")
    beta = Repo.get_by!(MeetingSchema, attendee_email: "beta-booker@example.com")

    assert {acme.brand_key, acme.booking_page_id} == {"acme", ctx.acme_page.id}
    assert {beta.brand_key, beta.booking_page_id} == {"beta", ctx.beta_page.id}

    # One schedule behind both doors: the two bookings never share a time.
    refute acme.start_time == beta.start_time
  end

  defp attendee(email),
    do: %{name: "Test Attendee", email: email, message: "Looking forward to it"}
end
