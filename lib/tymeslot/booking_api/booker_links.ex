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
  A booking gets the booking page's links instead when it was not made
  through the API, when there is no manage URL for it, when it is a group
  booking, or while the API is turned off (the agent could not resolve the
  capability then).
  """

  alias Tymeslot.BookingApi
  alias Tymeslot.BookingApi.BookerCapability
  alias Tymeslot.BookingApi.RequestQueries
  alias Tymeslot.BookingApi.RequestSchema
  alias Tymeslot.Brands
  alias Tymeslot.Brands.Brand

  # The operation whose completed record marks a booking the API made
  # (`Tymeslot.BookingApi.Bookings.create/3`).
  @create "bookings:create"

  @type links :: %{reschedule_url: String.t(), cancel_url: String.t()}

  @doc """
  The agent's links for `meeting`'s booker, or `:none` when the booker
  keeps the booking page's links.
  """
  @spec for_meeting(map()) :: {:ok, links()} | :none
  def for_meeting(%{id: id, end_time: %DateTime{} = ends_at} = meeting) when is_binary(id) do
    with false <- group?(meeting),
         true <- BookingApi.enabled?(),
         manage_url when is_binary(manage_url) <- manage_url(meeting),
         %RequestSchema{} = record <- RequestQueries.completed_by_meeting(id, @create) do
      capability = BookerCapability.sign(record.id, record.credential_id, ends_at)

      {:ok,
       %{
         reschedule_url: link(manage_url, capability, "reschedule"),
         cancel_url: link(manage_url, capability, "cancel")
       }}
    else
      _booking_page_links -> :none
    end
  end

  def for_meeting(_unsaved), do: :none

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
