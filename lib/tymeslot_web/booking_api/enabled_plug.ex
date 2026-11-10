defmodule TymeslotWeb.BookingApi.EnabledPlug do
  @moduledoc """
  Answers every REST booking API route with 404 while the operator has the
  API turned off (`Tymeslot.BookingApi.enabled?/0`), before any credential
  is read. Turning the API off is its rollback: nothing else changes.
  """

  @behaviour Plug

  alias Tymeslot.BookingApi
  alias TymeslotWeb.BookingApi.Errors

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    if BookingApi.enabled?(),
      do: conn,
      else: Errors.send_error(conn, 404, "not_found", "Not found.")
  end
end
