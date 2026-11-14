defmodule Tymeslot.BookingApi.Bookings do
  @moduledoc """
  Creating, reading, cancelling and moving bookings through the REST booking
  API.

  A booking is created through the booking page's own path
  (`Tymeslot.Bookings.Create.execute/3`), so it is held to the same schedule,
  booking window, limits, fresh calendar check and organiser booking lock,
  and sets off the same emails, reminders, calendar event, video room and
  webhooks. What the booking page's form and picker guarantee by
  construction is checked here instead, before anything is written: the
  meeting type is one the page offers and the API supports, and the length,
  location, answers and guests are ones it offers.

  Every request carries an idempotency key (`Tymeslot.BookingApi.Idempotency`).
  The key is claimed before anything else, so a replay returns the booking
  the first request made, whatever has changed since, and the booking
  transaction records the key with the meeting it made.

  A booking is moved through the booker's own reschedule path
  (`Tymeslot.Bookings.Reschedule.execute/4`): the caller acts as the booker,
  so the new time is held to what the reschedule page would offer them (the
  schedule, booking window, minimum notice, limits and a fresh calendar
  check), the booking keeps its id, length, location, answers and guests,
  and the move sets off the same "rescheduled" emails, calendar update,
  reminders and webhooks. A move carries its own idempotency key, recorded
  in the reschedule's transaction.

  A booking is cancelled on its booker's behalf, through the booker's own
  path (`Tymeslot.Bookings.Cancel.execute/2` without `caller: :organizer`,
  as the booker's cancel link runs it): the same time rule, emails,
  calendar removal, reminder clean-up and webhooks. Cancelling a cancelled
  booking is not an error: it answers with the booking as it is.

  The credential that made a booking acts as its booker: only it may move or
  cancel the booking, as only it gets the booker's links. The page's other
  credentials may read it.

  The booker's mail sends them back to that credential's agent with a
  capability for the booking (`Tymeslot.BookingApi.BookerLinks`), which the
  agent resolves to the booking (`resolve/2`) before it cancels or moves it.
  """

  alias Tymeslot.BookingApi.BookerCapability
  alias Tymeslot.BookingApi.BookingRequest
  alias Tymeslot.BookingApi.CancelRequest
  alias Tymeslot.BookingApi.Catalog
  alias Tymeslot.BookingApi.Idempotency
  alias Tymeslot.BookingApi.MoveRequest
  alias Tymeslot.BookingApi.RequestSchema
  alias Tymeslot.BookingApi.Scope
  alias Tymeslot.BookingApi.Slots
  alias Tymeslot.Bookings.Cancel
  alias Tymeslot.Bookings.Create
  alias Tymeslot.Bookings.Errors
  alias Tymeslot.Bookings.LocationValidation
  alias Tymeslot.Bookings.Policy
  alias Tymeslot.Bookings.Reschedule
  alias Tymeslot.Clock
  alias Tymeslot.CustomFields
  alias Tymeslot.Infrastructure.Logging.LogFormat
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.Meetings.MeetingQueries
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.Security.RateLimiter

  require Logger

  @operation "bookings:create"
  @reschedule "bookings:reschedule"

  @typedoc """
  A booking as the API returns it: its API id, its meeting, and whether the
  credential asking made it (`own?`). Only the credential that made a
  booking is shown what lets someone act as its booker
  (`TymeslotWeb.BookingApi.JSON.booking/2`).
  """
  @type booking :: %{id: Ecto.UUID.t(), meeting: MeetingSchema.t(), own?: boolean()}

  @type create_error ::
          :not_found
          | {:unsupported_meeting_type, Catalog.unsupported_reason() | :changed}
          | {:validation, BookingRequest.errors()}
          | {:slot_unavailable, atom()}
          | :idempotency_key_reused
          | {:idempotency_key_in_use, pos_integer()}
          | {:rate_limited, String.t()}
          | :availability_unverifiable
          | :host_calendar_disconnected
          | :booking_failed

  @type reschedule_error ::
          :not_found
          | {:validation, BookingRequest.errors()}
          | {:not_reschedulable, atom()}
          | {:slot_unavailable, atom()}
          | :idempotency_key_reused
          | {:idempotency_key_in_use, pos_integer()}
          | {:rate_limited, String.t()}
          | :availability_unverifiable
          | :host_calendar_disconnected
          | :reschedule_failed

  @typedoc """
  Why a booking cannot be cancelled: its time or status (`started`, `past`,
  `completed`, `expired`), or a booking only its host may cancel (`group`,
  `managed_by_host`).
  """
  @type not_cancellable :: Policy.meeting_state() | :group | :managed_by_host

  @type cancel_error :: :not_found | {:not_cancellable, not_cancellable()} | :cancel_failed

  @doc """
  Creates the booking `request` asks for on `scope`'s page, once per
  idempotency `key`.

  `{:ok, :created, booking}` for a new booking, `{:ok, :replayed, booking}`
  for a key whose booking was already made by an equivalent request.
  """
  @spec create(Scope.t(), String.t(), BookingRequest.t()) ::
          {:ok, :created | :replayed, booking()} | {:error, create_error()}
  def create(%Scope{} = scope, key, %BookingRequest{} = request) when is_binary(key) do
    case Idempotency.claim(scope, @operation, key, BookingRequest.fingerprint(request)) do
      {:replay, row} -> replay(row)
      {:error, :key_reused} -> {:error, :idempotency_key_reused}
      {:error, {:in_progress, seconds}} -> {:error, {:idempotency_key_in_use, seconds}}
      {:claimed, claim} -> book_under(scope, key, claim, request)
    end
  end

  @doc """
  The booking `id` made through the API on `scope`'s page, by any of its
  owner's credentials for the page, or `:not_found`.
  """
  @spec get(Scope.t(), String.t()) :: {:ok, booking()} | {:error, :not_found}
  def get(%Scope{} = scope, id) when is_binary(id) do
    with %RequestSchema{} = row <- Idempotency.completed(scope, @operation, id),
         {:ok, meeting} <- meeting(row, Scope.owner_id(scope)) do
      {:ok, %{id: row.id, meeting: meeting, own?: row.credential_id == scope.credential.id}}
    else
      _missing -> {:error, :not_found}
    end
  end

  @doc """
  Moves the booking `id` to the time `request` asks for, once per
  idempotency `key`. Only the credential that made the booking may move it:
  a move acts as its booker, as the booker's links do, and those go to that
  credential alone (`TymeslotWeb.BookingApi.JSON.booking/2`).

  `{:ok, :rescheduled, booking}` for a move made now, `{:ok, :replayed,
  booking}` for a key whose move was already made by an equivalent request.
  Either way the booking is returned as it stands.
  """
  @spec reschedule(Scope.t(), String.t(), String.t(), MoveRequest.t()) ::
          {:ok, :rescheduled | :replayed, booking()} | {:error, reschedule_error()}
  def reschedule(%Scope{} = scope, id, key, %MoveRequest{} = request)
      when is_binary(id) and is_binary(key) do
    with {:ok, booking} <- own(scope, id) do
      case Idempotency.claim(
             scope,
             @reschedule,
             key,
             MoveRequest.fingerprint(booking.id, request)
           ) do
        {:replay, _row} -> replay_move(scope, booking.id)
        {:error, :key_reused} -> {:error, :idempotency_key_reused}
        {:error, {:in_progress, seconds}} -> {:error, {:idempotency_key_in_use, seconds}}
        {:claimed, claim} -> move_under(scope, booking, key, claim, request)
      end
    end
  end

  @doc """
  The booking `id` if `scope`'s credential made it, or `:not_found`: the
  bookings it may act on as their booker.
  """
  @spec own(Scope.t(), String.t()) :: {:ok, booking()} | {:error, :not_found}
  def own(%Scope{} = scope, id) when is_binary(id) do
    case get(scope, id) do
      {:ok, %{own?: true} = booking} -> {:ok, booking}
      _missing_or_another_credentials -> {:error, :not_found}
    end
  end

  @doc """
  The booking a booker's `capability` names
  (`Tymeslot.BookingApi.BookerCapability`), for the credential that made it.

  `:not_found` for a capability this instance did not sign, one for a
  booking another credential made (the page's other credentials included),
  or one whose booking is gone: one answer for all, so the capability tells
  any other credential nothing. `:link_expired` once the meeting has ended,
  which only the credential that made it is told. A cancelled booking
  resolves as it is.
  """
  @spec resolve(Scope.t(), term()) :: {:ok, booking()} | {:error, :not_found | :link_expired}
  def resolve(%Scope{} = scope, capability) do
    with {:ok, claims} <- BookerCapability.verify(capability),
         true <- claims.credential_id == scope.credential.id,
         {:ok, booking} <- own(scope, claims.booking_id) do
      if BookerCapability.expired?(claims, booking.meeting.end_time, Clock.utc_now()),
        do: {:error, :link_expired},
        else: {:ok, booking}
    else
      _invalid_or_another_credentials -> {:error, :not_found}
    end
  end

  # The key's move was made; the booking is answered as it stands now.
  defp replay_move(scope, id) do
    case get(scope, id) do
      {:ok, booking} -> {:ok, :replayed, booking}
      {:error, :not_found} -> {:error, :not_found}
    end
  end

  # As `book_under/4`: the claim is given back on every path that moved
  # nothing, and a request whose claim was taken over by one that made the
  # move answers with that move.
  defp move_under(scope, booking, key, claim, request) do
    result =
      try do
        move(scope, booking, claim, request)
      catch
        kind, reason ->
          Idempotency.release(claim)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    case result do
      {:ok, meeting} ->
        {:ok, :rescheduled, %{booking | meeting: meeting}}

      {:error, _reason} = error ->
        Idempotency.release(claim)

        case Idempotency.completed_key(scope, @reschedule, key) do
          %RequestSchema{} -> replay_move(scope, booking.id)
          nil -> error
        end
    end
  end

  defp move(scope, %{meeting: meeting}, claim, request) do
    with :ok <- same_length(meeting, request),
         :ok <- moved(meeting, request),
         {:ok, date, label} <- local_slot(request),
         :ok <- charge(:booking_api_reschedule, scope.credential.id) do
      params = %{
        date: date,
        time: label,
        duration: meeting.duration,
        user_timezone: request.timezone
      }

      meeting.uid
      |> Reschedule.execute(params, Scope.owner_id(scope),
        record: &Idempotency.complete(claim, &1.id)
      )
      |> moved_result(Scope.owner_id(scope))
    end
  end

  # The booker's reschedule keeps the booking's length
  # (`Tymeslot.Bookings.Validation.prepare_new_times/4`); a request for
  # another length is refused rather than quietly booked at the old one.
  defp same_length(_meeting, %MoveRequest{duration_minutes: nil}), do: :ok
  defp same_length(%{duration: minutes}, %MoveRequest{duration_minutes: minutes}), do: :ok

  defp same_length(%{duration: minutes}, _request),
    do:
      validation(
        "duration_minutes",
        "must be the booking's length (#{minutes} minutes): a reschedule keeps it"
      )

  # A move to the time the booking already has would only send everyone the
  # same time again. A booking whose host asked for another time has given
  # its slot up, so the booker may take the same time back.
  defp moved(%{reschedule_requested_at: %DateTime{}}, _request), do: :ok

  defp moved(%{start_time: start}, %MoveRequest{start: start_requested}) do
    if DateTime.compare(start, start_requested) == :eq,
      do: validation("start", "is the booking's current start"),
      else: :ok
  end

  defp moved_result({:ok, %MeetingSchema{} = meeting}, _owner_id), do: {:ok, meeting}
  defp moved_result({:error, reason}, owner_id), do: {:error, reschedule_error(reason, owner_id)}

  # The booker's reschedule's classified reasons (`Tymeslot.Bookings.Errors`),
  # as the API's errors.
  defp reschedule_error(:meeting_not_found, _owner_id), do: :not_found
  defp reschedule_error({:not_reschedulable, state}, _owner_id), do: {:not_reschedulable, state}
  defp reschedule_error(:managed_by_host, _owner_id), do: {:not_reschedulable, :managed_by_host}

  defp reschedule_error(:group_meeting_not_reschedulable, _owner_id),
    do: {:not_reschedulable, :group}

  defp reschedule_error(:availability_unverifiable, owner_id),
    do: Errors.classify_availability_error(:availability_unverifiable, owner_id)

  # Anything else is a failure the booker's reschedule does not expect, and
  # its reason is logged here, where it is still known.
  defp reschedule_error(reason, _owner_id) do
    case creation_error(reason) do
      error when error in [:booking_failed, :not_found] -> unexpected(reason)
      {:unsupported_meeting_type, _reason} -> unexpected(reason)
      error -> error
    end
  end

  defp unexpected(reason) do
    Logger.error("Booking API reschedule failed", reason: LogFormat.reason(reason))
    :reschedule_failed
  end

  @doc """
  Cancels the booking `id` on `scope`'s page on its booker's behalf, with
  `request`'s reason. Only the credential that made the booking may cancel
  it, as only it may move it (`own/2`). The page's other credentials still
  read it (`get/2`).

  `{:ok, :cancelled, booking}` when this call cancelled it,
  `{:ok, :already_cancelled, booking}` when it was cancelled before (by the
  booker, the host, a decline or an earlier call); either way `booking` is
  the booking as it is now.
  """
  @spec cancel(Scope.t(), String.t(), CancelRequest.t()) ::
          {:ok, :cancelled | :already_cancelled, booking()} | {:error, cancel_error()}
  def cancel(%Scope{} = scope, id, %CancelRequest{} = request) when is_binary(id) do
    with {:ok, booking} <- own(scope, id) do
      cancel_booking(booking, request.reason, :first)
    end
  end

  defp cancel_booking(
         %{meeting: %MeetingSchema{status: :cancelled}} = booking,
         _reason,
         _attempt
       ),
       do: {:ok, :already_cancelled, booking}

  defp cancel_booking(%{meeting: meeting} = booking, reason, attempt) do
    case Cancel.execute(meeting, reason: reason) do
      {:ok, cancelled} ->
        {:ok, :cancelled, %{booking | meeting: cancelled}}

      # A concurrent cancel, decline or expiry won the race.
      {:error, :already_cancelled} ->
        settled(booking)

      # The host approved a held request between the read and the
      # withdrawal: it is a confirmed booking now, cancelled as one.
      {:error, :not_awaiting_approval} when attempt == :first ->
        with {:ok, current} <- reload(booking), do: cancel_booking(current, reason, :retry)

      {:error, refusal} ->
        refused(refusal)
    end
  end

  defp settled(booking) do
    with {:ok, %{meeting: current} = booking} <- reload(booking) do
      case Policy.can_cancel_meeting?(current) do
        {:error, :already_cancelled} -> {:ok, :already_cancelled, booking}
        {:error, refusal} -> refused(refusal)
        :ok -> {:error, :cancel_failed}
      end
    end
  end

  defp reload(%{meeting: meeting} = booking) do
    case MeetingQueries.get_meeting(meeting.id) do
      {:ok, current} -> {:ok, %{booking | meeting: current}}
      {:error, :not_found} -> {:error, :not_found}
    end
  end

  defp refused({:not_cancellable, state}), do: {:error, {:not_cancellable, state}}
  defp refused(:group_meeting_not_cancellable), do: {:error, {:not_cancellable, :group}}
  defp refused(:managed_by_host), do: {:error, {:not_cancellable, :managed_by_host}}
  defp refused(_failure), do: {:error, :cancel_failed}

  # A key is scoped to one credential, so a replay is always the asking
  # credential's own booking.
  defp replay(%RequestSchema{} = row) do
    case MeetingQueries.get_meeting(row.meeting_id) do
      {:ok, meeting} -> {:ok, :replayed, %{id: row.id, meeting: meeting, own?: true}}
      {:error, :not_found} -> {:error, :not_found}
    end
  end

  defp meeting(%RequestSchema{meeting_id: meeting_id}, owner_id) do
    case MeetingQueries.get_meeting(meeting_id) do
      {:ok, %MeetingSchema{organizer_user_id: ^owner_id} = meeting} -> {:ok, meeting}
      _missing_or_foreign -> :error
    end
  end

  # The claim is given back on every path that made no booking, raises,
  # exits and throws included, so the key's next request runs again rather
  # than waiting out the lease. A booking that committed has completed the
  # claim, which `release/1` then leaves alone.
  #
  # A request that outran its lease can fail because the request that took
  # its key over booked the slot: the key then has a booking, and this
  # request answers with it rather than with the failure.
  defp book_under(scope, key, claim, request) do
    result =
      try do
        book(scope, claim, request)
      catch
        kind, reason ->
          Idempotency.release(claim)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    case result do
      {:ok, meeting} ->
        {:ok, :created, %{id: claim.id, meeting: meeting, own?: true}}

      {:error, _reason} = error ->
        Idempotency.release(claim)

        case Idempotency.completed_key(scope, @operation, key) do
          %RequestSchema{} = row -> replay(row)
          nil -> error
        end
    end
  end

  defp book(scope, claim, request) do
    with {:ok, meeting_type} <- Catalog.fetch(scope, request.meeting_type_id),
         :ok <- supported(meeting_type),
         {:ok, duration} <- duration(meeting_type, request),
         :ok <- location(meeting_type, request),
         {:ok, snapshot, answers} <- answers(meeting_type, request),
         {:ok, guests} <- guests(meeting_type, request),
         {:ok, date, label} <- local_slot(request),
         :ok <- rate_limit(scope, request) do
      checked = %{
        meeting_type: meeting_type,
        date: date,
        label: label,
        duration: duration,
        snapshot: snapshot,
        answers: answers,
        guests: guests
      }

      scope
      |> meeting_params(request, checked)
      |> Create.execute(form_data(request),
        with_video_room: true,
        record: &Idempotency.complete(claim, &1.id)
      )
      |> created()
    end
  end

  # What the booking page's submit hands `Create.execute/3`, built from the
  # request once every check above has passed.
  defp meeting_params(scope, request, checked) do
    %{
      date: checked.date,
      time: checked.label,
      duration: checked.duration,
      user_timezone: request.timezone,
      organizer_user_id: Scope.owner_id(scope),
      meeting_type_id: checked.meeting_type.id,
      booking_page_id: scope.page.id,
      brand_key: brand_key(scope),
      attendee_locale: request.attendee.locale,
      custom_fields_snapshot: checked.snapshot,
      custom_field_answers: checked.answers,
      guest_emails: checked.guests,
      location_option_id: request.location[:option_id],
      location_phone: request.location[:phone],
      location_video_integration_id: request.location[:video_integration_id],
      location_venue_id: request.location[:venue_id]
    }
  end

  defp form_data(%BookingRequest{attendee: attendee}) do
    %{"name" => attendee.name, "email" => attendee.email, "message" => attendee.message}
  end

  defp supported(meeting_type) do
    case Catalog.supported(meeting_type) do
      :ok -> :ok
      {:error, reason} -> {:error, {:unsupported_meeting_type, reason}}
    end
  end

  defp duration(meeting_type, request) do
    case Catalog.duration(meeting_type, request.duration_minutes) do
      {:ok, minutes} ->
        {:ok, minutes}

      {:error, :not_offered} ->
        validation("duration_minutes", "is not a length this meeting type offers")
    end
  end

  defp location(meeting_type, request) do
    case LocationValidation.validate(meeting_type, request.location) do
      :ok -> :ok
      {:error, field, message} -> validation("location.#{field}", message)
    end
  end

  # Answers are checked against the snapshot the booking will store, by the
  # rules the booking page applies; an answer to a question the type does
  # not ask is refused rather than dropped.
  defp answers(meeting_type, request) do
    snapshot = Catalog.questions(meeting_type)
    known = MapSet.new(snapshot, & &1["id"])

    case Enum.reject(Map.keys(request.answers), &MapSet.member?(known, &1)) do
      [] ->
        case CustomFields.validate_answers(snapshot, request.answers) do
          {:ok, answers} -> {:ok, snapshot, answers}
          {:error, errors} -> {:error, {:validation, prefixed("answers.", errors)}}
        end

      unknown ->
        {:error,
         {:validation, Map.new(unknown, &{"answers.#{&1}", ["is not a question of this type"]})}}
    end
  end

  defp guests(_meeting_type, %{guests: []}), do: {:ok, []}

  defp guests(meeting_type, %{guests: guests, attendee: %{email: email}}) do
    limit = Catalog.guest_limit(meeting_type)
    normalised = Enum.map(guests, &(&1 |> String.trim() |> String.downcase()))

    cond do
      limit == 0 ->
        validation("guests", "this meeting type does not take guests")

      length(Enum.uniq(normalised)) > limit ->
        validation("guests", "at most #{limit} guests")

      not Enum.all?(normalised, &Guests.valid_email?/1) ->
        validation("guests", "must all be valid email addresses")

      String.downcase(email) in normalised ->
        validation("guests", "must not include the attendee")

      true ->
        {:ok, Guests.sanitize_emails(normalised, email, limit)}
    end
  end

  defp local_slot(request) do
    case Slots.local_slot(request.start, request.timezone) do
      {:ok, date, label} -> {:ok, date, label}
      :error -> {:error, {:slot_unavailable, :not_offered}}
    end
  end

  # Charged only for a booking about to be attempted: a replay or a request
  # refused above books nothing. The per-attendee limit is the booking
  # page's own, so the API is no way round it.
  defp rate_limit(scope, request) do
    with :ok <- charge(:booking_api_create, scope.credential.id) do
      charge(:booking_recipient, request.attendee.email)
    end
  end

  defp charge(limit, key) do
    case RateLimiter.check(limit, key) do
      :ok -> :ok
      {:error, :rate_limited, message} -> {:error, {:rate_limited, message}}
    end
  end

  defp brand_key(scope) do
    case Catalog.brand(scope) do
      nil -> nil
      brand -> brand.key
    end
  end

  defp created({:ok, %MeetingSchema{} = meeting}), do: {:ok, meeting}
  defp created({:error, reason}), do: {:error, creation_error(reason)}

  # The booking page's classified reasons (`Tymeslot.Bookings.Errors`), as
  # the API's errors.
  defp creation_error(:slot_taken), do: {:slot_unavailable, :taken}
  defp creation_error(:booking_limit_reached), do: {:slot_unavailable, :booking_limit_reached}
  defp creation_error(:in_past), do: {:slot_unavailable, :in_past}
  defp creation_error({:too_soon, _hours}), do: {:slot_unavailable, :too_soon}
  defp creation_error({:too_far_ahead, _days}), do: {:slot_unavailable, :too_far_ahead}
  defp creation_error(:invalid_datetime), do: {:slot_unavailable, :not_offered}
  defp creation_error(:meeting_type_inactive), do: :not_found
  defp creation_error(:meeting_type_not_found), do: :not_found
  defp creation_error(:host_not_found), do: :not_found
  defp creation_error(:unsupported_meeting_type), do: {:unsupported_meeting_type, :changed}
  defp creation_error(:payments_unavailable), do: {:unsupported_meeting_type, :paid}
  defp creation_error(:availability_unverifiable), do: :availability_unverifiable
  defp creation_error(:host_calendar_disconnected), do: :host_calendar_disconnected
  defp creation_error(:idempotency_claim_lost), do: {:idempotency_key_in_use, 1}
  defp creation_error(_other), do: :booking_failed

  defp validation(field, message), do: {:error, {:validation, %{field => [message]}}}

  defp prefixed(prefix, errors),
    do: Map.new(errors, fn {field, message} -> {prefix <> to_string(field), [message]} end)
end
