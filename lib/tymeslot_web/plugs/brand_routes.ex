defmodule TymeslotWeb.Plugs.BrandRoutes do
  @moduledoc """
  Keeps a brand's host to the routes it serves, just before the router
  (`TymeslotWeb.BrandScope.brand_route?/1`). Does nothing off a brand's host.

    * `/` opens the brand's booking page, which is the whole point of the
      host; with the page gone or a draft, there is nothing there.
    * A booking's link opens only a booking made under this brand
      (`TymeslotWeb.BrandScope.permits?/3`); another one's is not found here.
    * Every other route belongs to the canonical host: the dashboard,
      sign-in, OAuth callbacks, webhooks and the rest. A page there
      (`GET`/`HEAD`) is redirected to the same path on the canonical host,
      so a bookmark or a typed address still lands; anything else is
      refused, since a form posted to the wrong host has nothing to go on.
  """

  @behaviour Plug

  import Plug.Conn

  alias Phoenix.Controller
  alias Tymeslot.Brands
  alias TymeslotWeb.BrandScope

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    case BrandScope.brand(conn) do
      nil -> conn
      brand -> scope(conn, brand, route_info(conn))
    end
  end

  defp scope(conn, brand, %{route: "/"}), do: open_page(conn, brand)

  # The query counts as much as the path: a booking page opened to move a
  # booking names it there (`?reschedule_meeting_uid=`).
  defp scope(conn, brand, %{route: route, path_params: path_params}) do
    params = conn |> fetch_query_params() |> Map.fetch!(:query_params) |> Map.merge(path_params)

    cond do
      not BrandScope.brand_route?(route) -> elsewhere(conn)
      BrandScope.permits?(brand, route, params) -> conn
      true -> not_found(conn)
    end
  end

  defp scope(conn, _brand, :error), do: elsewhere(conn)

  defp open_page(conn, brand) do
    case Brands.page(brand) do
      {:ok, page, username} ->
        conn |> Controller.redirect(to: "/#{username}/#{page.slug}") |> halt()

      :error ->
        not_found(conn)
    end
  end

  defp elsewhere(%Plug.Conn{method: method} = conn) when method in ["GET", "HEAD"] do
    path =
      if conn.query_string == "",
        do: conn.request_path,
        else: conn.request_path <> "?" <> conn.query_string

    conn
    |> Controller.redirect(external: BrandScope.canonical_url(path))
    |> halt()
  end

  defp elsewhere(conn) do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(421, "This host does not serve this request.")
    |> halt()
  end

  defp not_found(conn) do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(404, "Not found")
    |> halt()
  end

  defp route_info(conn) do
    router = Application.get_env(:tymeslot, :router, TymeslotWeb.Router)
    Phoenix.Router.route_info(router, conn.method, conn.path_info, conn.host)
  end
end
