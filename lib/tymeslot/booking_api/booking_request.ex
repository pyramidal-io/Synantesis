defmodule Tymeslot.BookingApi.BookingRequest do
  @moduledoc """
  A booking request to the REST booking API, parsed from its JSON body.

  `parse/1` checks the request's shape and the booker's own fields, which
  need nothing but the request: types, required fields, the booker's name,
  email and message (by the booking form's own rules,
  `Tymeslot.Bookings.BookerFields`), the timezone and the locale. Unknown
  fields are refused, so a misspelt field is an error rather than silently
  ignored. Whether the meeting type offers the chosen length, location,
  questions and guests is checked against the type itself, once it is found
  (`Tymeslot.BookingApi.Bookings`).

  `fingerprint/1` is the hash of the request's canonical form, which the
  idempotency key is bound to: two requests that mean the same booking hash
  alike whatever their key order or the offset `start` was written in.
  """

  alias Tymeslot.Bookings.BookerFields
  alias Tymeslot.Locales
  alias Tymeslot.Security.InputProcessor
  alias Tymeslot.Timezones

  @enforce_keys [:meeting_type_id, :start, :timezone, :attendee]
  defstruct [
    :meeting_type_id,
    :start,
    :timezone,
    :duration_minutes,
    :attendee,
    location: %{},
    answers: %{},
    guests: []
  ]

  @type attendee :: %{
          name: String.t(),
          email: String.t(),
          message: String.t() | nil,
          locale: String.t() | nil
        }

  @type t :: %__MODULE__{
          meeting_type_id: pos_integer(),
          start: DateTime.t(),
          timezone: String.t(),
          duration_minutes: pos_integer() | nil,
          attendee: attendee(),
          location: %{
            optional(:option_id) => String.t(),
            optional(:video_integration_id) => pos_integer(),
            optional(:venue_id) => pos_integer(),
            optional(:phone) => String.t()
          },
          answers: %{String.t() => term()},
          guests: [String.t()]
        }

  @typedoc "Messages by field path, such as `attendee.email`."
  @type errors :: %{String.t() => [String.t()]}

  @top_fields ~w(meeting_type_id start timezone duration_minutes attendee location answers guests)
  @attendee_fields ~w(name email message locale)
  @location_fields ~w(option_id video_integration_id venue_id phone)

  # Generous bounds on the request's own shape; the meeting type sets the
  # real limits (the number of guests, the questions it asks).
  @max_guests_listed 50
  @max_answers 100
  @max_timezone_length 64
  @max_option_id_length 64
  @max_phone_length 40

  @doc "Parses a decoded JSON body into a booking request, or every field error found."
  @spec parse(term()) :: {:ok, t()} | {:error, errors()}
  def parse(params) when is_map(params) do
    errors =
      %{}
      |> unknown_fields(params, @top_fields, "")
      |> check(:meeting_type_id, params)
      |> check(:start, params)
      |> check(:timezone, params)
      |> check(:duration_minutes, params)
      |> check(:attendee, params)
      |> check(:location, params)
      |> check(:answers, params)
      |> check(:guests, params)

    if map_size(errors) == 0, do: {:ok, build(params)}, else: {:error, errors}
  end

  def parse(_params), do: {:error, %{"" => ["must be a JSON object"]}}

  @doc "The SHA-256 of the request's canonical form."
  @spec fingerprint(t()) :: binary()
  def fingerprint(%__MODULE__{} = request) do
    canonical = [
      ["meeting_type_id", request.meeting_type_id],
      ["start", DateTime.to_iso8601(request.start)],
      ["timezone", request.timezone],
      ["duration_minutes", request.duration_minutes],
      ["attendee", canonical(request.attendee)],
      ["location", canonical(request.location)],
      ["answers", canonical(request.answers)],
      ["guests", canonical_guests(request.guests)]
    ]

    :crypto.hash(:sha256, Jason.encode!(canonical))
  end

  # Guests are invited by address, whatever the case or order they were
  # listed in (`Tymeslot.Meetings.Guests.sanitize_emails/3`).
  defp canonical_guests(guests) do
    guests
    |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
    |> Enum.uniq()
    |> Enum.sort()
  end

  # Maps become key-sorted pairs, recursively, so key order cannot change
  # the hash.
  defp canonical(map) when is_map(map) do
    map
    |> Enum.map(fn {key, value} -> [to_string(key), canonical(value)] end)
    |> Enum.sort()
  end

  defp canonical(list) when is_list(list), do: Enum.map(list, &canonical/1)
  defp canonical(value), do: value

  # -- Checks -----------------------------------------------------------------

  defp check(errors, :meeting_type_id, params) do
    case Map.fetch(params, "meeting_type_id") do
      {:ok, id} when is_integer(id) and id > 0 -> errors
      {:ok, _other} -> add(errors, "meeting_type_id", "must be a positive integer")
      :error -> add(errors, "meeting_type_id", "is required")
    end
  end

  defp check(errors, :start, params) do
    case Map.fetch(params, "start") do
      {:ok, value} when is_binary(value) ->
        case parse_start(value) do
          {:ok, _start} -> errors
          :error -> add(errors, "start", "must be an RFC 3339 timestamp with an offset")
        end

      {:ok, _other} ->
        add(errors, "start", "must be an RFC 3339 timestamp with an offset")

      :error ->
        add(errors, "start", "is required")
    end
  end

  defp check(errors, :timezone, params) do
    case Map.fetch(params, "timezone") do
      {:ok, zone} when is_binary(zone) ->
        if valid_timezone?(zone),
          do: errors,
          else: add(errors, "timezone", "must be an IANA timezone")

      {:ok, _other} ->
        add(errors, "timezone", "must be an IANA timezone")

      :error ->
        add(errors, "timezone", "is required")
    end
  end

  defp check(errors, :duration_minutes, params) do
    case Map.get(params, "duration_minutes") do
      nil -> errors
      minutes when is_integer(minutes) and minutes > 0 -> errors
      _other -> add(errors, "duration_minutes", "must be a positive integer")
    end
  end

  defp check(errors, :attendee, params) do
    case Map.fetch(params, "attendee") do
      {:ok, attendee} when is_map(attendee) -> check_attendee(errors, attendee)
      {:ok, _other} -> add(errors, "attendee", "must be an object")
      :error -> add(errors, "attendee", "is required")
    end
  end

  defp check(errors, :location, params) do
    case Map.get(params, "location") do
      nil -> errors
      location when is_map(location) -> check_location(errors, location)
      _other -> add(errors, "location", "must be an object")
    end
  end

  defp check(errors, :answers, params) do
    case Map.get(params, "answers") do
      nil ->
        errors

      answers when is_map(answers) and map_size(answers) <= @max_answers ->
        errors

      answers when is_map(answers) ->
        add(errors, "answers", "has too many entries")

      _other ->
        add(errors, "answers", "must be an object keyed by question id")
    end
  end

  defp check(errors, :guests, params) do
    case Map.get(params, "guests") do
      nil ->
        errors

      guests when is_list(guests) and length(guests) <= @max_guests_listed ->
        if Enum.all?(guests, &is_binary/1),
          do: errors,
          else: add(errors, "guests", "must be a list of email addresses")

      guests when is_list(guests) ->
        add(errors, "guests", "has too many entries")

      _other ->
        add(errors, "guests", "must be a list of email addresses")
    end
  end

  defp check_attendee(errors, attendee) do
    errors = unknown_fields(errors, attendee, @attendee_fields, "attendee.")

    errors =
      case Map.get(attendee, "locale") do
        nil -> errors
        locale when is_binary(locale) -> check_locale(errors, locale)
        _other -> add(errors, "attendee.locale", "must be a supported locale code")
      end

    if Enum.all?(Map.take(attendee, ["name", "email", "message"]), fn {_k, v} -> is_binary(v) end) do
      case validate_booker(attendee) do
        {:ok, _fields} ->
          errors

        {:error, field_errors} ->
          Enum.reduce(field_errors, errors, fn {field, message}, acc ->
            add(acc, "attendee.#{field}", message)
          end)
      end
    else
      add(errors, "attendee", "name, email and message must be strings")
    end
  end

  defp check_locale(errors, locale) do
    if Locales.acceptable?(locale),
      do: errors,
      else: add(errors, "attendee.locale", "must be a supported locale code")
  end

  defp check_location(errors, location) do
    errors = unknown_fields(errors, location, @location_fields, "location.")

    errors
    |> check_optional(location, "option_id", &short_string?(&1, @max_option_id_length))
    |> check_optional(location, "video_integration_id", &positive_integer?/1)
    |> check_optional(location, "venue_id", &positive_integer?/1)
    |> check_optional(location, "phone", &short_string?(&1, @max_phone_length))
  end

  defp check_optional(errors, map, field, valid?) do
    case Map.get(map, field) do
      nil -> errors
      value -> if valid?.(value), do: errors, else: add(errors, "location.#{field}", "is invalid")
    end
  end

  defp unknown_fields(errors, map, known, prefix) do
    map
    |> Map.keys()
    |> Enum.reject(&(&1 in known))
    |> Enum.reduce(errors, fn field, acc ->
      add(acc, prefix <> to_string(field), "is not a known field")
    end)
  end

  # -- Building ---------------------------------------------------------------

  defp build(params) do
    {:ok, start} = parse_start(params["start"])
    {:ok, booker} = validate_booker(params["attendee"])

    %__MODULE__{
      meeting_type_id: params["meeting_type_id"],
      start: start,
      timezone: params["timezone"],
      duration_minutes: params["duration_minutes"],
      attendee: %{
        name: booker["name"],
        email: booker["email"],
        message: blank_to_nil(booker["message"]),
        locale: params["attendee"]["locale"]
      },
      location: build_location(params["location"] || %{}),
      answers: params["answers"] || %{},
      guests: params["guests"] || []
    }
  end

  defp build_location(location) do
    for {field, key} <- [
          {"option_id", :option_id},
          {"video_integration_id", :video_integration_id},
          {"venue_id", :venue_id},
          {"phone", :phone}
        ],
        value = Map.get(location, field),
        not is_nil(value),
        into: %{},
        do: {key, value}
  end

  # The booking form's own validation and sanitisation, on the booker's three
  # fields only.
  defp validate_booker(attendee) do
    attendee
    |> Map.take(["name", "email", "message"])
    |> InputProcessor.validate_form(BookerFields.spec())
  end

  @doc """
  `value`, an RFC 3339 timestamp with an offset, in UTC, or `:error`. Zero
  fractional seconds are dropped, so `…:00.000Z` and `…:00Z` are one
  request; a real fraction is kept, and no slot starts there.
  """
  @spec parse_start(String.t()) :: {:ok, DateTime.t()} | :error
  def parse_start(value) do
    case DateTime.from_iso8601(value) do
      {:ok, %DateTime{microsecond: {0, _precision}} = datetime, _offset} ->
        {:ok, DateTime.truncate(datetime, :second)}

      {:ok, datetime, _offset} ->
        {:ok, datetime}

      {:error, _reason} ->
        :error
    end
  end

  @doc "Whether `zone` is an IANA timezone the API accepts."
  @spec valid_timezone?(String.t()) :: boolean()
  def valid_timezone?(zone),
    do: String.length(zone) <= @max_timezone_length and Timezones.valid?(zone)

  defp short_string?(value, max),
    do: is_binary(value) and value != "" and String.length(value) <= max

  defp positive_integer?(value), do: is_integer(value) and value > 0

  defp blank_to_nil(nil), do: nil
  defp blank_to_nil(value), do: if(String.trim(value) == "", do: nil, else: value)

  defp add(errors, field, message), do: Map.update(errors, field, [message], &(&1 ++ [message]))
end
