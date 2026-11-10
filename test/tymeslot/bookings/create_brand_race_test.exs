defmodule Tymeslot.Bookings.CreateBrandRaceTest do
  @moduledoc """
  Two bookers of one organiser's slot at once, each on another brand's host
  (`Tymeslot.Brands`): brands are two doors to one schedule, so the
  organiser's booking lock serialises them as it does two bookers on one
  host, and exactly one booking is made. Staged on real connections by
  `Tymeslot.Test.RaceConductor` (see its moduledoc for why the module is
  synchronous and why `on_exit` deletes what it committed).
  """

  use Tymeslot.DataCase, async: false

  @moduletag :bookings
  @moduletag :integration

  import Ecto.Query, only: [from: 2]
  import Mox
  import Tymeslot.AvailabilityTestHelpers, only: [create_always_bookable_profile: 0]
  import Tymeslot.BrandTestHelpers
  import Tymeslot.Factory
  import Tymeslot.MeetingTestHelpers, only: [build_form_data: 0, build_meeting_params: 2]
  import Tymeslot.Test.RaceConductor, only: [race: 1, unboxed: 1]

  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.BookingPages.BookingPageSchema
  alias Tymeslot.Bookings.Create
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Repo
  alias Tymeslot.Test.RaceConductor
  alias Tymeslot.TestMocks

  setup do
    TestMocks.setup_email_mocks()
    TestMocks.setup_calendar_mocks()

    stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end ->
      {:ok, []}
    end)

    %{user: user, profile: profile} = unboxed(fn -> create_always_bookable_profile() end)

    [page_a, page_b] =
      unboxed(fn ->
        [
          insert(:booking_page, profile: profile, slug: "brand-a-page"),
          insert(:booking_page, profile: profile, slug: "brand-b-page")
        ]
      end)

    last_job_id = unboxed(fn -> Repo.aggregate(Oban.Job, :max, :id) || 0 end)

    on_exit(fn ->
      unboxed(fn ->
        Repo.delete_all(from(j in Oban.Job, where: j.id > ^last_job_id))
        Repo.delete_all(from(m in MeetingSchema, where: m.organizer_user_id == ^user.id))
        Repo.delete_all(from(p in BookingPageSchema, where: p.profile_id == ^profile.id))
        Repo.delete_all(from(u in UserSchema, where: u.id == ^user.id))
      end)
    end)

    configure_brands([brand("a", page_a.id), brand("b", page_b.id)])
    RaceConductor.attach_parking()

    %{user: user, page_a: page_a, page_b: page_b}
  end

  test "the same slot booked under two brands at once: exactly one booking is made", ctx do
    params = build_meeting_params(ctx.user, %{date: Date.add(Date.utc_today(), 5), time: "14:00"})
    under_a = Map.merge(params, %{brand_key: "a", booking_page_id: ctx.page_a.id})
    under_b = Map.merge(params, %{brand_key: "b", booking_page_id: ctx.page_b.id})

    results =
      race([
        fn hold -> book(under_a, hold) end,
        fn hold -> book(under_b, hold) end
      ])

    assert [{:ok, %MeetingSchema{brand_key: winner}}] =
             Enum.filter(results, &match?({:ok, %MeetingSchema{}}, &1))

    assert winner in ["a", "b"]
    assert Enum.count(results, &(&1 == {:error, :slot_taken})) == 1

    assert unboxed(fn ->
             Repo.aggregate(
               from(m in MeetingSchema, where: m.organizer_user_id == ^ctx.user.id),
               :count
             )
           end) == 1
  end

  defp book(params, hold) do
    RaceConductor.arm(hold, RaceConductor.insert_into("meetings"))
    Create.execute(params, build_form_data())
  end
end
