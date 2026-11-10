defmodule TymeslotWeb.BookingApi.Errors do
  @moduledoc """
  The error responses of the REST booking API (docs/BOOKING_API.md).

  Every error has one shape:

      {"error": {"code": "slot_unavailable", "message": "...", "details": {...}}}

  `code` is stable and is what a client dispatches on; `message` is English
  prose for a person and may change; `details` is present only where the
  code documents it.
  """

  import Plug.Conn

  alias Phoenix.Controller

  @template_codes %{
    "400" => "bad_request",
    "401" => "unauthorized",
    "403" => "forbidden",
    "404" => "not_found",
    "405" => "method_not_allowed",
    "406" => "not_acceptable",
    "413" => "request_too_large",
    "415" => "unsupported_media_type",
    "429" => "rate_limited",
    "500" => "internal_error"
  }

  @doc "The error body for `code` and `message`, with `details` when given."
  @spec body(String.t(), String.t(), map() | nil) :: map()
  def body(code, message, details \\ nil)
  def body(code, message, nil), do: %{error: %{code: code, message: message}}

  def body(code, message, details),
    do: %{error: %{code: code, message: message, details: details}}

  @doc "The code for an error rendered by status template (`\"404.json\"`)."
  @spec code_for_template(String.t()) :: String.t()
  def code_for_template(template) do
    status = template |> String.split(".") |> List.first()
    Map.get(@template_codes, status, "error")
  end

  @doc """
  Sends the error `code` with `status` and halts. `opts`: `:details`, and
  `:retry_after` (seconds) for a `Retry-After` header.
  """
  @spec send_error(Plug.Conn.t(), pos_integer(), String.t(), String.t(), keyword()) ::
          Plug.Conn.t()
  def send_error(conn, status, code, message, opts \\ []) do
    conn
    |> maybe_retry_after(opts[:retry_after])
    |> put_status(status)
    |> Controller.json(body(code, message, opts[:details]))
    |> halt()
  end

  defp maybe_retry_after(conn, seconds) when is_integer(seconds) and seconds > 0,
    do: put_resp_header(conn, "retry-after", Integer.to_string(seconds))

  defp maybe_retry_after(conn, _seconds), do: conn
end
