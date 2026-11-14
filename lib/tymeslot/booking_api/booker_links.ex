defmodule Tymeslot.BookingApi.BookerLinks do
  @moduledoc """
  The booker's reschedule and cancel links for a booking made through the
  REST booking API: to the agent that made it, not to the booking page.

  An agent books on its booker's behalf, and the booking page may not be
  open to the booker at all (an operator can keep every host behind an
  access gateway and let only agents in). So the booker's mail sends them
  back to the agent: its manage URL with a capability for the booking
  (`Tymeslot.BookingApi.BookerCapability`) and the change they asked for:

      <manage_url>?capability=<capability>&intent=reschedule
      <manage_url>?capability=<capability>&intent=cancel

  The agent resolves the capability with its own credential
  (`Tymeslot.BookingApi.Bookings.resolve/2`) and then cancels or moves the
  booking. `intent` only preselects the change: a link is fetched by mail
  scanners and previews, so the agent acts only once the booker confirms.

  The manage URL is the booking's brand's (`Tymeslot.Brands.Brand`), or the
  instance's for an unbranded booking (`Tymeslot.BookingApi.default_manage_url/0`).
  A booking not made through the API, and a group booking, keeps the booking
  page's links.

  A booking made through the API with no manage URL for it fails closed: its
  booker gets no change links at all, never the booking page's, and the
  operator is told what to set (`missing_manage_url/1`), in the log each time
  such a mail is built and when a credential is issued for the page
  (`Tymeslot.Release.BookingApi.issue/3`). The booker can still reply to the
  host.
  """

  alias Tymeslot.BookingApi
  alias Tymeslot.BookingApi.BookerCapability
  alias Tymeslot.BookingApi.RequestQueries
  alias Tymeslot.BookingApi.RequestSchema
  alias Tymeslot.Brands
  alias Tymeslot.Brands.Brand
  alias Tymeslot.Meetings.MeetingSchema

  require Logger

  # The operation whose completed record marks a booking the API made
  # (`Tymeslot.BookingApi.Bookings.create/3`).
  @create "bookings:create"

  @type links :: %{reschedule_url: String.t(), cancel_url: String.t()}

  @doc """
  The agent's links for `meeting`'s booker; `:none` when the booker keeps
  the booking page's links; `{:error, :no_manage_url}`, logged with what the
  operator must set, for a booking made through the API with no manage URL
  for it, whose booker then gets no change links.
  """
  @spec for_meeting(map()) :: {:ok, links()} | :none | {:error, :no_manage_url}
  def for_meeting(
        %MeetingSchema{__meta__: %{state: :loaded}, id: id, end_time: %DateTime{} = ends_at} =
          meeting
      )
      when is_binary(id) do
    with false <- group?(meeting),
         %RequestSchema{} = record <- RequestQueries.completed_by_meeting(id, @create) do
      case manage_url(meeting) do
        manage_url when is_binary(manage_url) ->
          capability = BookerCapability.sign(record.id, record.credential_id, ends_at)

          {:ok,
           %{
             reschedule_url: link(manage_url, capability, "reschedule"),
             cancel_url: link(manage_url, capability, "cancel")
           }}

        nil ->
          Logger.error(
            "Booking API booking has no manage URL, so its booker's mail carries no " <>
              "change links. " <> fix(Map.get(meeting, :brand_key)),
            meeting_id: id
          )

          {:error, :no_manage_url}
      end
    else
      _booking_page_links -> :none
    end
  end

  # A meeting not read from the database (a preview, or a template's test)
  # was not made through the API.
  def for_meeting(_unsaved), do: :none

  @doc """
  What the operator must set so that bookings made through the API on the
  booking page `page_id` give their bookers change links, or nil when that
  page has a manage URL. For a page a brand shows, the brand's
  `manage_url`; otherwise `SYNANTESIS_BOOKING_API_MANAGE_URL`.
  """
  @spec missing_manage_url(integer()) :: String.t() | nil
  def missing_manage_url(page_id) when is_integer(page_id) do
    case Brands.by_page_id(page_id) do
      %Brand{manage_url: url} when is_binary(url) -> nil
      %Brand{key: key} -> fix(key)
      nil -> if BookingApi.default_manage_url(), do: nil, else: fix(nil)
    end
  end

  defp fix(nil), do: "Set SYNANTESIS_BOOKING_API_MANAGE_URL to the agent's manage URL."

  defp fix(key),
    do:
      "Set manage_url for brand #{inspect(key)} in SYNANTESIS_BRANDS_FILE to the agent's " <>
        "manage URL."

  @doc """
  The manage URL for `meeting`'s booker: its brand's, or the instance's
  for an unbranded booking. nil when there is none, and for a booking
  whose brand is no longer configured.
  """
  @spec manage_url(map()) :: String.t() | nil
  def manage_url(meeting) do
    case Map.get(meeting, :brand_key) do
      nil ->
        BookingApi.default_manage_url()

      key ->
        case Brands.get(key) do
          %Brand{manage_url: url} -> url
          nil -> nil
        end
    end
  end

  # A group slot's people act through their own seat links.
  defp group?(meeting) do
    case Map.get(meeting, :capacity) do
      capacity when is_integer(capacity) and capacity > 1 -> true
      _one_to_one -> false
    end
  end

  defp link(manage_url, capability, intent) do
    uri = URI.parse(manage_url)
    added = URI.encode_query([{"capability", capability}, {"intent", intent}])

    query =
      case uri.query do
        query when query in [nil, ""] -> added
        query -> query <> "&" <> added
      end

    URI.to_string(%{uri | query: query})
  end
end
