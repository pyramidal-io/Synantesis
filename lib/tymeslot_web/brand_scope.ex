defmodule TymeslotWeb.BrandScope do
  @moduledoc """
  What a request on a brand's host (`Tymeslot.Brands`) may reach.

  The brand is resolved from the host the request itself reached, once per
  request (`TymeslotWeb.Plugs.BrandHost`) and once per LiveView mount
  (`TymeslotWeb.Hooks.BrandHook`), and kept in the `:booking_brand` assign:
  nil on the canonical host.

  A brand's host serves the public booking flow and the pages its bookings
  link to (`brand_route?/1`); everything else, the dashboard and sign-in
  included, lives on the canonical host. The booking flow is further held
  to the brand's own page (`TymeslotWeb.Themes.Core.Dispatcher`), and a
  link's page to the bookings made under the brand (`permits?/3`), so one
  brand's host never shows another brand's booking, or another organiser's
  page.

  On the canonical host nothing is refused: a booking's links stay valid
  there, as they were before brands existed.
  """

  alias Phoenix.LiveView.Socket
  alias Tymeslot.Brands
  alias Tymeslot.Brands.Brand
  alias Tymeslot.Utils.UrlBuilder

  @assign :booking_brand

  # The router's routes a brand's host answers. Every other route there is
  # the canonical host's (`TymeslotWeb.Plugs.BrandRoutes`).
  @brand_routes MapSet.new([
                  # The public booking flow (`:username_scheduling`).
                  "/:username",
                  "/:username/thank-you",
                  "/:username/:slug",
                  "/:username/:slug/book",
                  "/:username/:page/thank-you",
                  "/:username/:page/:slug",
                  "/:username/:page/:slug/book",
                  # A booking's own links.
                  "/:username/meeting/:meeting_uid/cancel",
                  "/:username/meeting/:meeting_uid/cancel-confirmed",
                  "/:username/meeting/:meeting_uid/reschedule",
                  "/:username/meeting/:meeting_uid/calendar.ics",
                  "/meeting/:meeting_uid/cancel",
                  "/meeting/:meeting_uid/reschedule",
                  "/seat/:token/cancel",
                  "/seat/:token/reschedule",
                  "/seat/:token/calendar.ics",
                  "/guest/:token/:response",
                  # Where a paid booking's checkout returns.
                  "/themes/:theme_slug/payment-processing/:meeting_id",
                  "/themes/:theme_slug/payment-cancelled/:meeting_id",
                  # Served inside a refused embed, and the container's probe.
                  "/embed-unavailable",
                  "/healthcheck"
                ])

  @doc "The assign the request's brand is kept in."
  @spec assign_key() :: :booking_brand
  def assign_key, do: @assign

  @doc "The brand of the host `conn` or `socket` was served on, nil on the canonical host."
  @spec brand(Plug.Conn.t() | Socket.t()) :: Brand.t() | nil
  def brand(%Plug.Conn{assigns: assigns}), do: Map.get(assigns, @assign)
  def brand(%Socket{assigns: assigns}), do: Map.get(assigns, @assign)

  @doc "The key of `brand/1`'s brand, or nil."
  @spec brand_key(Plug.Conn.t() | Socket.t()) :: String.t() | nil
  def brand_key(conn_or_socket) do
    case brand(conn_or_socket) do
      %Brand{key: key} -> key
      nil -> nil
    end
  end

  @doc "Whether a brand's host answers the router's `route`."
  @spec brand_route?(String.t()) :: boolean()
  def brand_route?(route) when is_binary(route), do: MapSet.member?(@brand_routes, route)

  @doc """
  Whether a request under `brand` may open every booking `params` name in
  `route` (path and query alike): on a brand's host, only bookings made under
  that brand. That covers a booking's own links and the booking page opened
  to move one (`reschedule_meeting_uid`, `reschedule_seat_token`). A link
  naming no booking, or one no booking has (which its page answers as not
  found), is not this check's to refuse; nor is anything on the canonical
  host (`brand` nil).
  """
  @spec permits?(Brand.t() | nil, String.t(), map()) :: boolean()
  def permits?(nil, _route, _params), do: true

  def permits?(%Brand{key: key}, route, params) do
    route
    |> references(params)
    |> Enum.all?(fn {kind, value} ->
      case Brands.booking_brand(kind, value) do
        {:ok, ^key} -> true
        {:ok, _other_brand_or_none} -> false
        :not_found -> true
      end
    end)
  end

  # Every booking the request names, by how it names it.
  defp references(route, params) do
    named = [
      {:uid, params["meeting_uid"]},
      {:id, params["meeting_id"]},
      {:uid, params["reschedule_meeting_uid"]},
      {:seat_token, params["reschedule_seat_token"]},
      {:seat_token, if(String.starts_with?(route, "/seat/"), do: params["token"])},
      {:guest_token, if(String.starts_with?(route, "/guest/"), do: params["token"])}
    ]

    Enum.filter(named, fn {_kind, value} -> is_binary(value) and value != "" end)
  end

  @doc "`path` (with its query) on the canonical host."
  @spec canonical_url(String.t()) :: String.t()
  def canonical_url("/" <> _rest = path), do: UrlBuilder.base_url() <> path

  @doc "`path` (with its query) on `brand`'s host."
  @spec brand_url(Brand.t(), String.t()) :: String.t()
  def brand_url(%Brand{} = brand, "/" <> _rest = path), do: Brand.origin(brand) <> path
end
