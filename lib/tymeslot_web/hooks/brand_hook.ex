defmodule TymeslotWeb.Hooks.BrandHook do
  @moduledoc """
  Resolves the brand of the host a public LiveView was reached on
  (`Tymeslot.Brands`) into `:booking_brand` (`TymeslotWeb.BrandScope`), on
  every mount, for the live sessions a brand's host serves.

  The host is read from the transport the mount came over
  (`get_connect_info(socket, :uri)`): the HTTP request on the first render,
  the websocket or long-poll request once connected. The URL a client
  reports when it joins is not used: it is the client's to write, and would
  let a socket opened on one brand's host claim another's page. A host no
  brand has is refused as `TymeslotWeb.Plugs.BrandHost` refuses it.

  On a brand's host the view is also held to the brand's bookings, on mount
  and again on every `handle_params` (a patch can change the query without
  mounting): a booking the URL names (`meeting_uid`, `meeting_id`, or the
  one a reschedule moves, `reschedule_meeting_uid`, `reschedule_seat_token`)
  made under another brand, or under none, is not found here
  (`TymeslotWeb.BrandScope.permits?/3`). Holding the booking flow to the
  brand's page needs the page resolved first, which
  `TymeslotWeb.Themes.Core.Dispatcher` does.
  """

  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, get_connect_info: 2, redirect: 2]

  alias Phoenix.LiveView.Socket
  alias Tymeslot.Brands
  alias TymeslotWeb.BrandScope

  @spec on_mount(:default, map() | :not_mounted_at_router, map(), Socket.t()) ::
          {:cont, Socket.t()} | {:halt, Socket.t()}
  def on_mount(:default, params, _session, socket) do
    case Brands.classify_host(transport_host(socket)) do
      :canonical ->
        {:cont, assign(socket, BrandScope.assign_key(), nil)}

      {:brand, brand} ->
        hold_to_brand!(brand, params_map(params))

        {:cont,
         socket
         |> assign(BrandScope.assign_key(), brand)
         |> attach_hook(:brand_bookings, :handle_params, fn params, _url, socket ->
           hold_to_brand!(brand, params)
           {:cont, socket}
         end)}

      _unverified_or_unknown ->
        {:halt, redirect(socket, external: BrandScope.canonical_url("/"))}
    end
  end

  defp hold_to_brand!(brand, params) do
    unless BrandScope.permits?(brand, "", params),
      do: raise(TymeslotWeb.NotFoundError, "No booking of this brand here")

    :ok
  end

  defp transport_host(socket) do
    case get_connect_info(socket, :uri) do
      %URI{host: host} -> host
      nil -> nil
    end
  end

  defp params_map(params) when is_map(params), do: params
  defp params_map(_not_mounted_at_router), do: %{}
end
