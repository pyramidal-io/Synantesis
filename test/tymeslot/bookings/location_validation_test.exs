defmodule Tymeslot.Bookings.LocationValidationTest do
  @moduledoc """
  The strict location check a caller without the booking page's picker gets
  (`Tymeslot.Bookings.LocationValidation`): the choice must name what the
  host's meeting type offers, and pick where it offers several.
  """
  use Tymeslot.DataCase, async: true

  @moduletag :bookings

  import Tymeslot.Factory

  alias Tymeslot.Bookings.LocationValidation
  alias Tymeslot.MeetingTypes.LocationOption

  setup do
    %{user: insert(:user)}
  end

  test "a type with no locations takes no choice", %{user: user} do
    type = insert(:meeting_type, user: user, locations: [], allow_video: false)

    assert :ok = LocationValidation.validate(type, %{})
    assert {:error, :option_id, _message} = LocationValidation.validate(type, %{option_id: "x"})
  end

  test "a single location needs no pick, but a pick must be it", %{user: user} do
    custom = %LocationOption{id: "office", kind: :custom, label: "Office", details: "HQ"}
    type = insert(:meeting_type, user: user, locations: [custom])

    assert :ok = LocationValidation.validate(type, %{})
    assert :ok = LocationValidation.validate(type, %{option_id: "office"})

    assert {:error, :option_id, _message} =
             LocationValidation.validate(type, %{option_id: "home"})

    assert {:error, :phone, _message} =
             LocationValidation.validate(type, %{phone: "+1 212 555 0100"})
  end

  test "a video location with several providers needs one of them", %{user: user} do
    first = insert(:video_integration, user: user, is_active: true)
    second = insert(:video_integration, user: user, is_active: true)
    foreign = insert(:video_integration, is_active: true)
    video = video_location([first, second], id: "video")
    type = insert(:meeting_type, user: user, locations: [video])

    assert {:error, :video_integration_id, _message} = LocationValidation.validate(type, %{})

    assert {:error, :video_integration_id, _message} =
             LocationValidation.validate(type, %{video_integration_id: foreign.id})

    assert :ok = LocationValidation.validate(type, %{video_integration_id: second.id})

    assert {:error, :venue_id, _message} =
             LocationValidation.validate(type, %{video_integration_id: first.id, venue_id: 1})
  end

  test "an in-person location with several venues needs one of them", %{user: user} do
    hq = insert(:venue, user: user)
    annex = insert(:venue, user: user)
    other = insert(:venue)
    office = in_person_location([hq, annex], id: "office")
    type = insert(:meeting_type, user: user, locations: [office])

    assert {:error, :venue_id, _message} = LocationValidation.validate(type, %{})

    assert {:error, :venue_id, _message} =
             LocationValidation.validate(type, %{venue_id: other.id})

    assert :ok = LocationValidation.validate(type, %{venue_id: annex.id})
  end

  test "a phone location that asks for a number needs a valid one", %{user: user} do
    phone = %LocationOption{id: "call", kind: :phone, label: "Call", collect_from_guest: true}
    type = insert(:meeting_type, user: user, locations: [phone])

    assert {:error, :phone, _message} = LocationValidation.validate(type, %{})
    assert {:error, :phone, _message} = LocationValidation.validate(type, %{phone: "call me"})
    assert :ok = LocationValidation.validate(type, %{phone: "+1 212 555 0100"})
  end
end
