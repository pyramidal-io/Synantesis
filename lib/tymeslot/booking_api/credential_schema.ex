defmodule Tymeslot.BookingApi.CredentialSchema do
  @moduledoc """
  A bearer credential for the REST booking API (`Tymeslot.BookingApi`).

  It is bound to one owner (`user_id`) and one of that owner's booking pages
  (`booking_page_id`), and lists the `operations` it may call
  (`Tymeslot.BookingApi.operations/0`). Only a SHA-256 hash of the token is
  stored; `token_prefix` is the start of the token, kept so the operator can
  tell credentials apart.

  It stops working at `expires_at`, when set, or once `revoked_at` is
  stamped. A revoked credential is kept, so the bookings it made stay
  attributed to it.
  """
  use Ecto.Schema

  @type t :: %__MODULE__{
          id: integer() | nil,
          user_id: integer() | nil,
          booking_page_id: integer() | nil,
          label: String.t() | nil,
          token_hash: binary() | nil,
          token_prefix: String.t() | nil,
          operations: [String.t()],
          expires_at: DateTime.t() | nil,
          revoked_at: DateTime.t() | nil,
          last_used_at: DateTime.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "booking_api_credentials" do
    field(:user_id, :integer)
    field(:booking_page_id, :integer)
    field(:label, :string)
    field(:token_hash, :binary, redact: true)
    field(:token_prefix, :string)
    field(:operations, {:array, :string}, default: [])
    field(:expires_at, :utc_datetime)
    field(:revoked_at, :utc_datetime)
    field(:last_used_at, :utc_datetime)

    timestamps(type: :utc_datetime)
  end
end
