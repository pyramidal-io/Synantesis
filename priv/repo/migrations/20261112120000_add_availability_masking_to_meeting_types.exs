defmodule Tymeslot.Repo.Migrations.AddAvailabilityMaskingToMeetingTypes do
  use Ecto.Migration

  @moduledoc """
  Opt-in availability masking per meeting type
  (`Tymeslot.Availability.Masking`): the share of otherwise-bookable times to
  hide from the booking page, the number of times to always keep visible on a
  day that has any, and the secret that seeds which times are hidden. Every
  existing row gets masking off (0 percent).
  """

  # excellent_migrations:safety-assured-for-this-file column_added_with_default
  # excellent_migrations:safety-assured-for-this-file check_constraint_added
  # Migrations run offline: start.sh executes them in a one-shot VM before
  # Phoenix starts, so no request contends for the lock. The defaults are
  # constants, which Postgres 11+ records in the catalogue without rewriting
  # the table, and the check constraints are on columns added here, which
  # hold only their defaults.

  def change do
    alter table(:meeting_types) do
      add(:availability_mask_percent, :integer, null: false, default: 0)
      add(:availability_mask_floor, :integer, null: false, default: 1)
      add(:availability_mask_seed, :string)
    end

    create(
      constraint(:meeting_types, :meeting_types_availability_mask_percent_range,
        check: "availability_mask_percent >= 0 AND availability_mask_percent <= 70"
      )
    )

    create(
      constraint(:meeting_types, :meeting_types_availability_mask_floor_range,
        check: "availability_mask_floor >= 1 AND availability_mask_floor <= 24"
      )
    )
  end
end
