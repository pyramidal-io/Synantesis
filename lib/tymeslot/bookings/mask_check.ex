defmodule Tymeslot.Bookings.MaskCheck do
  @moduledoc """
  Refuses a booking for a time that availability masking hides
  (`Tymeslot.Availability.Masking`).

  Shared by `Tymeslot.Bookings.Create` and `Tymeslot.Bookings.Reschedule`,
  next to `Tymeslot.Bookings.ScheduleCheck`, so a hidden time is refused on
  every path that books: the booking page, every embed and the REST booking
  API. The refusal is `{:error, :slot_not_offered}`, the reason a time the
  schedule never offered gets, so the booker sees the same message and a
  caller cannot tell a hidden time from an unavailable one.

  Whether a time is hidden depends on the rest of its day (the floor of times
  that always stay visible), so the day is worked out the way the booking page
  works it out: through `Tymeslot.Availability.Offer.day_starts/3`, with the
  same busy set and rules, then asked of `Masking.hidden?/3`. A time that is
  not among the day's real starts is not this check's business: the schedule
  and calendar checks around it refuse it.

  A meeting type that does not mask costs nothing here.
  """

  require Logger

  alias Tymeslot.Availability.Masking
  alias Tymeslot.Availability.Offer
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Profiles

  @typedoc """
  The time being booked. Any map carrying these keys qualifies, so `Create`
  passes its whole `booking_data` unchanged. `:reschedule_uid` names the
  meeting a reschedule moves, which the page's offer leaves out of the busy
  set and which the check therefore leaves out too.
  """
  @type slot :: %{
          required(:date) => Date.t(),
          required(:start_datetime) => DateTime.t(),
          required(:duration_minutes) => pos_integer(),
          required(:user_timezone) => String.t(),
          required(:organizer_user_id) => integer() | nil,
          optional(:reschedule_uid) => String.t() | nil,
          optional(atom()) => term()
        }

  @doc """
  Returns `:ok` when `slot` is not hidden on `meeting_type`,
  `{:error, :slot_not_offered}` when masking hides it, and
  `{:error, :slot_availability_unverifiable}` when the day could not be worked
  out to tell (refused, as `ScheduleCheck` refuses a schedule it cannot read).
  """
  @spec validate(map() | nil, slot()) ::
          :ok | {:error, :slot_not_offered | :slot_availability_unverifiable}
  def validate(meeting_type, slot) do
    if Masking.enabled?(meeting_type),
      do: check(meeting_type, slot),
      else: :ok
  end

  defp check(meeting_type, slot) do
    with %{} = profile <- Profiles.get_profile(slot.organizer_user_id),
         request = request(profile, meeting_type, slot),
         {:ok, starts} <- Offer.day_starts(request, slot.date, slot.duration_minutes) do
      if Masking.hidden?(starts, slot.start_datetime, meeting_type) do
        Logger.info(
          "Availability masking refused a booking: requested time is hidden",
          date: Date.to_iso8601(slot.date),
          start_datetime: DateTime.to_iso8601(slot.start_datetime),
          organizer_user_id: slot.organizer_user_id
        )

        {:error, :slot_not_offered}
      else
        :ok
      end
    else
      nil ->
        unverifiable(slot, :profile_not_found)

      {:error, reason} ->
        unverifiable(slot, reason)
    end
  end

  defp request(profile, meeting_type, slot) do
    %{
      profile: profile,
      user_timezone: slot.user_timezone,
      meeting_type: meeting_type,
      reschedule_uid: Map.get(slot, :reschedule_uid)
    }
  end

  defp unverifiable(slot, reason) do
    Logger.warning(
      "Availability masking could not be checked, refusing booking",
      date: Date.to_iso8601(slot.date),
      organizer_user_id: slot.organizer_user_id,
      reason: LogFormat.reason(reason)
    )

    {:error, :slot_availability_unverifiable}
  end
end
