defmodule Tymeslot.Brands.VerificationSchema do
  @moduledoc """
  A check that one of a brand's configured values works for this instance:
  `kind` "host", that `https://<subject>` reaches it, or "sender", that mail
  from `subject` was accepted and received.

  `verified_at` is set once the check passed, nil while a sender check
  waits for its code (`challenge_hash`, valid until `challenge_expires_at`).
  A row holds for its subject alone, so configuring another hostname or
  address leaves the brand unverified until that one is checked.
  """
  use Ecto.Schema

  @type kind :: :host | :sender

  @type t :: %__MODULE__{
          id: integer() | nil,
          brand_key: String.t() | nil,
          kind: kind() | nil,
          subject: String.t() | nil,
          verified_at: DateTime.t() | nil,
          challenge_hash: binary() | nil,
          challenge_expires_at: DateTime.t() | nil,
          inserted_at: DateTime.t() | nil,
          updated_at: DateTime.t() | nil
        }

  schema "brand_verifications" do
    field(:brand_key, :string)
    field(:kind, Ecto.Enum, values: [:host, :sender])
    field(:subject, :string)
    field(:verified_at, :utc_datetime)
    field(:challenge_hash, :binary, redact: true)
    field(:challenge_expires_at, :utc_datetime)

    timestamps(type: :utc_datetime)
  end
end
