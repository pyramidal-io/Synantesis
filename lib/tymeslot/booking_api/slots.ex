defmodule Tymeslot.BookingApi.Slots do
  @moduledoc """
  The free times of a meeting type through the REST booking API, over a
  bounded range of the booker's dates.

  The times are the booking page's own (`Tymeslot.Availability.Offer`), from
  the same schedule, busy set and booking limits, so a time listed here is a
  time the booking accepts unless someone books it first. The page lists
  each time as a wall-clock label under its date in the booker's timezone;
  this turns each one into the instant it names (`instant/3`), and the
  booking turns an instant back into the label (`local_slot/2`). The two are
  inverses for every listed time, so a listed time always books.

  A range is at most `max_range_days/0` days.

  Listed for moving a booking (`:reschedule_uid`), the times are the
  booker's reschedule page's: the booking being moved is neither busy nor
  counted against the host's limits, as `Tymeslot.Bookings.Reschedule`
  leaves it out when the move is made.
  """

  alias Tymeslot.Availability.Offer
  alias Tymeslot.Availability.TimeSlots
  alias Tymeslot.BookingApi.Scope
  alias Tymeslot.Bookings.Errors
  alias Tymeslot.MeetingTypes.MeetingTypeSchema
  alias Tymeslot.Utils.DateTimeUtils

  @max_range_days 31

  @type slot :: %{start: DateTime.t(), end: DateTime.t()}

  @doc "The longest range one request may ask for, in days."
  @spec max_range_days() :: pos_integer()
  def max_range_days, do: @max_range_days

  @doc """
  The free times of `meeting_type`, for a booking of `duration` minutes,
  starting on the dates `from..to` (inclusive) in `timezone`, earliest
  first, as UTC instants. Options: `:reschedule_uid`, the uid of a booking
  of the page's owner being moved.
  """
  @spec list(
          Scope.t(),
          MeetingTypeSchema.t(),
          Date.t(),
          Date.t(),
          String.t(),
          pos_integer(),
          keyword()
        ) ::
          {:ok, [slot()]}
          | {:error, :invalid_range | :range_too_long | :availability_unverifiable}
          | {:error, :host_calendar_disconnected}
  def list(
        %Scope{} = scope,
        meeting_type,
        %Date{} = from,
        %Date{} = to,
        timezone,
        duration,
        opts \\ []
      ) do
    cond do
      Date.compare(from, to) == :gt ->
        {:error, :invalid_range}

      Date.diff(to, from) >= @max_range_days ->
        {:error, :range_too_long}

      true ->
        request = %{
          profile: scope.profile,
          user_timezone: timezone,
          meeting_type: meeting_type,
          reschedule_uid: Keyword.get(opts, :reschedule_uid)
        }

        case Offer.slots_for_range(request, from, to, duration) do
          {:ok, days} ->
            {:ok, to_instants(days, timezone, duration)}

          {:error, reason} ->
            {:error, Errors.classify_availability_error(reason, Scope.owner_id(scope))}
        end
    end
  end

  defp to_instants(days, timezone, duration) do
    days
    |> Enum.flat_map(fn {date_string, labels} ->
      date = Date.from_iso8601!(date_string)

      Enum.flat_map(labels, fn label ->
        case instant(date, label, timezone) do
          {:ok, start} -> [%{start: start, end: DateTime.add(start, duration, :minute)}]
          :error -> []
        end
      end)
    end)
    |> Enum.sort_by(& &1.start, DateTime)
  end

  @doc """
  The UTC instant the booking page's label `label` names on `date` in
  `timezone`: the same resolution the booking submit applies
  (`DateTimeUtils.resolve_local/3`), so the instant is the one it books.
  """
  @spec instant(Date.t(), String.t(), String.t()) :: {:ok, DateTime.t()} | :error
  def instant(date, label, timezone) do
    with {:ok, time} <- DateTimeUtils.parse_time_string(label),
         {:ok, local} <- DateTimeUtils.resolve_local(date, time, timezone) do
      {:ok, DateTime.shift_zone!(local, "Etc/UTC")}
    else
      _unresolvable -> :error
    end
  end

  @doc """
  The date and label the booking submit takes for `start` in `timezone`, or
  `:error` when `start` is not an instant any label resolves to: one with
  seconds, or the second pass through a wall-clock hour repeated when the
  clocks go back, which the booking page cannot name either.
  """
  @spec local_slot(DateTime.t(), String.t()) :: {:ok, String.t(), String.t()} | :error
  def local_slot(%DateTime{} = start, timezone) do
    with {:ok, local} <- DateTime.shift_zone(start, timezone),
         date = DateTime.to_date(local),
         label = TimeSlots.format_datetime_slot(local),
         {:ok, resolved} <- instant(date, label, timezone),
         true <- DateTime.compare(resolved, start) == :eq do
      {:ok, Date.to_iso8601(date), label}
    else
      _not_a_slot -> :error
    end
  end
end
