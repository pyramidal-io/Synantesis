defmodule TymeslotWeb.Dashboard.MeetingTypeFormAvailabilityMaskingTest do
  @moduledoc """
  Round-trips the availability masking controls through the real edit form: the
  share and the floor persist, an out-of-range value is refused and not saved,
  and turning masking on gives the type its secret seed.
  """

  use TymeslotWeb.LiveCase, async: true

  @moduletag :meeting_types
  @moduletag :live

  import Tymeslot.DashboardTestHelpers
  import Tymeslot.Factory

  alias Tymeslot.MeetingTypes

  setup :setup_dashboard_user

  defp open_edit_form(view, meeting_type) do
    view
    |> element("[phx-click='edit_type'][phx-value-id='#{meeting_type.id}']")
    |> render_click()
  end

  defp change(view, field, value) do
    view
    |> element(~s|input[name="meeting_type[#{field}]"]|)
    |> render_change(%{"meeting_type" => %{field => value}})
  end

  defp input_value(html, field) do
    html
    |> Floki.parse_document!()
    |> Floki.find(~s|input[name="meeting_type[#{field}]"]|)
    |> Floki.attribute("value")
    |> List.first()
  end

  test "the controls render with masking off", %{conn: conn, user: user} do
    meeting_type = insert(:meeting_type, user: user)

    {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")
    html = open_edit_form(view, meeting_type)

    assert input_value(html, "availability_mask_percent") == "0"
    assert input_value(html, "availability_mask_floor") == "1"
  end

  test "a share persists, gets a seed, and shows again on re-opening",
       %{conn: conn, user: user} do
    meeting_type = insert(:meeting_type, user: user)

    {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")
    open_edit_form(view, meeting_type)

    change(view, "availability_mask_percent", "35")
    change(view, "availability_mask_floor", "3")

    updated = MeetingTypes.get_meeting_type(meeting_type.id, user.id)
    assert updated.availability_mask_percent == 35
    assert updated.availability_mask_floor == 3
    assert byte_size(updated.availability_mask_seed) > 0

    view |> element("button", "Done") |> render_click()
    html = open_edit_form(view, meeting_type)

    assert input_value(html, "availability_mask_percent") == "35"
    assert input_value(html, "availability_mask_floor") == "3"
  end

  test "a blank share turns masking off and keeps the seed", %{conn: conn, user: user} do
    meeting_type =
      insert(:meeting_type,
        user: user,
        availability_mask_percent: 30,
        availability_mask_seed: "kept-seed"
      )

    {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")
    open_edit_form(view, meeting_type)

    change(view, "availability_mask_percent", "")

    updated = MeetingTypes.get_meeting_type(meeting_type.id, user.id)
    assert updated.availability_mask_percent == 0
    assert updated.availability_mask_seed == "kept-seed"
  end

  test "an out-of-range share is refused and not saved", %{conn: conn, user: user} do
    meeting_type = insert(:meeting_type, user: user, availability_mask_percent: 20)

    {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")
    open_edit_form(view, meeting_type)

    change(view, "availability_mask_percent", "95")

    assert MeetingTypes.get_meeting_type(meeting_type.id, user.id).availability_mask_percent == 20
  end

  test "the controls are not offered on a group type", %{conn: conn, user: user} do
    meeting_type = insert(:meeting_type, user: user, max_participants: 5)

    {:ok, view, _html} = live(conn, ~p"/dashboard/meeting-settings")
    html = open_edit_form(view, meeting_type)

    assert input_value(html, "availability_mask_percent") == nil
  end
end
