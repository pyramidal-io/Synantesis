defmodule Tymeslot.Brands do
  @moduledoc """
  Branded booking domains: one instance serving several brands from one
  host's scheduling data.

  The operator configures each brand (`Tymeslot.Brands.Config`): a hostname
  that shows one booking page, and the sender its booking mail goes out
  from. Without brands the instance is the single-host instance it always
  was, answering on whatever host reaches it.

  With brands configured:

    * the canonical host (`PHX_HOST`) keeps the dashboard, sign-in, OAuth
      callbacks, webhooks and every unbranded page; a branded page asked
      for there moves to its brand's host;
    * a brand's host serves its page and the bookings made under it, once
      that hostname is verified (`Tymeslot.Brands.Verifications`);
    * any other host is refused (`classify_host/1`).

  A booking made on a brand's host stores the brand's key
  (`meetings.brand_key`). Its attendee-facing links use the brand's origin
  (`origin_for/1`) and its mail goes out from the brand's verified sender
  (`delivery_sender/1`), looked up when the mail is sent, so a renamed or
  deleted page changes neither. A brand whose host or sender is not
  verified, or a key no brand has any more, sends nothing: the mail waits
  until the configuration is fixed rather than going out under another
  identity.

  Two brands of one organiser are two doors to the same schedule:
  availability, booking limits and the per-organiser booking lock know
  nothing of brands. A group meeting type is the exception: a session's
  participants share one meeting, which has one brand, so a group type is
  bookable under a brand only while that brand's page is the one place it
  is offered (`group_type_bookable?/2`).
  """

  alias Tymeslot.BookingPages
  alias Tymeslot.BookingPages.BookingPageQueries
  alias Tymeslot.BookingPages.BookingPageSchema
  alias Tymeslot.Brands.AttributionQueries
  alias Tymeslot.Brands.Brand
  alias Tymeslot.Brands.Config
  alias Tymeslot.Brands.Verifications
  alias Tymeslot.Emails.Sender
  alias Tymeslot.Profiles.ProfileQueries
  alias Tymeslot.Utils.UrlBuilder

  @type host_class :: :canonical | {:brand, Brand.t()} | {:unverified, Brand.t()} | :unknown

  @type unavailable_reason ::
          {:unknown_brand, String.t()}
          | {:host_unverified, String.t()}
          | {:sender_unverified, String.t()}

  @doc "The configured brands."
  @spec list() :: [Brand.t()]
  def list, do: Application.get_env(:tymeslot, :brands, [])

  @doc "Whether any brand is configured. Without one, nothing here applies."
  @spec enabled?() :: boolean()
  def enabled?, do: list() != []

  @doc "The brand with `key`, or nil."
  @spec get(String.t() | nil) :: Brand.t() | nil
  def get(key) when is_binary(key), do: Enum.find(list(), &(&1.key == key))
  def get(_key), do: nil

  @doc "The brand at `host` (any case, trailing dot or not), or nil."
  @spec by_host(String.t() | nil) :: Brand.t() | nil
  def by_host(host) do
    case Config.normalize_host(host) do
      nil -> nil
      normalized -> Enum.find(list(), &(&1.host == normalized))
    end
  end

  @doc "The brand showing the booking page `page_id`, or nil."
  @spec by_page_id(integer() | nil) :: Brand.t() | nil
  def by_page_id(page_id) when is_integer(page_id),
    do: Enum.find(list(), &(&1.booking_page_id == page_id))

  def by_page_id(_page_id), do: nil

  @doc """
  Whether the booking page `page_id` is a brand's, served from the brand's
  verified host: then it is booked there and nowhere else.
  """
  @spec served_by_brand?(integer() | nil) :: boolean()
  def served_by_brand?(page_id) do
    case by_page_id(page_id) do
      %Brand{} = brand -> Verifications.verified?(brand, :host)
      nil -> false
    end
  end

  @doc "The canonical host: the dashboard's, sign-in's and OAuth's."
  @spec canonical_host() :: String.t()
  def canonical_host do
    case URI.parse(UrlBuilder.base_url()) do
      %URI{host: host} when is_binary(host) -> host
      %URI{} -> raise ArgumentError, "the endpoint URL names no host"
    end
  end

  @doc """
  What `host` is to this instance:

    * `:canonical`: the canonical host, or any host at all while no brand
      is configured;
    * `{:brand, brand}`: a brand's verified hostname;
    * `{:unverified, brand}`: a brand's hostname not yet verified, which
      only answers its verification check;
    * `:unknown`: anything else, refused.

  `host` is the request's own `Host` (`conn.host`, or the socket's URI),
  never a forwarded header: no `X-Forwarded-Host` is read anywhere.
  """
  @spec classify_host(String.t() | nil) :: host_class()
  def classify_host(host) do
    if enabled?(), do: classify_configured(host), else: :canonical
  end

  # The canonical host is compared as given, since it need not be a dotted
  # name (`localhost` in development); a brand's always is.
  defp classify_configured(host) when is_binary(host) do
    lowered = host |> String.trim() |> String.downcase() |> String.trim_trailing(".")

    cond do
      lowered == String.downcase(canonical_host()) -> :canonical
      brand = by_host(lowered) -> verified_host(brand)
      true -> :unknown
    end
  end

  defp classify_configured(_no_host), do: :unknown

  defp verified_host(brand) do
    if Verifications.verified?(brand, :host), do: {:brand, brand}, else: {:unverified, brand}
  end

  @doc """
  The origin of the attendee-facing links for a booking with `brand_key`
  (or the booking itself): its brand's, while a brand has that key, else
  the canonical one. Whether the brand may send is `delivery_sender/1`'s
  question, not this one's.
  """
  @spec origin_for(map() | String.t() | nil) :: String.t()
  def origin_for(%{brand_key: key}), do: origin_for(key)

  def origin_for(key) when is_binary(key) do
    case get(key) do
      %Brand{} = brand -> Brand.origin(brand)
      nil -> UrlBuilder.base_url()
    end
  end

  def origin_for(_unbranded), do: UrlBuilder.base_url()

  @doc """
  The booker's link back to the booking page at `address`
  (`BookingPages.address_for_meeting/2`) for `meeting`: on the brand's host
  while the address is still the brand's page, otherwise on the canonical
  host, where the page or the owner's own page goes on being served.
  """
  @spec booking_url(map(), String.t() | nil) :: String.t()
  def booking_url(%{brand_key: key, booking_page_id: page_id}, address)
      when is_binary(key) and is_integer(page_id) and is_binary(address) do
    case get(key) do
      %Brand{booking_page_id: ^page_id} = brand ->
        if String.contains?(address, "/"),
          do: Brand.origin(brand) <> "/" <> address,
          else: UrlBuilder.booking_url(address)

      _not_the_brands_page ->
        UrlBuilder.booking_url(address)
    end
  end

  def booking_url(_meeting, address), do: UrlBuilder.booking_url(address)

  @doc """
  The sender for the mail of a booking with `brand_key`: nil for an
  unbranded booking, which goes out from the instance sender, or the
  brand's own once both its hostname and its sender are verified. A brand
  that cannot send is an error, never the instance sender in its place.

  With no brand configured at all, the operator has turned branded domains
  off (docs/BRANDED_DOMAINS.md, "Roll back"), and every booking's mail goes
  out from the instance sender, as its links go to the canonical host.
  """
  @spec delivery_sender(String.t() | nil) ::
          {:ok, Sender.t() | nil} | {:error, unavailable_reason()}
  def delivery_sender(nil), do: {:ok, nil}

  def delivery_sender(key) when is_binary(key) do
    if enabled?() do
      with {:ok, brand} <- fetch(key),
           :ok <- require_verified(brand, :host),
           :ok <- require_verified(brand, :sender) do
        {:ok, Sender.for_brand(brand)}
      end
    else
      {:ok, nil}
    end
  end

  defp fetch(key) do
    case get(key) do
      nil -> {:error, {:unknown_brand, key}}
      brand -> {:ok, brand}
    end
  end

  defp require_verified(brand, kind) do
    cond do
      Verifications.verified?(brand, kind) -> :ok
      kind == :host -> {:error, {:host_unverified, brand.key}}
      kind == :sender -> {:error, {:sender_unverified, brand.key}}
    end
  end

  @doc """
  The brand's booking page with its owner's username, while the page exists
  and is public: `{:ok, page, username}`. `:error` for a page that is gone,
  is a draft, or whose owner has no username.
  """
  @spec page(Brand.t()) :: {:ok, BookingPageSchema.t(), String.t()} | :error
  def page(%Brand{booking_page_id: page_id}) do
    with %BookingPageSchema{} = page <- BookingPageQueries.get(page_id),
         true <- BookingPages.published?(page),
         %{username: username} when is_binary(username) <-
           ProfileQueries.get_with_user(page.profile_id) do
      {:ok, page, username}
    else
      _gone -> :error
    end
  end

  @doc """
  Whether a group meeting type can be booked under `brand` (nil for the
  canonical host). Under a brand, only while that brand's page is the one
  place offering it: listed on no other page and hidden from the profile's
  own. A session's participants share one meeting, and one meeting has one
  brand, so a type offered both under the brand and elsewhere could seat
  participants of two brands in one session. Unbranded booking is never
  refused here; a session already started under a brand is protected by
  `same_brand?/2` when someone joins it.
  """
  @spec group_type_bookable?(Brand.t() | nil, map()) :: boolean()
  def group_type_bookable?(nil, _meeting_type), do: true

  def group_type_bookable?(%Brand{booking_page_id: page_id}, %{id: type_id, is_private: private?})
      when is_integer(type_id) do
    private? == true and BookingPageQueries.page_ids_for_meeting_type(type_id) == [page_id]
  end

  def group_type_bookable?(%Brand{}, _meeting_type), do: false

  @doc """
  The brand of the booking a public link names: by the meeting's `:uid` or
  `:id`, a group seat's `:seat_token` or a guest's `:guest_token`.
  `{:ok, brand_key}` (nil for an unbranded booking), or `:not_found`.
  """
  @spec booking_brand(:uid | :id | :seat_token | :guest_token, String.t()) ::
          AttributionQueries.result()
  def booking_brand(:uid, uid), do: AttributionQueries.by_meeting_uid(uid)
  def booking_brand(:id, id), do: AttributionQueries.by_meeting_id(id)
  def booking_brand(:seat_token, token), do: AttributionQueries.by_seat_token(token)
  def booking_brand(:guest_token, token), do: AttributionQueries.by_guest_token(token)

  @doc "Whether a booking under `brand_key` may join `meeting`, which has one brand."
  @spec same_brand?(map(), String.t() | nil) :: boolean()
  def same_brand?(%{brand_key: meeting_key}, brand_key), do: meeting_key == brand_key
end
