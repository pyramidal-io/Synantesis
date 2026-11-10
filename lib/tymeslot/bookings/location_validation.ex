defmodule Tymeslot.Bookings.LocationValidation do
  @moduledoc """
  Checks a booker's location choice strictly against what the host's meeting
  type offers, for a caller that cannot be shown the location picker.

  The booking page never needs this: its picker only offers what the
  meeting type offers and preselects the rest
  (`TymeslotWeb.Themes.Shared.BookingLocation`), and on submission
  `Tymeslot.MeetingTypes.resolve_location/2` falls back to the first option,
  provider or venue for anything that does not match. That fallback is
  right for a picker, but a REST client sending an id the host does not
  offer must be told, not booked somewhere else. So this refuses:

    * a missing option where the type offers several, and an option it
      does not offer;
    * a missing video provider where the option lists several, and a
      provider or venue the option does not offer;
    * a missing or malformed phone number where the option asks for one,
      and a number where it does not.

  What the accepted choice means is still derived on submission by
  `resolve_location/2`, as for the booking page.
  """

  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.LocationOption
  alias Tymeslot.MeetingTypes.LocationSelection
  alias Tymeslot.Security.FieldValidators.PhoneValidator

  @typedoc "A location choice, as `Tymeslot.MeetingTypes.LocationChoices.location_choice/0`."
  @type choice :: %{
          optional(:option_id) => String.t() | nil,
          optional(:video_integration_id) => integer() | nil,
          optional(:venue_id) => integer() | nil,
          optional(:phone) => String.t() | nil
        }

  @type field :: :option_id | :video_integration_id | :venue_id | :phone

  @doc """
  `:ok` when `choice` names only what `meeting_type` offers and gives
  everything it needs, otherwise `{:error, field, message}` for the first
  field at fault.
  """
  @spec validate(map(), choice()) :: :ok | {:error, field(), String.t()}
  def validate(meeting_type, choice) when is_map(choice) do
    options = LocationSelection.options(meeting_type)

    with {:ok, option} <- chosen_option(options, choice[:option_id]),
         :ok <- check_video(meeting_type, option, choice[:video_integration_id]),
         :ok <- check_venue(meeting_type, option, choice[:venue_id]) do
      check_phone(option, choice[:phone])
    end
  end

  defp chosen_option([], nil), do: {:ok, nil}
  defp chosen_option([], _id), do: not_offered(:option_id)
  defp chosen_option([only], nil), do: {:ok, only}

  defp chosen_option(_options, nil),
    do: {:error, :option_id, "Choose one of the locations offered"}

  defp chosen_option(options, id) do
    case Enum.find(options, &(&1.id == id)) do
      nil -> not_offered(:option_id)
      option -> {:ok, option}
    end
  end

  defp check_video(meeting_type, %LocationOption{kind: :video, id: option_id}, chosen) do
    ids =
      meeting_type
      |> MeetingTypes.location_video_choices()
      |> Map.get(option_id, [])
      |> Enum.map(& &1.id)

    pick(ids, chosen, :video_integration_id)
  end

  defp check_video(_meeting_type, _option, nil), do: :ok
  defp check_video(_meeting_type, _option, _chosen), do: not_offered(:video_integration_id)

  defp check_venue(meeting_type, %LocationOption{kind: :in_person, id: option_id}, chosen) do
    ids =
      meeting_type
      |> MeetingTypes.location_venue_choices()
      |> Map.get(option_id, [])
      |> Enum.map(& &1.id)

    pick(ids, chosen, :venue_id)
  end

  defp check_venue(_meeting_type, _option, nil), do: :ok
  defp check_venue(_meeting_type, _option, _chosen), do: not_offered(:venue_id)

  # Among several, the booker must pick; with one or none, a pick is
  # optional but must be what is offered.
  defp pick([_first, _second | _rest], nil, field),
    do: {:error, field, "Choose one of the options offered"}

  defp pick(_ids, nil, _field), do: :ok

  defp pick(ids, chosen, field) do
    if chosen in ids, do: :ok, else: not_offered(field)
  end

  defp check_phone(option, phone) do
    cond do
      LocationSelection.asks_for_phone?(option) ->
        case PhoneValidator.validate(phone, required: true) do
          :ok -> :ok
          {:error, message} -> {:error, :phone, message}
        end

      is_nil(phone) ->
        :ok

      true ->
        {:error, :phone, "This location does not take a phone number"}
    end
  end

  defp not_offered(field), do: {:error, field, "Is not offered"}
end
