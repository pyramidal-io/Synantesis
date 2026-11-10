defmodule Tymeslot.BookingApi.Catalog do
  @moduledoc """
  The meeting types a credential's booking page offers through the REST
  booking API, and what each one asks of a booking.

  The page's types are the ones its public start page lists
  (`Tymeslot.BookingPages.list_meeting_types/1`): listed on the page, active,
  and offered. A type that is not among them is not found, whoever owns it,
  so the API never reaches a type the page itself does not show.

  The initial API books free one-to-one types, including those that hold
  bookings for the host's approval (`supported/1`). Paid and group types are
  listed so a client can see them, but marked unsupported and refused.
  """

  alias Tymeslot.BookingApi.Scope
  alias Tymeslot.BookingPages
  alias Tymeslot.Brands
  alias Tymeslot.Brands.Brand
  alias Tymeslot.CustomFields
  alias Tymeslot.Meetings.Guests
  alias Tymeslot.MeetingTypes
  alias Tymeslot.MeetingTypes.Lengths
  alias Tymeslot.MeetingTypes.LocationSelection
  alias Tymeslot.MeetingTypes.MeetingTypeSchema

  @typedoc "Why a listed type cannot be booked through the API."
  @type unsupported_reason :: :paid | :group

  @doc "The meeting types `scope`'s page offers, in the page's order."
  @spec list(Scope.t()) :: [MeetingTypeSchema.t()]
  def list(%Scope{page: page}), do: BookingPages.list_meeting_types(page)

  @doc "The meeting type `id` among those `scope`'s page offers."
  @spec fetch(Scope.t(), term()) :: {:ok, MeetingTypeSchema.t()} | {:error, :not_found}
  def fetch(%Scope{} = scope, id) when is_integer(id) do
    case Enum.find(list(scope), &(&1.id == id)) do
      nil -> {:error, :not_found}
      meeting_type -> {:ok, meeting_type}
    end
  end

  def fetch(_scope, _id), do: {:error, :not_found}

  @doc """
  `:ok` when the API can book `meeting_type`, otherwise why not. Approval
  is supported: such a booking is made held, as on the booking page.
  """
  @spec supported(MeetingTypeSchema.t()) :: :ok | {:error, unsupported_reason()}
  def supported(%MeetingTypeSchema{} = meeting_type) do
    cond do
      meeting_type.payment_required == true -> {:error, :paid}
      MeetingTypeSchema.group?(meeting_type) -> {:error, :group}
      true -> :ok
    end
  end

  @doc "The lengths, in minutes, a booking of `meeting_type` may take."
  @spec lengths(MeetingTypeSchema.t()) :: [pos_integer()]
  def lengths(meeting_type), do: Lengths.offered(meeting_type)

  @doc """
  The length of a booking of `meeting_type`: `requested` when the type
  offers it, the type's own length when nothing was asked for.
  """
  @spec duration(MeetingTypeSchema.t(), pos_integer() | nil) ::
          {:ok, pos_integer()} | {:error, :not_offered}
  def duration(%MeetingTypeSchema{duration_minutes: minutes}, nil), do: {:ok, minutes}

  def duration(meeting_type, requested) when is_integer(requested) do
    if Lengths.offers?(meeting_type, requested),
      do: {:ok, requested},
      else: {:error, :not_offered}
  end

  @doc """
  The questions a booking of `meeting_type` answers: the snapshot the
  booking stores (`Tymeslot.CustomFields.snapshot_for/1`).
  """
  @spec questions(MeetingTypeSchema.t()) :: [map()]
  def questions(meeting_type), do: CustomFields.snapshot_for(meeting_type)

  @doc """
  Where a booking of `meeting_type` may be held: each location with the
  video providers and venues it offers.
  """
  @spec locations(MeetingTypeSchema.t()) :: [map()]
  def locations(meeting_type) do
    video = MeetingTypes.location_video_choices(meeting_type)
    venues = MeetingTypes.location_venue_choices(meeting_type)

    meeting_type
    |> LocationSelection.options()
    |> Enum.map(fn option ->
      %{
        option: option,
        asks_for_phone: LocationSelection.asks_for_phone?(option),
        video_providers: Map.get(video, option.id, []),
        venues: Map.get(venues, option.id, [])
      }
    end)
  end

  @doc "How many guests a booking of `meeting_type` may add: 0 when it takes none."
  @spec guest_limit(MeetingTypeSchema.t()) :: non_neg_integer()
  def guest_limit(%MeetingTypeSchema{allow_guests: true} = meeting_type),
    do: Guests.limit_for(meeting_type)

  def guest_limit(_meeting_type), do: 0

  @doc """
  The brand `scope`'s page is booked under: the brand showing it from its
  verified host, or nil when the page is booked on the canonical host. The
  same rule the booking page follows (`Tymeslot.Bookings.Create`), so a
  booking through the API carries the links and sender a booking on the
  page's own host would.
  """
  @spec brand(Scope.t()) :: Brand.t() | nil
  def brand(%Scope{page: %{id: page_id}}) do
    if Brands.served_by_brand?(page_id), do: Brands.by_page_id(page_id)
  end
end
