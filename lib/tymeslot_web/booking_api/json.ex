defmodule TymeslotWeb.BookingApi.JSON do
  @moduledoc """
  The response bodies of the REST booking API (docs/BOOKING_API.md).

  Every timestamp is RFC 3339 in UTC (`2026-11-12T13:00:00Z`). A booking's
  `timezone` is the booker's, which its mail is written in.

  Only what a client needs to show and manage a booking is returned: no
  attendee data and no organiser data. A booking's id is not the meeting's
  uid, which is the booker's bearer capability.

  Two fields go only to the credential that made the booking: `links`, the
  booker's own cancel, reschedule and calendar links on the booking page (on
  the brand's host for a branded booking; the booker's mail may send them to
  the agent instead, `Tymeslot.BookingApi.BookerLinks`),
  which carry that uid and so let their holder act as the booker; and
  `location.display`, which can hold the booker's phone number. Any other
  credential of the page reads them as null.
  """

  alias Tymeslot.BookingApi.Catalog
  alias Tymeslot.BookingApi.CredentialSchema
  alias Tymeslot.BookingApi.Scope
  alias Tymeslot.Bookings.MeetingLinks
  alias Tymeslot.Brands
  alias Tymeslot.Brands.Brand
  alias Tymeslot.Meetings.MeetingSchema
  alias Tymeslot.MeetingTypes.MeetingTypeSchema

  @doc "The credential a request was made with, and the page it reaches."
  @spec credential(Scope.t()) :: map()
  def credential(%Scope{credential: %CredentialSchema{} = credential, page: page} = scope) do
    %{
      data: %{
        id: credential.id,
        label: credential.label,
        operations: credential.operations,
        expires_at: iso(credential.expires_at),
        page: %{id: page.id, name: page.name, slug: page.slug, brand: brand(Catalog.brand(scope))}
      }
    }
  end

  defp brand(nil), do: nil
  defp brand(%Brand{} = brand), do: %{key: brand.key, name: brand.name, host: brand.host}

  @doc "The meeting types a page offers."
  @spec meeting_types([MeetingTypeSchema.t()]) :: map()
  def meeting_types(meeting_types), do: %{data: Enum.map(meeting_types, &meeting_type/1)}

  defp meeting_type(%MeetingTypeSchema{} = meeting_type) do
    {bookable, reason} =
      case Catalog.supported(meeting_type) do
        :ok -> {true, nil}
        {:error, reason} -> {false, Atom.to_string(reason)}
      end

    guest_limit = Catalog.guest_limit(meeting_type)

    %{
      id: meeting_type.id,
      slug: meeting_type.slug,
      name: meeting_type.name,
      description: meeting_type.description,
      duration_minutes: meeting_type.duration_minutes,
      durations: Catalog.lengths(meeting_type),
      requires_approval: meeting_type.requires_approval == true,
      bookable: bookable,
      unsupported_reason: reason,
      guests: %{allowed: guest_limit > 0, max: guest_limit},
      locations: Enum.map(Catalog.locations(meeting_type), &location/1),
      questions: Enum.map(Catalog.questions(meeting_type), &question/1)
    }
  end

  defp location(%{option: option} = location) do
    %{
      id: option.id,
      kind: Atom.to_string(option.kind),
      label: option.label,
      asks_for_phone: location.asks_for_phone,
      video_providers:
        Enum.map(location.video_providers, &%{id: &1.id, name: &1.name, provider: &1.provider}),
      venues: Enum.map(location.venues, &%{id: &1.id, name: &1.name, description: &1.description})
    }
  end

  @question_fields ~w(id type label help_text required options min max body)

  defp question(definition) do
    definition
    |> Map.take(@question_fields)
    |> Map.put_new("required", false)
  end

  @doc "The free times of a meeting type over a range."
  @spec availability(map()) :: map()
  def availability(%{slots: slots} = result) do
    %{
      data: %{
        meeting_type_id: result.meeting_type_id,
        timezone: result.timezone,
        duration_minutes: result.duration_minutes,
        from: Date.to_iso8601(result.from),
        to: Date.to_iso8601(result.to),
        slots: Enum.map(slots, &%{start: iso(&1.start), end: iso(&1.end)})
      }
    }
  end

  @doc """
  A booking made through the API, as `GET`, `POST` and a reschedule return
  it. `links` and `location.display` only for the credential that made it
  (`own?`). `reschedule_requested_at` is when the host asked the booker to
  pick another time (`Tymeslot.Bookings.RescheduleRequest`), until a move
  answers it.
  """
  @spec booking(%{id: String.t(), meeting: MeetingSchema.t(), own?: boolean()}, Scope.t()) ::
          map()
  def booking(%{id: id, meeting: %MeetingSchema{} = meeting, own?: own?}, %Scope{} = scope) do
    %{
      data: %{
        id: id,
        page_id: scope.page.id,
        status: Atom.to_string(meeting.status),
        meeting_type: %{id: meeting.meeting_type_id, name: meeting.meeting_type},
        start: iso(meeting.start_time),
        end: iso(meeting.end_time),
        duration_minutes: meeting.duration,
        timezone: meeting.attendee_timezone,
        approval: approval(meeting),
        reschedule_requested_at: iso(meeting.reschedule_requested_at),
        location: %{
          kind: kind(meeting.location_kind),
          display: if(own?, do: meeting.location)
        },
        links: if(own?, do: links(meeting, scope)),
        cancelled_at: iso(meeting.cancelled_at),
        created_at: iso(meeting.inserted_at)
      }
    }
  end

  defp links(meeting, scope) do
    links = MeetingLinks.for_meeting(meeting, scope.profile)

    %{
      cancel: links.cancel_url,
      reschedule: links.reschedule_url,
      calendar: calendar_url(meeting, scope)
    }
  end

  defp approval(%MeetingSchema{approval_requested_at: nil}), do: nil

  defp approval(%MeetingSchema{} = meeting) do
    %{
      requested_at: iso(meeting.approval_requested_at),
      deadline_at: iso(meeting.approval_deadline_at)
    }
  end

  # The booker's calendar file, on the host the booking's other links use.
  defp calendar_url(%MeetingSchema{uid: uid} = meeting, %Scope{profile: %{username: username}})
       when is_binary(username) and is_binary(uid) do
    Brands.origin_for(meeting) <> "/#{username}/meeting/#{uid}/calendar.ics"
  end

  defp calendar_url(_meeting, _scope), do: nil

  defp kind(nil), do: nil
  defp kind(kind), do: Atom.to_string(kind)

  defp iso(nil), do: nil

  defp iso(%DateTime{} = datetime),
    do: datetime |> DateTime.shift_zone!("Etc/UTC") |> DateTime.to_iso8601()
end
