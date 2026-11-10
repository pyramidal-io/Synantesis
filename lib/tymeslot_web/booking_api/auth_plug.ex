defmodule TymeslotWeb.BookingApi.AuthPlug do
  @moduledoc """
  Authenticates a REST booking API request by its bearer credential and
  binds it to the credential's booking page.

    * `Authorization: Bearer <token>` is required. A missing, unknown,
      revoked or expired token is refused with one answer, 401, and charges
      the source's failure budget (`booking_api_auth_failure`), so guessing
      costs the guesser and never a working credential.
    * A working credential charges its own flood cap
      (`booking_api_request`).
    * A route under `/pages/:page_id` answers only for the credential's own
      page; any other page id is not found, as if it did not exist.

  The scope is assigned as `:booking_api_scope`. The token itself is never
  logged or assigned.
  """

  @behaviour Plug

  import Plug.Conn

  alias Tymeslot.BookingApi
  alias Tymeslot.BookingApi.Scope
  alias Tymeslot.Infrastructure.ErrorTracking
  alias Tymeslot.Security.RateLimiter
  alias TymeslotWeb.BookingApi.Errors
  alias TymeslotWeb.Helpers.ClientIP

  @scope_key :booking_api_scope

  @doc "The assign the authenticated scope is kept under."
  @spec scope_key() :: atom()
  def scope_key, do: @scope_key

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    # The API's messages are English whatever a kept-alive connection's
    # earlier request set; the field validators it reuses are translated.
    Gettext.put_locale("en")

    with {:ok, scope} <- authenticate(conn),
         :ok <- within_flood_cap(conn, scope) do
      bind_page(conn, scope)
    end
  end

  defp authenticate(conn) do
    case BookingApi.authenticate(bearer_token(conn)) do
      {:ok, scope} -> {:ok, scope}
      {:error, :unauthorized} -> refuse(conn)
    end
  end

  defp bearer_token(conn) do
    case get_req_header(conn, "authorization") do
      [value] ->
        case String.split(value, " ", parts: 2) do
          [scheme, token] -> if String.downcase(scheme) == "bearer", do: String.trim(token)
          _no_scheme -> nil
        end

      _none_or_several ->
        nil
    end
  end

  defp refuse(conn) do
    case RateLimiter.check(:booking_api_auth_failure, ClientIP.get(conn)) do
      :ok ->
        conn
        |> put_resp_header("www-authenticate", ~s(Bearer realm="synantesis"))
        |> Errors.send_error(401, "unauthorized", "A valid bearer credential is required.")

      {:error, :rate_limited, _message} ->
        Errors.send_error(conn, 429, "rate_limited", "Too many failed requests.",
          retry_after: 600
        )
    end
  end

  defp within_flood_cap(conn, %Scope{credential: credential}) do
    case RateLimiter.check(:booking_api_request, credential.id) do
      :ok ->
        :ok

      # Not logged: a flood would write one line per refused request.
      {:error, :rate_limited, _message} ->
        Errors.send_error(conn, 429, "rate_limited", "Too many requests.", retry_after: 60)
    end
  end

  # The error-tracking context is reset on every request by
  # `TymeslotWeb.Plugs.SetLoggerMetadata`, earlier in the pipeline. Nothing
  # is put in the Logger metadata here: it lives in the connection process,
  # which serves a kept-alive connection's later requests too.
  defp bind_page(conn, %Scope{} = scope) do
    ErrorTracking.put_context(user_id: Scope.owner_id(scope))

    case conn.path_params do
      %{"page_id" => page_id} ->
        if page_id == Integer.to_string(scope.page.id),
          do: assign(conn, @scope_key, scope),
          else: Errors.send_error(conn, 404, "not_found", "Not found.")

      _no_page ->
        assign(conn, @scope_key, scope)
    end
  end
end
