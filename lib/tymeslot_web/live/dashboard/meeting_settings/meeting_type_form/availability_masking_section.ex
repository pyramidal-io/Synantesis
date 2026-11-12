defmodule TymeslotWeb.Dashboard.MeetingSettings.MeetingTypeForm.AvailabilityMaskingSection do
  @moduledoc """
  Stateless function component for the meeting-type form's availability
  masking: the share of bookable times to hide from the booking page, and the
  fewest times to keep visible on a day that has any
  (`Tymeslot.Availability.Masking`).

  A share of 0 is off, which is the default. The inputs are part of the
  surrounding meeting-type form (no nested form element); each change
  dispatches `update_availability_mask` back to the parent `MeetingTypeForm`
  (`@myself`), which owns the socket state and auto-save.
  """

  use TymeslotWeb, :html
  use Gettext, backend: TymeslotWeb.Gettext

  alias Tymeslot.Availability.Masking
  alias TymeslotWeb.Dashboard.MeetingSettings.Helpers
  alias TymeslotWeb.Live.Shared.FormValidationHelpers

  @id "meeting-type-availability-mask"

  attr :availability_mask, :map, required: true, doc: "Form values keyed by field name"
  attr :form_errors, :map, default: %{}
  attr :myself, :any, required: true

  @spec availability_masking_section(map()) :: Phoenix.LiveView.Rendered.t()
  def availability_masking_section(assigns) do
    assigns =
      assign(assigns,
        id: @id,
        fields: [
          %{
            field: :availability_mask_percent,
            label: dgettext("dashboard_meeting_form", "Share of times to hide (%)"),
            hint:
              dgettext(
                "dashboard_meeting_form",
                "0 shows every time. Up to %{max} hides that share of the open times, the same ones for every visitor.",
                max: Masking.percent_range().last
              ),
            range: Masking.percent_range()
          },
          %{
            field: :availability_mask_floor,
            label: dgettext("dashboard_meeting_form", "Always show at least (times per day)"),
            hint:
              dgettext(
                "dashboard_meeting_form",
                "A day with open times never shows fewer than this many."
              ),
            range: Masking.floor_range()
          }
        ]
      )

    ~H"""
    <section class="space-y-4">
      <.subsection_header
        id={"#{@id}-heading"}
        icon="hero-eye-slash"
        title={dgettext("dashboard_meeting_form", "Availability masking")}
        description={
          dgettext(
            "dashboard_meeting_form",
            "Hide a share of your open times so a wide-open calendar looks in demand. Hidden times cannot be booked."
          )
        }
      />

      <.card variant={:flat} padding={:sm}>
        <div
          role="group"
          aria-labelledby={"#{@id}-heading"}
          class="grid grid-cols-1 gap-4 sm:grid-cols-2"
        >
          <div :for={f <- @fields} class="space-y-1">
            <label for={"#{@id}-#{f.field}"} class="block text-token-sm font-medium text-tymeslot-700">
              {f.label}
            </label>
            <input
              type="number"
              id={"#{@id}-#{f.field}"}
              name={"meeting_type[#{f.field}]"}
              value={Map.get(@availability_mask, Atom.to_string(f.field))}
              min={f.range.first}
              max={f.range.last}
              step="1"
              class="input"
              aria-describedby={"#{@id}-#{f.field}-hint"}
              phx-change="update_availability_mask"
              phx-debounce="500"
              phx-target={@myself}
            />
            <p id={"#{@id}-#{f.field}-hint"} class="text-token-xs text-tymeslot-500">
              {f.hint}
            </p>
            <p :for={error <- field_errors(@form_errors, f.field)} class="text-token-sm text-red-600">
              {error}
            </p>
          </div>
        </div>
      </.card>
    </section>
    """
  end

  defp field_errors(form_errors, field) do
    form_errors
    |> FormValidationHelpers.field_errors(field)
    |> Enum.map(&Helpers.format_errors/1)
  end
end
