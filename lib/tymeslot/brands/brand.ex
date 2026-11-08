defmodule Tymeslot.Brands.Brand do
  @moduledoc """
  One branded booking domain, as the operator configures it
  (`Tymeslot.Brands.Config`).

  A brand puts one booking page (`booking_page_id`) at its own HTTPS
  hostname (`host`) and sends that page's booking mail from its own sender
  (`from_name`, `from_email`). `key` is what a booking stores
  (`meetings.brand_key`), so the attribution outlives a renamed or deleted
  page and a changed hostname or sender: mail for the booking goes out under
  whatever the brand with that key is configured as when it is sent.

  The configuration alone routes nothing and sends nothing. The hostname and
  the sender each have to be verified first (`Tymeslot.Brands.Verifications`),
  and a verification holds for the exact value verified: configuring another
  hostname or address needs a new one.
  """

  @enforce_keys [:key, :name, :host, :booking_page_id, :from_name, :from_email]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          key: String.t(),
          name: String.t(),
          host: String.t(),
          booking_page_id: pos_integer(),
          from_name: String.t(),
          from_email: String.t()
        }

  @doc "The brand's origin, which every attendee-facing link of its bookings uses."
  @spec origin(t()) :: String.t()
  def origin(%__MODULE__{host: host}), do: "https://" <> host
end
