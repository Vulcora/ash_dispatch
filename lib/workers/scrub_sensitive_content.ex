defmodule AshDispatch.Workers.ScrubSensitiveContent do
  @moduledoc """
  Cron worker that blanks stored bodies of receipts whose event declares
  `metadata: [sensitive_content: true]`.

  The receipt-first pattern stores full rendered content, which for OTP
  codes and password-reset links means live secrets in the database. Once a
  receipt is older than `config :ash_dispatch, :scrub_after_hours` (default
  24), its `body_text` is replaced with a marker, `body_html` cleared and the
  copies of the text in `content` (`html_body`, `text_body`, an SMS's
  `message` and `body`, and a Slack or Discord channel's `notification_message`
  — the key those two transports read their payload text from) removed.
  Recipient, subject, status and delivery timestamps are untouched.

  Terminal receipts (`:sent`, `:skipped`, `:failed_permanent`) are scrubbed
  after that window. A scheduled or failed receipt may still be sent — a delivery
  delayed past the window, a stalled queue, a retry — and the receipt is where a
  sensitive event's worker reads the body, so anything else waits for
  `config :ash_dispatch, :scrub_stranded_after_hours` (default 168, never shorter
  than the window). That cap is scrubbed whatever the status: a receipt stranded
  in `:sending` or `:pending` has no way forward and nothing sweeps it, and a
  live secret must not stay forever. A letter still waiting at the cap is refused
  by the worker instead of being sent empty.

  Attachments are not touched: they live in the `SendEmail` job's args until the
  Pruner removes the job. See `AshDispatch.Transports.Email.job_args/3`.

  ## Configuration

      # On the event, in the dispatch DSL:
      event(:password_reset,
        ...,
        metadata: [sensitive_content: true])

      # Optional retention windows (hours):
      config :ash_dispatch, scrub_after_hours: 24, scrub_stranded_after_hours: 168

  ## Per tenant

  When receipts are stored per tenant (`multitenancy: :context`), the scheduled
  job reads `config :ash_dispatch, tenants:` and enqueues one pass per tenant,
  each scrubbing its own schema. Without that configuration nothing can be
  scrubbed, and the worker says so once rather than reporting success every
  five minutes. See `AshDispatch.Tenancy.Cron`.

  ## Scheduling

      config :my_app, Oban,
        plugins: [
          {Oban.Plugins.Cron,
           crontab: [
             {"20 3 * * *", AshDispatch.Workers.ScrubSensitiveContent}
           ]}
        ]
  """

  use Oban.Worker, queue: :default, max_attempts: 3

  import Ecto.Query

  alias AshDispatch.Config
  alias AshDispatch.EventRegistry

  require Logger

  @marker "[scrubbed: sensitive content past retention window]"

  # Nothing is left to send from these. Any other status may still reach the
  # worker, which for a sensitive event reads the body from the receipt alone,
  # so it gets the longer `@stranded_hours`.
  # `digested` is terminal too: the letter went out inside a digest, whose own
  # receipt is the one that may still be sent. (A sensitive event is never
  # batched, so this is completeness, not a path in use.)
  @terminal ["sent", "skipped", "failed_permanent", "digested"]
  @stranded_hours 7 * 24

  @doc "The replacement text written into scrubbed `body_text` fields."
  def marker, do: @marker

  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    case AshDispatch.Tenancy.Cron.plan(args) do
      {:run, tenant} -> scrub(tenant)
      {:fan_out, tenants} -> AshDispatch.Tenancy.Cron.fan_out(__MODULE__, tenants)
      :no_tenants -> AshDispatch.Tenancy.Cron.no_tenants(__MODULE__)
    end
  end

  # The `prefix:` is the whole of this worker's tenancy, and it is the bug this
  # release had to fix: the query is raw Ecto against a table NAME, so without
  # a prefix every run read the repo's default schema. For a host with
  # per-tenant receipts that meant the scrub found nothing, reported success,
  # and left one-time tokens and reset links in the tenant schemas for good.
  defp scrub(tenant) do
    case sensitive_event_ids() do
      [] ->
        :ok

      event_ids ->
        {cutoff, stranded_cutoff} = cutoffs(AshDispatch.Clock.utc_now())

        {count, _} =
          Config.repo().update_all(
            scrub_query(receipt_table(), event_ids, cutoff, stranded_cutoff),
            [],
            prefix_opts(tenant)
          )

        if count > 0,
          do:
            Logger.info(
              "ScrubSensitiveContent: scrubbed #{count} receipt bodies" <>
                if(tenant, do: " in #{tenant}", else: "")
            )

        :ok
    end
  end

  defp prefix_opts(nil), do: []
  defp prefix_opts(tenant), do: [prefix: AshDispatch.Tenancy.receipt_prefix(tenant)]

  @doc false
  # The two limits: `{cutoff, stranded_cutoff}`. The cap is never shorter than
  # the window, so raising the window alone cannot scrub a waiting letter early.
  def cutoffs(now) do
    hours = Application.get_env(:ash_dispatch, :scrub_after_hours, 24)
    stranded = Application.get_env(:ash_dispatch, :scrub_stranded_after_hours, @stranded_hours)

    {DateTime.add(now, -hours * 3600, :second),
     DateTime.add(now, -max(hours, stranded) * 3600, :second)}
  end

  @doc false
  # The receipts to scrub and what they become. The rendered bodies live twice
  # on an email receipt: in `body_text`/`body_html` and again under
  # `html_body`/`text_body` in `content` (the dispatcher stores the whole
  # rendered content map), so both are emptied, and an SMS keeps its text only
  # in `content` (`message`, `body`). A Slack or Discord receipt keeps it there
  # TWICE — under `message`, which `AshDispatch.Preview` renders from, and
  # under `notification_message`, which the transport reads for the payload's
  # text — so both names are subtracted. A receipt already carrying the
  # marker is picked up again while its content still holds a body, so
  # receipts scrubbed before 0.8.7, and receipts scrubbed before
  # `notification_message` was named here, lose the copy too. A Slack DM
  # receipt (`:slack_dm`, 0.9.4-rc.9) can also hold its text in
  # `slack_blocks`, and a Slack receipt in `slack_attachments`, which are
  # rendered content like the rest and go with it.
  def scrub_query(table, event_ids, cutoff, stranded_cutoff) do
    from(r in table,
      where: r.event_id in ^event_ids,
      where:
        (r.status in ^@terminal and r.inserted_at < ^cutoff) or r.inserted_at < ^stranded_cutoff,
      where:
        (not is_nil(r.body_text) and r.body_text != ^@marker) or not is_nil(r.body_html) or
          fragment(
            "(? \\?| array['html_body', 'text_body', 'message', 'notification_message', 'body', 'slack_blocks', 'slack_attachments'])",
            r.content
          ),
      update: [
        set: [
          body_text: ^@marker,
          body_html: nil,
          content:
            fragment(
              "(? - 'html_body' - 'text_body' - 'message' - 'notification_message' - 'body' - 'slack_blocks' - 'slack_attachments')",
              r.content
            )
        ]
      ]
    )
  end

  @doc false
  def sensitive_event_ids(otp_app \\ Config.otp_app()) do
    otp_app
    |> EventRegistry.all_events()
    |> Enum.filter(fn event -> get_in(event, [:metadata, :sensitive_content]) == true end)
    |> Enum.map(& &1.event_id)
  end

  defp receipt_table do
    AshPostgres.DataLayer.Info.table(Config.delivery_receipt_resource())
  end
end
