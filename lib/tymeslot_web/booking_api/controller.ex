defmodule TymeslotWeb.BookingApi.Controller do
  @moduledoc """
  The REST booking API, version 1 (docs/BOOKING_API.md):

      GET  /api/v1/credential
      GET  /api/v1/pages/:page_id/meeting-types
      GET  /api/v1/pages/:page_id/meeting-types/:meeting_type_id/availability
      POST /api/v1/pages/:page_id/bookings
      POST /api/v1/pages/:page_id/bookings/resolve
      GET  /api/v1/pages/:page_id/bookings/:booking_id
      POST /api/v1/pages/:page_id/bookings/:booking_id/cancel
      POST /api/v1/pages/:page_id/bookings/:booking_id/reschedule

  `TymeslotWeb.BookingApi.EnabledPlug` and `TymeslotWeb.BookingApi.AuthPlug`
  run first, so every action here has an authenticated scope bound to its
  page. Each action also needs its operation on the credential.
  """
  use TymeslotWeb, :controller

  alias Tymeslot.BookingApi
  alias Tymeslot.BookingApi.BookerCapability
  alias Tymeslot.BookingApi.BookingRequest
  alias Tymeslot.BookingApi.Bookings
  alias Tymeslot.BookingApi.CancelRequest
  alias Tymeslot.BookingApi.Catalog
  alias Tymeslot.BookingApi.MoveRequest
  alias Tymeslot.BookingApi.Slots
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Security.RateLimiter
  alias Tymeslot.Timezones
  alias TymeslotWeb.BookingApi.AuthPlug
  alias TymeslotWeb.BookingApi.Errors
  alias TymeslotWeb.BookingApi.JSON, as: ApiJSON

  require Logger

  @operations %{
    meeting_types: "meeting_types:read",
    availability: "availability:read",
    create_booking: "bookings:create",
    show_booking: "bookings:read",
    resolve_booking: "bookings:read",
    cancel_booking: "bookings:cancel",
    reschedule_booking: "bookings:reschedule"
  }

  # Printable ASCII without spaces, as most clients generate keys (UUIDs).
  @idempotency_key ~r/\A[\x21-\x7E]{1,255}\z/

  plug :require_operation

  @doc "The credential the request was made with."
  @spec credential(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def credential(conn, _params), do: json(conn, ApiJSON.credential(scope(conn)))

  @doc "The meeting types the page offers."
  @spec meeting_types(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def meeting_types(conn, _params) do
    json(conn, ApiJSON.meeting_types(Catalog.list(scope(conn))))
  end

  @doc "The free times of one meeting type over a bounded range."
  @spec availability(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def availability(conn, params) do
    scope = scope(conn)

    with {:ok, meeting_type} <- fetch_meeting_type(scope, params["meeting_type_id"]),
         :ok <- supported(meeting_type),
         {:ok, query} <- availability_query(params, meeting_type),
         {:ok, moving} <- moving_booking(scope, params["booking_id"], meeting_type),
         :ok <- availability_budget(scope),
         {:ok, slots} <-
           Slots.list(
             scope,
             meeting_type,
             query.from,
             query.to,
             query.timezone,
             query.duration,
             reschedule_uid: moving
           ) do
      json(
        conn,
        ApiJSON.availability(%{
          meeting_type_id: meeting_type.id,
          timezone: query.timezone,
          duration_minutes: query.duration,
          from: query.from,
          to: query.to,
          slots: slots
        })
      )
    else
      {:error, reason} -> error(conn, reason)
    end
  end

  @doc "Creates a booking, once per idempotency key."
  @spec create_booking(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def create_booking(conn, _params) do
    scope = scope(conn)

    with :ok <- json_body(conn),
         {:ok, key} <- idempotency_key(conn),
         {:ok, request} <- parse_body(conn.body_params),
         {:ok, outcome, booking} <- Bookings.create(scope, key, request) do
      if outcome == :created do
        Logger.info("Booking API booking created",
          booking_api_booking_id: booking.id,
          booking_api_credential_id: scope.credential.id
        )
      end

      conn
      |> put_resp_header("idempotent-replayed", to_string(outcome == :replayed))
      |> put_resp_header("location", "/api/v1/pages/#{scope.page.id}/bookings/#{booking.id}")
      |> put_status(201)
      |> json(ApiJSON.booking(booking, scope))
    else
      {:error, reason} -> error(conn, reason)
    end
  end

  @doc "A booking made through the API on this page."
  @spec show_booking(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def show_booking(conn, %{"booking_id" => id}) do
    scope = scope(conn)

    case Bookings.get(scope, id) do
      {:ok, booking} -> json(conn, ApiJSON.booking(booking, scope))
      {:error, reason} -> error(conn, reason)
    end
  end

  @doc """
  The booking a booker's link names, for the credential that made it
  (`Tymeslot.BookingApi.Bookings.resolve/2`). The capability is never
  logged.
  """
  @spec resolve_booking(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def resolve_booking(conn, _params) do
    scope = scope(conn)

    with :ok <- json_body(conn),
         {:ok, capability} <- parse_capability(conn.body_params),
         {:ok, booking} <- Bookings.resolve(scope, capability) do
      Logger.info("Booking API booker link resolved",
        booking_api_booking_id: booking.id,
        booking_api_credential_id: scope.credential.id
      )

      json(conn, ApiJSON.booking(booking, scope))
    else
      {:error, reason} -> error(conn, reason)
    end
  end

  @doc """
  Moves a booking made through the API on this page to a new time, as its
  booker, once per idempotency key.
  """
  @spec reschedule_booking(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def reschedule_booking(conn, %{"booking_id" => id}) do
    scope = scope(conn)

    with :ok <- json_body(conn),
         {:ok, key} <- idempotency_key(conn),
         {:ok, request} <- parse_move(conn.body_params),
         {:ok, outcome, booking} <- Bookings.reschedule(scope, id, key, request) do
      if outcome == :rescheduled do
        Logger.info("Booking API booking rescheduled",
          booking_api_booking_id: booking.id,
          booking_api_credential_id: scope.credential.id
        )
      end

      conn
      |> put_resp_header("idempotent-replayed", to_string(outcome == :replayed))
      |> json(ApiJSON.booking(booking, scope))
    else
      {:error, reason} -> error(conn, reason)
    end
  end

  @doc """
  Cancels a booking made through the API on this page, on its booker's
  behalf. Idempotent: a cancelled booking answers as it is, `200` either way.
  """
  @spec cancel_booking(Plug.Conn.t(), map()) :: Plug.Conn.t()
  def cancel_booking(conn, %{"booking_id" => id}) do
    scope = scope(conn)

    with :ok <- json_body(conn),
         {:ok, request} <- parse_cancel_body(conn.body_params),
         {:ok, outcome, booking} <- Bookings.cancel(scope, id, request) do
      if outcome == :cancelled do
        Logger.info("Booking API booking cancelled",
          booking_api_booking_id: booking.id,
          booking_api_credential_id: scope.credential.id
        )
      end

      conn
      |> put_resp_header("booking-already-cancelled", to_string(outcome == :already_cancelled))
      |> json(ApiJSON.booking(booking, scope))
    else
      {:error, reason} -> error(conn, reason)
    end
  end

  # -- Request checks ---------------------------------------------------------

  defp require_operation(conn, _opts) do
    case Map.fetch(@operations, action_name(conn)) do
      {:ok, operation} ->
        if BookingApi.permits?(scope(conn), operation),
          do: conn,
          else:
            Errors.send_error(
              conn,
              403,
              "forbidden_operation",
              "This credential may not call #{operation}."
            )

      :error ->
        conn
    end
  end

  defp scope(conn), do: Map.fetch!(conn.assigns, AuthPlug.scope_key())

  defp fetch_meeting_type(scope, id) do
    with {int, ""} <- Integer.parse(to_string(id)),
         {:ok, meeting_type} <- Catalog.fetch(scope, int) do
      {:ok, meeting_type}
    else
      _missing -> {:error, :not_found}
    end
  end

  # The booking a client is about to move (`booking_id`), whose own time is
  # then free in the list, as on the booker's reschedule page. Only a
  # booking the credential may move, of the type being listed; its uid stays
  # on the server.
  defp moving_booking(_scope, nil, _meeting_type), do: {:ok, nil}

  defp moving_booking(scope, id, meeting_type) when is_binary(id) do
    case Bookings.own(scope, id) do
      {:ok, %{meeting: %{meeting_type_id: type_id, uid: uid}}} when type_id == meeting_type.id ->
        {:ok, uid}

      {:ok, _another_type} ->
        {:error, {:validation, %{"booking_id" => ["is a booking of another meeting type"]}}}

      {:error, :not_found} ->
        {:error, :not_found}
    end
  end

  defp moving_booking(_scope, _id, _meeting_type),
    do: {:error, {:validation, %{"booking_id" => ["must be a booking id"]}}}

  # A range reads the host's calendars afresh, so it has a smaller budget
  # than the credential's other requests: one client cannot spend the
  # host's calendar provider quota the public booking page relies on.
  defp availability_budget(scope) do
    case RateLimiter.check(:booking_api_availability, scope.credential.id) do
      :ok -> :ok
      {:error, :rate_limited, _message} -> {:error, :availability_rate_limited}
    end
  end

  defp supported(meeting_type) do
    case Catalog.supported(meeting_type) do
      :ok -> :ok
      {:error, reason} -> {:error, {:unsupported_meeting_type, reason}}
    end
  end

  defp availability_query(params, meeting_type) do
    errors =
      %{}
      |> date_param(params, "from")
      |> date_param(params, "to")
      |> timezone_param(params)
      |> duration_param(params, meeting_type)

    if map_size(errors) == 0 do
      {:ok, from} = Date.from_iso8601(params["from"])
      {:ok, to} = Date.from_iso8601(params["to"])
      {:ok, duration} = Catalog.duration(meeting_type, parse_int(params["duration_minutes"]))
      {:ok, %{from: from, to: to, timezone: params["timezone"], duration: duration}}
    else
      {:error, {:validation, errors}}
    end
  end

  defp date_param(errors, params, name) do
    case params[name] do
      value when is_binary(value) ->
        case Date.from_iso8601(value) do
          {:ok, _date} -> errors
          {:error, _reason} -> Map.put(errors, name, ["must be a date (YYYY-MM-DD)"])
        end

      _missing ->
        Map.put(errors, name, ["is required"])
    end
  end

  defp timezone_param(errors, params) do
    case params["timezone"] do
      zone when is_binary(zone) ->
        if String.length(zone) <= 64 and Timezones.valid?(zone),
          do: errors,
          else: Map.put(errors, "timezone", ["must be an IANA timezone"])

      _missing ->
        Map.put(errors, "timezone", ["is required"])
    end
  end

  defp duration_param(errors, params, meeting_type) do
    case params["duration_minutes"] do
      nil ->
        errors

      value ->
        case parse_int(value) do
          minutes when is_integer(minutes) ->
            case Catalog.duration(meeting_type, minutes) do
              {:ok, _minutes} ->
                errors

              {:error, :not_offered} ->
                Map.put(errors, "duration_minutes", [
                  "is not a length this meeting type offers"
                ])
            end

          nil ->
            Map.put(errors, "duration_minutes", ["must be a positive integer"])
        end
    end
  end

  defp parse_int(nil), do: nil

  defp parse_int(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} when int > 0 -> int
      _other -> nil
    end
  end

  defp parse_int(_value), do: nil

  defp json_body(conn) do
    case get_req_header(conn, "content-type") do
      [type | _rest] ->
        if String.starts_with?(String.downcase(type), "application/json"),
          do: :ok,
          else: {:error, :unsupported_media_type}

      [] ->
        {:error, :unsupported_media_type}
    end
  end

  defp idempotency_key(conn) do
    case get_req_header(conn, "idempotency-key") do
      [key] ->
        if Regex.match?(@idempotency_key, key),
          do: {:ok, key},
          else: {:error, :invalid_idempotency_key}

      [] ->
        {:error, :idempotency_key_required}

      _several ->
        {:error, :invalid_idempotency_key}
    end
  end

  # A JSON body that is not an object arrives under "_json".
  defp parse_body(%{"_json" => _not_an_object}),
    do: {:error, {:validation, %{"" => ["must be a JSON object"]}}}

  defp parse_body(body) do
    case BookingRequest.parse(body) do
      {:ok, request} -> {:ok, request}
      {:error, errors} -> {:error, {:validation, errors}}
    end
  end

  defp parse_move(%{"_json" => _not_an_object}),
    do: {:error, {:validation, %{"" => ["must be a JSON object"]}}}

  defp parse_move(body) do
    case MoveRequest.parse(body) do
      {:ok, request} -> {:ok, request}
      {:error, errors} -> {:error, {:validation, errors}}
    end
  end

  defp parse_cancel_body(%{"_json" => _not_an_object}),
    do: {:error, {:validation, %{"" => ["must be a JSON object"]}}}

  defp parse_cancel_body(body) do
    case CancelRequest.parse(body) do
      {:ok, request} -> {:ok, request}
      {:error, errors} -> {:error, {:validation, errors}}
    end
  end

  defp parse_capability(%{"_json" => _not_an_object}),
    do: {:error, {:validation, %{"" => ["must be a JSON object"]}}}

  defp parse_capability(%{"capability" => capability}) when is_binary(capability) do
    cond do
      capability == "" ->
        capability_error("is required")

      byte_size(capability) > BookerCapability.max_length() ->
        capability_error("is too long")

      true ->
        {:ok, capability}
    end
  end

  defp parse_capability(%{"capability" => nil}), do: capability_error("is required")
  defp parse_capability(%{"capability" => _other}), do: capability_error("must be a string")
  defp parse_capability(_body), do: capability_error("is required")

  defp capability_error(message),
    do: {:error, {:validation, %{"capability" => [message]}}}

  # -- Errors -----------------------------------------------------------------

  defp error(conn, :not_found), do: Errors.send_error(conn, 404, "not_found", "Not found.")

  defp error(conn, :link_expired) do
    Errors.send_error(conn, 410, "link_expired", "This link ended with the meeting.")
  end

  defp error(conn, {:validation, details}) do
    Errors.send_error(conn, 422, "validation_failed", "The request is not valid.",
      details: details
    )
  end

  defp error(conn, {:unsupported_meeting_type, reason}) do
    Errors.send_error(
      conn,
      422,
      "unsupported_meeting_type",
      "This meeting type cannot be booked through the API.",
      details: %{reason: Atom.to_string(reason)}
    )
  end

  defp error(conn, {:slot_unavailable, reason}) do
    Errors.send_error(conn, 409, "slot_unavailable", "This time cannot be booked.",
      details: %{reason: Atom.to_string(reason)}
    )
  end

  defp error(conn, {:not_reschedulable, reason}) do
    Errors.send_error(conn, 409, "not_reschedulable", "This booking cannot be moved.",
      details: %{reason: Atom.to_string(reason)}
    )
  end

  defp error(conn, :reschedule_failed) do
    Errors.send_error(conn, 500, "reschedule_failed", "The booking could not be moved.")
  end

  defp error(conn, :cancel_failed) do
    Logger.error("Booking API cancellation failed",
      booking_api_credential_id: conn.assigns[AuthPlug.scope_key()].credential.id
    )

    Errors.send_error(
      conn,
      500,
      "cancel_failed",
      "The booking could not be cancelled. Read it, and retry if it is not cancelled."
    )
  end

  defp error(conn, {:not_cancellable, reason}) do
    Errors.send_error(conn, 409, "not_cancellable", "This booking cannot be cancelled.",
      details: %{reason: Atom.to_string(reason)}
    )
  end

  defp error(conn, :invalid_range) do
    Errors.send_error(conn, 422, "validation_failed", "The request is not valid.",
      details: %{"to" => ["must not be before from"]}
    )
  end

  defp error(conn, :range_too_long) do
    Errors.send_error(conn, 422, "validation_failed", "The request is not valid.",
      details: %{"to" => ["must be less than #{Slots.max_range_days()} days after from"]}
    )
  end

  defp error(conn, :idempotency_key_required) do
    Errors.send_error(conn, 400, "idempotency_key_required", "Send an Idempotency-Key header.")
  end

  defp error(conn, :invalid_idempotency_key) do
    Errors.send_error(
      conn,
      400,
      "invalid_idempotency_key",
      "The Idempotency-Key must be 1 to 255 printable ASCII characters without spaces."
    )
  end

  defp error(conn, :idempotency_key_reused) do
    Errors.send_error(
      conn,
      422,
      "idempotency_key_reused",
      "This Idempotency-Key was used with a different request."
    )
  end

  defp error(conn, {:idempotency_key_in_use, seconds}) do
    Errors.send_error(
      conn,
      409,
      "idempotency_key_in_use",
      "A request with this Idempotency-Key is still running.",
      retry_after: seconds
    )
  end

  defp error(conn, :availability_rate_limited) do
    Errors.send_error(conn, 429, "rate_limited", "Too many availability requests.",
      retry_after: 60
    )
  end

  defp error(conn, {:rate_limited, _message}) do
    Errors.send_error(conn, 429, "rate_limited", "Too many bookings. Try again later.",
      retry_after: 600
    )
  end

  defp error(conn, :unsupported_media_type) do
    Errors.send_error(
      conn,
      415,
      "unsupported_media_type",
      "Send the request body as application/json."
    )
  end

  defp error(conn, reason)
       when reason in [:availability_unverifiable, :host_calendar_disconnected] do
    Errors.send_error(
      conn,
      503,
      Atom.to_string(reason),
      "The host's availability cannot be checked right now.",
      retry_after: 60
    )
  end

  defp error(conn, reason) do
    Logger.error("Booking API request failed",
      reason: LogFormat.reason(reason),
      booking_api_credential_id: conn.assigns[AuthPlug.scope_key()].credential.id
    )

    Errors.send_error(conn, 500, "booking_failed", "The booking could not be made.")
  end
end
