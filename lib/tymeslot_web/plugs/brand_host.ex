defmodule TymeslotWeb.Plugs.BrandHost do
  @moduledoc """
  Sorts every request by the host it reached (`Tymeslot.Brands.classify_host/1`),
  first among the endpoint's own plugs, before static files or anything else.

  Socket connections (`/live`, `/embed-live`) are dispatched by Phoenix
  before any plug, so they never reach this one: their origin is checked by
  `TymeslotWeb.BrandOrigins`, and the host each public LiveView was reached
  on by `TymeslotWeb.Hooks.BrandHook`. A live session without that hook
  (poll voting, the dashboard) mounts over such a socket only a view a page
  render already handed out, under that view's own checks; no session cookie
  comes with it, since the cookie is per host and sign-in is on the
  canonical host.

    * The canonical host goes on with no brand, and so does every host while
      no brand is configured: the single-host instance is unchanged.
    * A brand's verified host goes on with its brand in `:booking_brand`
      (`TymeslotWeb.BrandScope`); which routes it serves is decided once the
      request is parsed (`TymeslotWeb.Plugs.BrandRoutes`).
    * A brand's host answers its hostname check
      (`Tymeslot.Brands.Verifications`) whether verified or not, and nothing
      else until it is verified.
    * Any other host is refused with 421 Misdirected Request, except for the
      health check, which the container's own probe sends to whatever
      address it has.

  The host is `conn.host`, the request's own `Host` header. Nothing in the
  endpoint rewrites it from `X-Forwarded-Host`, so a client cannot claim
  another brand's host, or the canonical one, through a forwarded header.
  """

  @behaviour Plug

  import Plug.Conn

  alias Tymeslot.Brands
  alias Tymeslot.Brands.Verifications
  alias TymeslotWeb.BrandScope

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    case Brands.classify_host(conn.host) do
      :canonical -> assign(conn, BrandScope.assign_key(), nil)
      {:brand, brand} -> answer_check(conn, brand) || assign(conn, BrandScope.assign_key(), brand)
      {:unverified, brand} -> answer_check(conn, brand) || health_check(conn) || refuse(conn)
      :unknown -> health_check(conn) || refuse(conn)
    end
  end

  # The hostname check is answered for the brand configured at this host,
  # with the host in the proof, so only this instance at this hostname can
  # give the answer `Verifications.check_host/1` expects.
  defp answer_check(%Plug.Conn{method: method} = conn, brand) when method in ["GET", "HEAD"] do
    case Verifications.proof_nonce(conn.path_info) do
      nil ->
        nil

      nonce ->
        conn
        |> put_resp_content_type("text/plain")
        |> put_resp_header("cache-control", "no-store")
        |> send_resp(200, Verifications.host_proof(brand.host, nonce))
        |> halt()
    end
  end

  defp answer_check(_conn, _brand), do: nil

  defp health_check(%Plug.Conn{path_info: ["healthcheck"]} = conn),
    do: assign(conn, BrandScope.assign_key(), nil)

  defp health_check(_conn), do: nil

  defp refuse(conn) do
    conn
    |> put_resp_content_type("text/plain")
    |> send_resp(421, "This host is not served here.")
    |> halt()
  end
end
