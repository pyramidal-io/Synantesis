defmodule Tymeslot.Bookings.CreateBrandTest do
  @moduledoc """
  Bookings made under a branded domain (`Tymeslot.Brands`): the brand is
  stored on the booking, the booker's stored links point at the brand's
  host, and a group type, whose participants share one meeting and its one
  brand, is bookable under a brand only while the brand's page alone offers
  it.
  """

  # Brands are application configuration.
  use Tymeslot.DataCase, async: false

  @moduletag :bookings

  import Mox
  import Tymeslot.AvailabilityTestHelpers, only: [open_schedule_for: 1]
  import Tymeslot.BrandTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.BookingPages
  alias Tymeslot.Bookings.Create
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks

  setup :verify_on_exit!

  setup do
    TestMocks.setup_email_mocks()
    TestMocks.setup_calendar_mocks()

    stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end ->
      {:ok, []}
    end)

    user = insert(:user)
    profile = insert(:profile, user: user, username: "riley", timezone: "America/New_York")
    open_schedule_for(profile)
    page = insert(:booking_page, profile: profile, slug: "acme-page")
    configure_brands([brand("acme", page.id)])

    %{user: user, profile: profile, page: page}
  end

  defp params(ctx, type, overrides) do
    Map.merge(
      %{
        date: Date.add(Date.utc_today(), 3),
        time: "14:00",
        duration: "30min",
        user_timezone: "America/New_York",
        organizer_user_id: ctx.user.id,
        meeting_type_id: type.id
      },
      overrides
    )
  end

  defp under_acme(ctx), do: %{brand_key: "acme", booking_page_id: ctx.page.id}

  # `.test` is a reserved domain the booking form refuses.
  defp form(email) do
    address = String.replace(email, "@booker.test", "@example.com")
    %{"name" => "Booker", "email" => address, "message" => "Hello"}
  end

  defp listed_type(ctx, attrs) do
    type = insert(:meeting_type, [user: ctx.user, duration_minutes: 30, is_active: true] ++ attrs)
    :ok = BookingPages.set_meeting_type(ctx.page, type.id, true)
    type
  end

  test "a booking under a brand stores the brand, and its links are on the brand's host", ctx do
    type = listed_type(ctx, is_private: true)

    assert {:ok, %MeetingSchema{} = meeting} =
             Create.execute(params(ctx, type, under_acme(ctx)), form("one@booker.test"))

    meeting = Repo.reload!(meeting)
    assert meeting.brand_key == "acme"
    assert meeting.booking_page_id == ctx.page.id
    assert meeting.cancel_url == "https://acme.brand.test/riley/meeting/#{meeting.uid}/cancel"
  end

  test "a booking whose page is no longer the brand's is refused", ctx do
    type = listed_type(ctx, is_private: true)
    other = insert(:booking_page, profile: ctx.profile, slug: "other-page")

    assert {:error, :booking_failed} =
             Create.execute(
               params(ctx, type, %{brand_key: "acme", booking_page_id: other.id}),
               form("two@booker.test")
             )

    assert {:error, :booking_failed} =
             Create.execute(
               params(ctx, type, %{brand_key: "gone", booking_page_id: ctx.page.id}),
               form("three@booker.test")
             )
  end

  describe "a group type" do
    test "offered only on the brand's page seats the brand's bookers in one session", ctx do
      group = listed_type(ctx, is_private: true, max_participants: 4)

      assert {:ok, first} =
               Create.execute(params(ctx, group, under_acme(ctx)), form("first@booker.test"))

      assert {:ok, second} =
               Create.execute(params(ctx, group, under_acme(ctx)), form("second@booker.test"))

      assert first.id == second.id
      assert Repo.reload!(first).brand_key == "acme"

      # The session is the brand's: a seat booked without it is refused.
      assert {:error, :slot_taken} =
               Create.execute(params(ctx, group, %{}), form("third@booker.test"))
    end

    test "also offered elsewhere is not bookable under the brand", ctx do
      shared = listed_type(ctx, is_private: false, max_participants: 4)

      assert {:error, :meeting_type_inactive} =
               Create.execute(params(ctx, shared, under_acme(ctx)), form("four@booker.test"))

      # Unbranded booking of it goes on as before.
      assert {:ok, %MeetingSchema{brand_key: nil}} =
               Create.execute(params(ctx, shared, %{}), form("five@booker.test"))
    end

    test "with branded domains turned off, a session's brand keeps nobody out", ctx do
      group = listed_type(ctx, is_private: true, max_participants: 4)

      assert {:ok, first} =
               Create.execute(params(ctx, group, under_acme(ctx)), form("six@booker.test"))

      configure_brands([])

      assert {:ok, joined} = Create.execute(params(ctx, group, %{}), form("seven@booker.test"))
      assert joined.id == first.id
    end
  end

  test "a page a brand serves from its verified host is booked there alone", ctx do
    type = listed_type(ctx, is_private: true)
    page_only = %{booking_page_id: ctx.page.id}

    # Hostname not verified yet: the canonical host goes on serving the page.
    assert {:ok, %MeetingSchema{brand_key: nil}} =
             Create.execute(params(ctx, type, page_only), form("eight@booker.test"))

    verify(brand("acme", ctx.page.id), [:host])

    assert {:error, :booking_failed} =
             Create.execute(
               params(ctx, type, Map.put(page_only, :time, "15:00")),
               form("nine@booker.test")
             )
  end
end
