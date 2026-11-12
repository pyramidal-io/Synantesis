defmodule TymeslotWeb.Live.Scheduling.AvailabilityMaskingPageTest do
  @moduledoc """
  Availability masking on the public booking page and in its embed. An embed
  is the same LiveView opened with `?embed=1` from an allow-listed origin, so
  both are driven through `live/2` on the page's own route, on the fixture
  theme (`test/support/fixture_theme/`) whose schedule step renders the shared
  `WeekGrid`. As in `WeekSlotsFlowTest`, LiveViewTest runs no bindings, so the
  test sends `load_week` as the grid's `phx-mounted` binding would.

  The times the grid lists for a day are compared with
  `Offer.slots_for_date/3` for the masked type and with the unmasked day: a
  hidden time's label is absent from the page and from the embed.
  """

  use TymeslotWeb.LiveCase, async: false

  @moduletag :scheduling
  @moduletag :themes
  @moduletag :integration
  @moduletag :availability

  import Mox
  import Tymeslot.BookingTestHelpers, only: [seed_booking_account: 3]

  alias Ecto.Changeset
  alias Plug.Conn
  alias Tymeslot.Availability.Offer
  alias Tymeslot.CalendarMock
  alias Tymeslot.Infrastructure.AvailabilityCache
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.Profiles.ProfileSchema
  alias Tymeslot.Repo
  alias Tymeslot.TestMocks

  @fixture_theme_id "99"
  @timezone "Etc/UTC"

  setup :verify_on_exit!

  setup tags do
    Mox.set_mox_from_context(tags)
    TestMocks.setup_subscription_mocks()
    AvailabilityCache.clear_all()

    CalendarMock
    |> stub(:get_events_for_range_fresh, fn _user_id, _start, _end -> {:ok, []} end)
    |> stub(:get_booking_integration_info, fn _user_id -> {:error, :no_integration} end)

    :ok
  end

  describe "the booking page" do
    test "lists the masked set for a day, without the hidden times", %{conn: conn} do
      %{view: view, type: type, profile: profile} = open_schedule(conn, "mask-page", :page)
      load_week(view)

      day = day_of(view)
      shown = shown_times(view, day)
      full = unmasked(profile, type, day)

      assert shown == offered(profile, type, day)
      assert shown != []
      assert length(shown) < length(full)

      for hidden <- full -- shown do
        refute hidden in shown
        refute has_element?(view, slot(day, hidden))
      end
    end

    test "shows the same times again after a reload", %{conn: conn} do
      %{view: view, profile: profile} = first = open_schedule(conn, "mask-reload", :page)
      load_week(view)
      day = day_of(view)
      shown = shown_times(view, day)

      AvailabilityCache.clear_all()

      %{view: again} = open_schedule(build_conn(), profile, first.type, :page)
      load_week(again)

      assert shown_times(again, day) == shown
    end
  end

  describe "the embed" do
    test "lists the same masked set as the page", %{conn: conn} do
      %{view: view, profile: profile, type: type} =
        page = open_schedule(conn, "mask-embed", :page)

      load_week(view)
      day = day_of(view)
      on_page = shown_times(view, day)

      %{view: embed} = open_schedule(build_conn(), profile, page.type, :embed)
      assert :sys.get_state(embed.pid).socket.assigns[:embedded] == true
      load_week(embed)

      in_embed = shown_times(embed, day)

      assert in_embed == on_page
      assert in_embed == offered(profile, type, day)
      assert length(in_embed) < length(unmasked(profile, type, day))

      for hidden <- unmasked(profile, type, day) -- in_embed do
        refute has_element?(embed, slot(day, hidden))
      end
    end
  end

  # A week lies wholly after today and inside the host's 30-day window.
  defp linked_day, do: Date.add(Date.utc_today(), 9)

  defp open_schedule(conn, username, mode) do
    %{profile: profile} = seed_booking_account(@fixture_theme_id, username, @timezone)

    type =
      MeetingTypeSchema
      |> Repo.get_by!(user_id: profile.user_id)
      |> Changeset.change(%{
        availability_mask_percent: 50,
        availability_mask_floor: 3,
        availability_mask_seed: "page-seed"
      })
      |> Repo.update!()

    profile =
      profile
      |> Changeset.change(%{allowed_embed_domains: ["embedder.test"]})
      |> Repo.update!()

    Map.put(open_schedule(conn, profile, type, mode), :type, type)
  end

  defp open_schedule(conn, %ProfileSchema{} = profile, type, mode) do
    query =
      %{"timezone" => @timezone, "date" => Date.to_iso8601(linked_day())}
      |> then(fn query -> if mode == :embed, do: Map.put(query, "embed", "1"), else: query end)
      |> URI.encode_query()

    conn =
      if mode == :embed,
        do: Conn.put_req_header(conn, "referer", "https://embedder.test/page"),
        else: conn

    {:ok, view, _html} = live(conn, "/#{profile.username}?#{query}")

    view |> element("[data-testid='duration-option']") |> render_click()
    view |> element("[data-testid='next-step']") |> render_click()

    %{view: view, profile: profile, type: type}
  end

  # What the grid's phx-mounted binding sends in a browser.
  defp load_week(view) do
    view |> with_target("[data-testid='fixture-schedule']") |> render_click("load_week", %{})
    render_async(view)
  end

  defp day_of(view) do
    week_start =
      view
      |> render()
      |> Floki.parse_document!()
      |> Floki.attribute("[data-testid='week-grid']", "data-week-start")
      |> List.first()
      |> Date.from_iso8601!()

    Date.to_iso8601(Date.add(week_start, 2))
  end

  defp shown_times(view, day) do
    view
    |> render()
    |> Floki.parse_document!()
    |> Floki.find("[data-testid='week-slot'][data-date='#{day}']")
    |> Enum.map(&(&1 |> Floki.attribute("data-time") |> List.first()))
  end

  defp slot(day, time), do: "[data-testid='week-slot'][data-date='#{day}'][data-time='#{time}']"

  defp offered(profile, type, day) do
    AvailabilityCache.clear_all()
    request = %{profile: profile, user_timezone: @timezone, meeting_type: type}
    {:ok, slots} = Offer.slots_for_date(request, day, type.duration_minutes)
    slots
  end

  defp unmasked(profile, type, day) do
    offered(profile, %{type | availability_mask_percent: 0}, day)
  end
end
