defmodule TymeslotWeb.Live.Scheduling.BrandPage do
  @moduledoc """
  Holds the public booking flow to the host its page belongs on, once the
  address is settled (`TymeslotWeb.Live.Scheduling.PageAddress`) and the
  organiser resolved (`TymeslotWeb.Themes.Core.Dispatcher`).

    * On a brand's host (`TymeslotWeb.BrandScope`), only the brand's page:
      the owner's own page at `/<username>` leads to it, and any other page,
      or any other organiser, is not found. A booking made here is the
      brand's (`meetings.brand_key`), so its page must be the brand's too.
    * On the canonical host, a page a brand shows moves to the brand's host,
      once that hostname is verified, at the same step of the flow; an
      owner's verified preview and a reschedule stay where they are opened.
      Until the hostname is verified the page goes on being served here,
      unbranded, as before. A booking of a verified brand's page made here
      anyway is refused (`Tymeslot.Bookings.Create`).

  Without brands configured, everything goes ahead.
  """

  alias Tymeslot.BookingPages
  alias Tymeslot.Brands
  alias Tymeslot.Brands.Brand
  alias Tymeslot.Brands.Verifications
  alias TymeslotWeb.BrandScope
  alias TymeslotWeb.Live.Scheduling.PageAddress
  alias TymeslotWeb.Live.Scheduling.PreviewToken

  @doc """
  `:ok` to go ahead with `profile` (as the settled `params` resolved it,
  through a page or not), `{:redirect, path}` within this host,
  `{:redirect_external, url}` to the brand's host, or `:not_found`.
  """
  @spec check(Brand.t() | nil, map(), map(), atom()) ::
          :ok | {:redirect, String.t()} | {:redirect_external, String.t()} | :not_found
  def check(nil, profile, params, action) do
    with true <- Brands.enabled?(),
         false <- stays_on_canonical?(params, profile),
         %Brand{} = brand <- profile |> BookingPages.page_id() |> Brands.by_page_id(),
         true <- Verifications.verified?(brand, :host) do
      {:redirect_external, BrandScope.brand_url(brand, PageAddress.path_for(params, action))}
    else
      _stays_here -> :ok
    end
  end

  def check(%Brand{booking_page_id: page_id} = brand, profile, params, action) do
    case BookingPages.page_id(profile) do
      ^page_id -> :ok
      nil -> owners_page(brand, profile, params, action)
      _another_page -> :not_found
    end
  end

  # An owner's verified preview stays where the dashboard opened it. A
  # reschedule stays too: every booking's links are served on the canonical
  # host, and a booking of no brand, or another, could not be moved on the
  # brand's.
  defp stays_on_canonical?(params, profile) do
    owner_preview?(params, profile) or Map.has_key?(params, "reschedule_meeting_uid") or
      Map.has_key?(params, "reschedule_seat_token")
  end

  defp owner_preview?(%{"preview_token" => token}, %{user_id: user_id}),
    do: PreviewToken.owner?(token, user_id)

  defp owner_preview?(_params, _profile), do: false

  # The owner's own address on the brand's host leads to the brand's page, at
  # the same step and with the same query (a reschedule's own link is
  # `/<username>?reschedule_meeting_uid=…`); anyone else's is not here.
  defp owners_page(brand, %{id: profile_id}, params, action) do
    case Brands.page(brand) do
      {:ok, %{profile_id: ^profile_id, slug: slug}, _username} ->
        {:redirect, PageAddress.path_for(Map.put(params, "page", slug), action)}

      _not_the_owner ->
        :not_found
    end
  end

  defp owners_page(_brand, _profile, _params, _action), do: :not_found

  @doc """
  Whether a patch has taken the flow out from under the address the view
  was mounted for (`<username>` or `<username>/<page>`): `url`'s path no
  longer starts with it, so it has to be mounted, and checked, again.
  Read from the URL rather than the route's params, which name a page only
  once `PageAddress` has settled them. Never while no brand is configured.
  """
  @spec moved?(String.t(), String.t() | nil) :: boolean()
  def moved?(url, mounted_address) when is_binary(url) and is_binary(mounted_address) do
    Brands.enabled?() and not List.starts_with?(segments(url), segments(mounted_address))
  end

  def moved?(_url, _no_address), do: false

  defp segments(path_or_url) do
    (URI.parse(path_or_url).path || "")
    |> String.split("/", trim: true)
    |> Enum.map(&(&1 |> URI.decode() |> String.downcase()))
  end
end
