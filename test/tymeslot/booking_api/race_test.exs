defmodule Tymeslot.BookingApi.RaceTest do
  @moduledoc """
  The REST booking API under real concurrency, staged on real connections
  by `Tymeslot.Test.RaceConductor` (see its moduledoc for why the module is
  synchronous and why `on_exit` deletes what it committed):

    * a booking through the API and one through the booking page, for the
      same organiser slot on two brands' pages: the organiser's booking lock
      serialises them, and exactly one booking is made;
    * two requests with one idempotency key at once: one books, the other is
      told the key is in use, and a retry afterwards replays the booking,
      with no second meeting and no second set of queued emails.
  """

  use Tymeslot.DataCase, async: false

  @moduletag :bookings
  @moduletag :integration

  import Ecto.Query, only: [from: 2]
  import Mox
  import Tymeslot.AvailabilityTestHelpers, only: [create_always_bookable_profile: 0]
  import Tymeslot.BrandTestHelpers
  import Tymeslot.Factory
  import Tymeslot.Test.RaceConductor, only: [race: 1, unboxed: 1]

  alias Ecto.UUID
  alias Tymeslot.Auth.UserSchema
  alias Tymeslot.BookingApi
  alias Tymeslot.BookingApi.BookingRequest
  alias Tymeslot.BookingApi.Bookings
  alias Tymeslot.BookingApi.CredentialSchema
  alias Tymeslot.BookingApi.RequestSchema
  alias Tymeslot.BookingPages
  alias Tymeslot.BookingPages.BookingPageSchema
  alias Tymeslot.Bookings.Create
  alias Tymeslot.Brands.VerificationSchema
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.Repo
  alias Tymeslot.Test.RaceConductor
  alias Tymeslot.TestMocks

  @zone "America/New_York"

  setup do
    TestMocks.setup_email_mocks()
    TestMocks.setup_calendar_mocks()

    stub(Tymeslot.CalendarMock, :get_events_for_range_fresh, fn _user_id, _start, _end ->
      {:ok, []}
    end)

    %{user: user, profile: profile} = unboxed(fn -> create_always_bookable_profile() end)

    {page_a, page_b, type, token} =
      unboxed(fn ->
        page_a = insert(:booking_page, profile: profile, slug: "brand-a-page")
        page_b = insert(:booking_page, profile: profile, slug: "brand-b-page")

        type =
          insert(:meeting_type,
            user: user,
            duration_minutes: 30,
            is_active: true,
            is_private: true
          )

        :ok = BookingPages.set_meeting_type(page_a, type.id, true)
        :ok = BookingPages.set_meeting_type(page_b, type.id, true)

        {:ok, _credential, token} = BookingApi.issue(page_a.id, "Race")
        {page_a, page_b, type, token}
      end)

    last_job_id = unboxed(fn -> Repo.aggregate(Oban.Job, :max, :id) || 0 end)

    on_exit(fn ->
      unboxed(fn ->
        Repo.delete_all(from(j in Oban.Job, where: j.id > ^last_job_id))
        Repo.delete_all(from(m in MeetingSchema, where: m.organizer_user_id == ^user.id))
        Repo.delete_all(from(c in CredentialSchema, where: c.user_id == ^user.id))
        Repo.delete_all(from(v in VerificationSchema, where: v.brand_key in ["a", "b"]))
        Repo.delete_all(from(t in MeetingTypeSchema, where: t.user_id == ^user.id))
        Repo.delete_all(from(p in BookingPageSchema, where: p.profile_id == ^profile.id))
        Repo.delete_all(from(u in UserSchema, where: u.id == ^user.id))
      end)
    end)

    brand_a = brand("a", page_a.id)
    brand_b = brand("b", page_b.id)
    configure_brands([brand_a, brand_b])
    unboxed(fn -> Enum.each([brand_a, brand_b], &verify/1) end)
    RaceConductor.attach_parking()

    {:ok, scope} = unboxed(fn -> BookingApi.authenticate(token) end)

    %{
      user: user,
      page_a: page_a,
      page_b: page_b,
      type: type,
      scope: scope,
      date: Date.add(Date.utc_today(), 5)
    }
  end

  defp api_request(ctx, email) do
    start =
      ctx.date
      |> DateTime.new!(~T[14:00:00], @zone)
      |> DateTime.shift_zone!("Etc/UTC")
      |> DateTime.to_iso8601()

    {:ok, request} =
      BookingRequest.parse(%{
        "meeting_type_id" => ctx.type.id,
        "start" => start,
        "timezone" => @zone,
        "attendee" => %{"name" => "API Booker", "email" => email}
      })

    request
  end

  # What the booking page on brand b's host submits for the same slot.
  defp page_booking(ctx) do
    {%{
       date: ctx.date,
       time: "2:00 PM",
       duration: 30,
       user_timezone: @zone,
       organizer_user_id: ctx.user.id,
       meeting_type_id: ctx.type.id,
       booking_page_id: ctx.page_b.id,
       brand_key: "b"
     }, %{"name" => "Page Booker", "email" => "page-booker@example.com", "message" => ""}}
  end

  defp meetings(ctx) do
    unboxed(fn ->
      Repo.all(from(m in MeetingSchema, where: m.organizer_user_id == ^ctx.user.id))
    end)
  end

  defp jobs, do: unboxed(fn -> Repo.aggregate(Oban.Job, :count) end)

  defp take_over_when_claimed(_key, 0), do: :never_claimed

  defp take_over_when_claimed(key, tries) do
    query = from(r in RequestSchema, where: r.idempotency_key == ^key)

    case Repo.update_all(query, set: [claim_token: :crypto.strong_rand_bytes(16)]) do
      {1, _rows} ->
        :taken_over

      {0, _rows} ->
        Process.sleep(10)
        take_over_when_claimed(key, tries - 1)
    end
  end

  test "the API and the booking page race for one slot on two brands: one booking is made",
       ctx do
    {params, form} = page_booking(ctx)
    request = api_request(ctx, "api-booker@example.com")

    results =
      race([
        fn hold ->
          RaceConductor.arm(hold, RaceConductor.insert_into("meetings"))
          Bookings.create(ctx.scope, UUID.generate(), request)
        end,
        fn hold ->
          RaceConductor.arm(hold, RaceConductor.insert_into("meetings"))
          Create.execute(params, form)
        end
      ])

    case results do
      [{:ok, :created, %{meeting: meeting}}, {:error, :slot_taken}] ->
        assert meeting.brand_key == "a"

      [{:error, {:slot_unavailable, :taken}}, {:ok, %MeetingSchema{brand_key: "b"}}] ->
        # The API's refused request gave its key back.
        assert unboxed(fn -> Repo.aggregate(RequestSchema, :count) end) == 0

      other ->
        flunk("expected exactly one booking, got #{inspect(other)}")
    end

    assert [_one] = meetings(ctx)
  end

  test "two requests with one key at once book once, and a retry replays the booking", ctx do
    request = api_request(ctx, "same-key@example.com")
    key = UUID.generate()
    jobs_before = jobs()

    results =
      race([
        fn hold ->
          RaceConductor.arm(hold, RaceConductor.insert_into("meetings"))
          Bookings.create(ctx.scope, key, request)
        end,
        fn hold ->
          RaceConductor.arm(hold, RaceConductor.insert_into("meetings"))
          Bookings.create(ctx.scope, key, request)
        end
      ])

    assert [{:ok, :created, %{id: id, meeting: meeting}}] =
             Enum.filter(results, &match?({:ok, :created, _booking}, &1))

    # The winner parked mid-booking, holding the key, so the other request
    # found it held and booked nothing.
    assert [{:error, {:idempotency_key_in_use, _seconds}}] =
             results -- [{:ok, :created, %{id: id, meeting: meeting}}]

    jobs_after_booking = jobs()
    assert jobs_after_booking > jobs_before

    # The client retries after its timeout: the booking comes back.
    assert {:ok, :replayed, %{id: ^id, meeting: replayed}} =
             unboxed(fn -> Bookings.create(ctx.scope, key, request) end)

    assert replayed.id == meeting.id
    assert [_one] = meetings(ctx)
    assert jobs() == jobs_after_booking

    assert %RequestSchema{state: :completed, meeting_id: meeting_id} =
             unboxed(fn -> Repo.get!(RequestSchema, id) end)

    assert meeting_id == meeting.id
  end

  test "a request whose claim was taken over mid-booking rolls its booking back", ctx do
    request = api_request(ctx, "taken-over@example.com")
    key = UUID.generate()

    results =
      race([
        fn hold ->
          RaceConductor.arm(hold, RaceConductor.insert_into("meetings"))

          # While this request books, its lease runs out and another request
          # takes the key over (`Idempotency.claim/4` after a crash).
          result = Bookings.create(ctx.scope, key, request)
          {:first, result}
        end,
        fn _hold ->
          # Any time between the first request's claim and its completion.
          take_over_when_claimed(key, 200)
        end
      ])

    assert [{:first, {:error, {:idempotency_key_in_use, _seconds}}}, :taken_over] = results
    assert meetings(ctx) == []
  end
end
