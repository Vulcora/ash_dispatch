defmodule AshDispatch.Transports.SlackDM do
  use AshDispatch.Transport, atom: :slack_dm, skip_receipt?: false

  @moduledoc """
  Slack direct messages, sent with a bot token (async via Oban).

  This is a separate transport from `AshDispatch.Transports.Slack`, which posts
  to a channel through an incoming webhook and is unchanged. `:slack_dm` reaches
  one PERSON: each recipient gets the message in their own DM with the app's
  bot. The same bot posts to a channel with
  `AshDispatch.Transports.SlackChannel`.

  ## Experimental

  `:slack_dm` is experimental in 0.10. It is planned to move to its own
  package, `ash_dispatch_slack`, once transports can be added from outside
  this library (planned for 0.11), and its configuration may change on the
  way: one bot token per deployment, named by an environment variable, cannot
  serve a host whose tenants each install the app in their own Slack
  workspace. Pin an exact version if you use it.

  ## Configuration

  The channel names the environment variable that holds the bot token, never
  the token itself:

      event :order_shipped,
        channels: [
          [
            transport: :slack_dm,
            audience: :user,
            metadata: [bot_token_env: "SLACK_BOT_TOKEN"]
          ]
        ]

  The bot needs the `chat:write` and `im:write` scopes.

  The recipient's Slack user id (`U…`, or `W…` on Enterprise Grid) comes from
  `recipient_fields`, like every other transport's address:

      config :ash_dispatch,
        recipient_fields: [
          slack_dm: [identifier: :slack_user_id, name: [:display_name, :name]]
        ]

  ## The token

  A bot token is a credential that can post as the app anywhere it is
  installed, so it is kept out of everything that outlives the request:

    * the job args (`oban_jobs.args`) carry the variable's NAME under
      `"bot_token_env"`, never its value;
    * the worker reads the variable when the job runs, so rotating the token
      needs no recompile and no rewrite of queued jobs;
    * the receipt never sees it — its `provider_response` holds the DM
      channel id and the message `ts`, nothing else;
    * no log line carries it, at any level: every line that includes
      something the worker did not write itself (an exception, a response
      body) goes through `AshDispatch.Workers.SendSlackDM.scrub/2` first.

  ## When nothing is sent

  The receipt becomes `:skipped`, with the reason in `error_message`, and
  nothing raises:

    * `"No bot_token_env configured"` — the channel names no variable.
    * `"bot_token_env SLACK_BOT_TOKEN is not set"` — it names one that is
      unset or empty, at dispatch time or when the job runs.
    * `"recipient has no Slack user id"` — the recipient's `slack_dm`
      identifier is missing. Unlike other transports, this does not drop the
      recipient without a receipt: a person without a linked Slack account is
      the normal case for a DM, and the receipt is where that is visible.
      (A channel marked `optional: true` still skips such a recipient without
      a receipt, as every optional channel does.)

  ## Delivery

  Two Web API calls per message, both read for Slack's own `ok` field, because
  Slack answers HTTP 200 to a call that failed:

    1. `conversations.open` with `users=<id>` — opens (or reuses) the DM.
    2. `chat.postMessage` with `channel=<DM id>`, the text and, when the event
       has them, `slack_blocks`.

  `ok: false` is a failure carrying Slack's error string — `user_not_found`,
  `invalid_auth`, `channel_not_found`, `not_in_channel`, … — and that string is
  what the receipt's `error_message` says. What happens next:

    * **HTTP 429** — the job is snoozed for Slack's `Retry-After` seconds
      (60 when the header is missing). The receipt is `:failed` meanwhile,
      with a reason that says it is rate limited, and the next attempt claims
      it again.
    * **`ok: false`** — permanent: `:failed_permanent` and the job is
      cancelled, because the same request gets the same answer. This includes
      `invalid_auth` and `user_not_found`. Slack's own transient errors
      (`internal_error`, `fatal_error`, `service_unavailable`,
      `request_timeout`) are retried instead, and `ratelimited` in the body is
      treated like a 429.
    * **other 4xx** — permanent, as in `AshDispatch.Workers.SendWebhook`.
    * **5xx, and network errors before the message could have arrived** — a
      refused connection, a name that did not resolve, or any network error
      on `conversations.open` — `:failed` and retried by Oban.
    * **No answer to `chat.postMessage`** — a timeout or a closed connection
      after the request was sent. Slack may already have posted it, so it is
      NOT retried: `:failed_permanent` with a reason that says the message may
      have been delivered, and the job is cancelled. Whoever reads the
      receipt can check the person's DM; nothing resends it on its own.

  ## Never twice

  One receipt is one (event, recipient) pair — that is the house receipt
  model — and the job's idempotency key is built from it
  (`idempotency_key/1`). It is enforced in two places:

    * **at enqueue**: the job is unique on that key across every state,
      `:completed` included, with no time limit, so a second enqueue for the
      same receipt returns the job that already exists instead of a second
      one. This holds only while the job's row exists: `Oban.Plugins.Pruner`
      deletes completed jobs (after 60 seconds by default), and after that the
      worker's check below is what stops a second post;
    * **in the worker**: a receipt that is already `:sent`, `:skipped` or
      `:failed_permanent` completes without a call to Slack, and a receipt left
      in `:sending` by an attempt that stopped half-way is never resumed — the
      message may already be in the DM, and a second copy is the one failure
      this transport is built to avoid;
    * **after an unanswered post**: a timeout on `chat.postMessage` ends the
      receipt instead of retrying it (see above).

  One case is retried and can, rarely, post twice: a **5xx** from
  `chat.postMessage`. Slack answering 5xx usually means nothing was posted,
  and treating it as final would drop messages on every Slack incident, so
  it is retried like every other 5xx in this library.

  ## Content

    * `notification_message` (or `message`) — the text. Always sent, also
      with blocks: it is what the push notification and screen readers show.
    * `slack_blocks` — Block Kit blocks (optional).

  As with `AshDispatch.Transports.Slack`, the text is sent as written, in
  Slack's mrkdwn.

  ## Queue

  Jobs run in the webhook queue (`config :ash_dispatch, webhook_queue:`,
  `:webhooks` by default), or the channel's own `queue:`.
  """

  import AshDispatch.ContentMap

  alias AshDispatch.Channel
  alias AshDispatch.ReceiptStatus
  alias AshDispatch.Tenancy
  alias AshDispatch.Transports.Email
  alias AshDispatch.Transports.Preferences
  alias AshDispatch.Workers.SendSlackDM

  require Logger

  # What the dispatcher writes as the receipt's recipient when the recipient
  # has no Slack user id. The receipt resource requires a recipient, and a
  # receipt is the only place a host can see that a person was not reached.
  @missing_recipient "(no Slack user id)"

  @doc false
  @spec missing_recipient() :: String.t()
  def missing_recipient, do: @missing_recipient

  @doc """
  Enqueues `AshDispatch.Workers.SendSlackDM` for the receipt, or skips it with
  the reason nothing can be sent.
  """
  def deliver(receipt, context, channel, event_config) do
    Preferences.with_consent(receipt, context, channel, event_config, fn ->
      do_deliver(receipt, channel)
    end)
  end

  defp do_deliver(receipt, channel) do
    case job_args(receipt, channel) do
      {:ok, args} ->
        {:ok, enqueue(receipt, channel, args, SendSlackDM, "Slack DM")}

      {:skip, reason} ->
        Logger.warning("Slack DM transport: #{reason} for receipt #{receipt.id}, skipping")
        {:ok, ReceiptStatus.mark_skipped(receipt, reason)}
    end
  end

  @doc """
  The `AshDispatch.Workers.SendSlackDM` job args for a receipt, or why there
  are none.

  The args carry the receipt id, the NAME of the token variable, the
  idempotency key and the tenant. Never the token. Public so the shape that
  lands in `oban_jobs.args` can be tested without an Oban instance.
  """
  @spec job_args(map(), Channel.t() | map()) :: {:ok, map()} | {:skip, String.t()}
  def job_args(receipt, channel) do
    with {:ok, name} <- token_env(channel),
         :ok <- slack_user_id(receipt) do
      args =
        %{
          "receipt_id" => receipt.id,
          "bot_token_env" => name,
          "idempotency_key" => idempotency_key(receipt)
        }
        |> put_tenant(Tenancy.of(receipt))

      {:ok, args}
    end
  end

  @doc """
  The idempotency key of one Slack DM: the event, the receipt (one per event
  and recipient) and the Slack user it goes to.
  """
  @spec idempotency_key(map()) :: String.t()
  def idempotency_key(receipt) do
    "slack_dm:#{Map.get(receipt, :event_id)}:#{receipt.id}:#{Map.get(receipt, :recipient)}"
  end

  @doc """
  The name of the variable holding the bot token, if it is set now.

  `{:skip, reason}` names the variable when it is unset, never a value.
  """
  @spec token_env(Channel.t() | map()) :: {:ok, String.t()} | {:skip, String.t()}
  def token_env(channel) do
    metadata = Map.get(channel, :metadata) || %{}

    case metadata[:bot_token_env] || metadata["bot_token_env"] do
      name when is_binary(name) and name != "" ->
        case read_token(name) do
          {:ok, _token} -> {:ok, name}
          {:error, reason} -> {:skip, reason}
        end

      _ ->
        {:skip, "No bot_token_env configured"}
    end
  end

  @doc false
  # The token, read now. Shared with the worker so both say the same thing
  # about an unset variable.
  @spec read_token(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def read_token(name) when is_binary(name) and name != "" do
    case System.get_env(name) do
      token when is_binary(token) and token != "" -> {:ok, token}
      _ -> {:error, "bot_token_env #{name} is not set"}
    end
  end

  def read_token(_name), do: {:error, "No bot_token_env configured"}

  @doc false
  # `:ok` when the receipt is addressed to a Slack user, `{:skip, reason}`
  # otherwise. Shared with the worker.
  @spec slack_user_id(map()) :: :ok | {:skip, String.t()}
  def slack_user_id(receipt) do
    case Map.get(receipt, :recipient) do
      id when is_binary(id) and id != "" and id != @missing_recipient -> :ok
      _ -> {:skip, "recipient has no Slack user id"}
    end
  end

  @doc false
  # Inserts the send job and marks the receipt. Shared with
  # `AshDispatch.Transports.SlackChannel`, which names its own worker.
  @spec enqueue(map(), Channel.t() | map(), map(), module(), String.t()) :: map()
  def enqueue(receipt, channel, args, worker, label) do
    changeset =
      worker.new(
        args,
        [schedule_in: Email.schedule_seconds(channel)] ++
          AshDispatch.Transport.Queue.opts(channel)
      )

    case Oban.insert(changeset) do
      {:ok, job} ->
        Logger.info("#{label} job #{job.id} enqueued for receipt #{receipt.id}")
        scheduled(receipt, job)

      {:error, reason} ->
        Logger.error("Failed to enqueue #{label} job: #{inspect(reason)}")
        ReceiptStatus.mark_failed(receipt, "Failed to enqueue: #{inspect(reason)}")
    end
  end

  # Read back before marking: with inline Oban the job has already run inside
  # `Oban.insert/1`, and a receipt it carried to `:sent` must stay `:sent`.
  defp scheduled(receipt, job) do
    resource = receipt.__struct__
    tenant = Tenancy.of(receipt)

    case Ash.get(resource, receipt.id, [authorize?: false] ++ Tenancy.opts(resource, tenant)) do
      {:ok, %{status: :pending} = current} ->
        current
        |> Tenancy.remember(tenant)
        |> ReceiptStatus.mark_scheduled(oban_job_id: job.id, scheduled_for: job.scheduled_at)

      {:ok, current} ->
        Tenancy.remember(current, tenant)

      {:error, _} ->
        receipt
    end
  end

  @doc false
  @spec put_tenant(map(), term()) :: map()
  def put_tenant(args, nil), do: args
  def put_tenant(args, tenant), do: Map.put(args, "tenant", Tenancy.receipt_prefix(tenant))

  @doc false
  # The text the DM carries. Shared with the worker.
  @spec text(map() | nil) :: String.t() | nil
  def text(content) when is_map(content) do
    case get_content(content, :notification_message) || get_content(content, :message) do
      text when is_binary(text) and text != "" -> text
      _ -> nil
    end
  end

  def text(_content), do: nil

  @doc false
  @spec blocks(map() | nil) :: list() | nil
  def blocks(content) when is_map(content) do
    case get_content(content, :slack_blocks) do
      blocks when is_list(blocks) and blocks != [] -> blocks
      _ -> nil
    end
  end

  def blocks(_content), do: nil
end
