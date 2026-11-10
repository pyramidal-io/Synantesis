defmodule TymeslotWeb.ErrorJSON do
  @moduledoc """
  This module is invoked by your endpoint in case of errors on JSON requests.

  See config/config.exs.

  An error raised under the REST booking API (`/api/v1`), such as a body
  that is not valid JSON, is rendered in that API's own error shape
  (`TymeslotWeb.BookingApi.Errors`), so a client reads every error of the API
  the same way.
  """

  alias Phoenix.Controller
  alias TymeslotWeb.BookingApi.Errors

  # By default, Phoenix returns the status message from
  # the template name. For example, "404.json" becomes
  # "Not Found".
  @spec render(String.t(), map()) :: map()
  def render(template, %{conn: %Plug.Conn{path_info: ["api", "v1" | _rest]}}) do
    Errors.body(
      Errors.code_for_template(template),
      Controller.status_message_from_template(template)
    )
  end

  def render(template, _assigns) do
    %{errors: %{detail: Controller.status_message_from_template(template)}}
  end
end
