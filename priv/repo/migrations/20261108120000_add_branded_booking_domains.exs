defmodule Tymeslot.Repo.Migrations.AddBrandedBookingDomains do
  use Ecto.Migration

  # The index and the check constraint are created against a table this same
  # migration creates: it holds no rows yet, so there is no lock contention to
  # avoid by building the index concurrently or validating the constraint
  # later.
  # excellent_migrations:safety-assured-for-this-file index_not_concurrently
  # excellent_migrations:safety-assured-for-this-file check_constraint_added

  # Branded booking domains (`Tymeslot.Brands`). Both changes are additive:
  # code without brands never reads them, so rolling the application back
  # leaves them unused rather than in the way.
  #
  # `meetings.brand_key` is the brand a booking was made under, nil for every
  # booking made on the canonical host (and every booking before brands
  # existed). It is the operator's brand key, not a reference: brands are
  # configuration, and the attribution has to outlive the booking page
  # (`booking_page_id` is nilified when a page is deleted). No index: nothing
  # looks meetings up by brand.
  #
  # `brand_verifications` records that a brand's hostname answers for this
  # instance over HTTPS, or that its sender address was accepted and its
  # mail received, for the exact hostname or address (`subject`) checked.
  # A brand routes and sends only while its current values are verified.
  def change do
    alter table(:meetings) do
      add(:brand_key, :string)
    end

    create table(:brand_verifications) do
      add(:brand_key, :string, null: false)
      add(:kind, :string, null: false)
      add(:subject, :string, null: false)
      add(:verified_at, :utc_datetime)
      add(:challenge_hash, :binary)
      add(:challenge_expires_at, :utc_datetime)

      timestamps(type: :utc_datetime)
    end

    create(unique_index(:brand_verifications, [:brand_key, :kind, :subject]))

    create(
      constraint(:brand_verifications, :brand_verifications_kind,
        check: "kind IN ('host', 'sender')"
      )
    )
  end
end
