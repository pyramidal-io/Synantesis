defmodule Tymeslot.BookingApi.MoveRequest do
  @moduledoc """
  A request to the REST booking API to move a booking to a new time, parsed
  from its JSON body.

  `start` is the new start, as an availability slot lists it, and
  `timezone` the IANA zone the caller read that slot in; the booking keeps
  the timezone its mail is written in. A move keeps the booking's length,
  as the booker's own reschedule page does, so `duration_minutes` is
  optional and, when given, must be that length
  (`Tymeslot.BookingApi.Bookings.reschedule/4` checks it).

  `fingerprint/2` is the hash the idempotency key is bound to: the booking
  being moved and the request's canonical form, so a key reused for another
  booking or another time is refused.
  """

  alias Tymeslot.BookingApi.BookingRequest

  @enforce_keys [:start, :timezone]
  defstruct [:start, :timezone, :duration_minutes]

  @type t :: %__MODULE__{
          start: DateTime.t(),
          timezone: String.t(),
          duration_minutes: pos_integer() | nil
        }

  @fields ~w(start timezone duration_minutes)

  @doc "Parses a decoded JSON body into a move request, or every field error found."
  @spec parse(term()) :: {:ok, t()} | {:error, BookingRequest.errors()}
  def parse(params) when is_map(params) do
    errors =
      params
      |> Map.keys()
      |> Enum.reject(&(&1 in @fields))
      |> Enum.reduce(%{}, &add(&2, to_string(&1), "is not a known field"))
      |> check_start(params)
      |> check_timezone(params)
      |> check_duration(params)

    if map_size(errors) == 0 do
      {:ok, start} = BookingRequest.parse_start(params["start"])

      {:ok,
       %__MODULE__{
         start: start,
         timezone: params["timezone"],
         duration_minutes: params["duration_minutes"]
       }}
    else
      {:error, errors}
    end
  end

  def parse(_params), do: {:error, %{"" => ["must be a JSON object"]}}

  @doc "The SHA-256 of the booking `booking_id` and `request`'s canonical form."
  @spec fingerprint(Ecto.UUID.t(), t()) :: binary()
  def fingerprint(booking_id, %__MODULE__{} = request) when is_binary(booking_id) do
    canonical = [
      ["booking_id", String.downcase(booking_id)],
      ["start", DateTime.to_iso8601(request.start)],
      ["timezone", request.timezone],
      ["duration_minutes", request.duration_minutes]
    ]

    :crypto.hash(:sha256, Jason.encode!(canonical))
  end

  defp check_start(errors, params) do
    case Map.fetch(params, "start") do
      {:ok, value} when is_binary(value) ->
        case BookingRequest.parse_start(value) do
          {:ok, _start} -> errors
          :error -> add(errors, "start", "must be an RFC 3339 timestamp with an offset")
        end

      {:ok, _other} ->
        add(errors, "start", "must be an RFC 3339 timestamp with an offset")

      :error ->
        add(errors, "start", "is required")
    end
  end

  defp check_timezone(errors, params) do
    case Map.fetch(params, "timezone") do
      {:ok, zone} when is_binary(zone) ->
        if BookingRequest.valid_timezone?(zone),
          do: errors,
          else: add(errors, "timezone", "must be an IANA timezone")

      {:ok, _other} ->
        add(errors, "timezone", "must be an IANA timezone")

      :error ->
        add(errors, "timezone", "is required")
    end
  end

  defp check_duration(errors, params) do
    case Map.get(params, "duration_minutes") do
      nil -> errors
      minutes when is_integer(minutes) and minutes > 0 -> errors
      _other -> add(errors, "duration_minutes", "must be a positive integer")
    end
  end

  defp add(errors, field, message), do: Map.update(errors, field, [message], &(&1 ++ [message]))
end
