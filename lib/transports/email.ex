defmodule AshDispatch.Transports.Email do
  use AshDispatch.Transport, atom: :email, skip_receipt?: false

  @moduledoc """
  Email transport via Oban jobs.

  Enqueues email delivery jobs for asynchronous sending.

  ## Behavior

  1. Checks the preferences of the receipt's own recipient
     (`AshDispatch.UserPreference.allows_receipt?/4`)
  2. Enqueues an Oban job for this receipt
  3. Updates receipt status to `:scheduled`

  ## Status Flow

  ```
  pending → scheduled (job enqueued)
          ↘ skipped (user opted out or no recipients)

  Later (in Oban worker):
  scheduled → sending (job started)
           → sent (email delivered)
           ↘ failed (delivery error)
  ```

  ## Delayed Delivery

  Supports delayed delivery via channel's `time` field:

      channel = %Channel{
        transport: :email,
        time: {:in, 300}  # Deliver in 5 minutes
      }

      channel = %Channel{
        transport: :email,
        time: {:at, ~U[2026-09-01 07:00:00Z]}  # Deliver at an absolute time
      }

  A `{:at, …}` in the past delivers now. `{:window, map}` is deprecated
  and delivers immediately.

  ## Example

      receipt = %{
        content: %{
          subject: "Order Created",
          from: "orders@example.com",
          html_body: "<h1>Order #1234</h1>",
          text_body: "Order #1234 created"
        }
      }

      Email.deliver(receipt, context, channel, event_config)
      # -> Enqueues Oban job
      # -> Returns {:ok, updated_receipt}
  """

  alias AshDispatch.Channel
  alias AshDispatch.Config
  alias AshDispatch.EventResolver
  alias AshDispatch.Tenancy

  alias AshDispatch.Transports.Preferences

  require Logger

  @doc """
  Delivers email by enqueueing Oban job.

  ## Parameters

  - `receipt` - DeliveryReceipt map
  - `context` - Event context
  - `channel` - Channel configuration
  - `event_config` - Event configuration

  ## Returns

  - `{:ok, updated_receipt}` on success
  - `{:error, reason}` on failure
  """
  def deliver(receipt, context, channel, event_config) do
    # The verdict is per RECIPIENT. A receipt is one recipient, so a fan-out
    # evaluates one verdict per person — reading `context.user` here applied
    # the event subject's verdict to all N.
    Preferences.with_consent(receipt, context, channel, event_config, fn ->
      # A channel with `time: {:digest, window}` holds the email for the
      # recipient's digest instead of enqueuing it (`AshDispatch.Digest`). The
      # consent above has already been given, exactly as for a send now.
      case AshDispatch.Digest.window_for(receipt, context, channel, event_config) do
        nil ->
          result = enqueue_email_job_for_receipt(receipt, context, channel)
          {:ok, update_receipt_with_job(receipt, result, channel)}

        window ->
          AshDispatch.Digest.batch(receipt, window, context, channel)
      end
    end)
  rescue
    error ->
      Logger.error("""
      Email transport failed to enqueue job
      Event: #{context.event_id}
      Error: #{inspect(error)}
      """)

      {:error, error}
  end

  # Private functions

  # Enqueue Oban job for the receipt (one receipt = one recipient now)
  defp enqueue_email_job_for_receipt(receipt, context, channel) do
    args = job_args(receipt, context, channel)

    # Calculate schedule time
    schedule_in = schedule_seconds(channel)

    # Enqueue Oban job. The channel's own `queue:` wins over the transport's
    # configured one (`AshDispatch.Transport.Queue`); without one the list is
    # empty and the worker's `__opts__` decides, as it always has.
    job_changeset =
      AshDispatch.Workers.SendEmail.new(
        args,
        [schedule_in: schedule_in] ++ AshDispatch.Transport.Queue.opts(channel)
      )

    case Oban.insert(job_changeset) do
      {:ok, job} ->
        Logger.debug("Enqueued email job #{job.id} for receipt #{receipt.id}")
        {:ok, job}

      {:error, error} ->
        Logger.error("Failed to enqueue email job: #{inspect(error)}")
        {:error, error}
    end
  end

  @doc false
  # The `SendEmail` job's args for a receipt. Public-but-undocumented because
  # `AshDispatch.Preview` builds the same args from the same receipt
  # attributes: what a preview shows as sender, reply address, attachments and
  # headers is then what the worker hands the backend, not a reconstruction of
  # it.
  #
  # An event declaring `metadata: [sensitive_content: true]` gets args that
  # carry only the receipt id, the event id and the attachments. Its rendered
  # bodies hold live secrets (reset links, one-time tokens), and Oban keeps a
  # completed job's args until the Pruner removes it — days, in a table that
  # `ScrubSensitiveContent` never touches. The worker reads everything else
  # from the receipt at send time, which is the path every retry already takes
  # (`new_for_receipt/1`), so the receipt is the only place the rendered content
  # lives and the one place the scrub has to empty.
  #
  # Attachments are the exception: they exist nowhere but in these args, a retry
  # reads them back from the original job, and they stay base64-encoded in
  # `oban_jobs` until the Pruner removes the job. No scrub reaches them. An event
  # must therefore never put a live secret in `attachments/2` or
  # `default_email_attachments`: keep the secret in the body.
  #
  # Since 0.10.0 `config :ash_dispatch, job_args: :minimal` asks for that shape
  # for EVERY event, and it is the default when receipts are stored per tenant:
  # `oban_jobs` is one table in the public schema, so the args would otherwise
  # be the one place a tenant's rendered message leaves its schema.
  #
  # The tenant itself travels in the args — it has to, or the worker cannot find
  # the receipt. A job enqueued before 0.10.0 carries no `"tenant"` key, reads
  # back as `nil`, and behaves exactly as it did, which is what makes this safe
  # to deploy while jobs are in flight.
  def job_args(receipt, context, channel) do
    args =
      if minimal_args?(context.event_id) do
        %{
          "receipt_id" => receipt.id,
          "event_id" => context.event_id,
          "attachments" => resolve_attachments(context, channel)
        }
      else
        full_job_args(receipt, context, channel)
      end

    put_unless_nil(args, "tenant", AshDispatch.Tenancy.receipt_prefix(Map.get(context, :tenant)))
  end

  @doc false
  # Whether this event's job carries ids only. Sensitive events always have
  # (0.8.7); `job_args: :minimal` extends it to the rest.
  def minimal_args?(event_id) do
    sensitive?(event_id) or Config.job_args() == :minimal
  end

  @doc false
  # Does the event declare `metadata: [sensitive_content: true]`? Metadata is a
  # keyword list from the DSL, but a map is accepted too.
  def sensitive?(event_id) when is_binary(event_id) do
    case AshDispatch.EventRegistry.find_event(event_id) do
      {:ok, event} ->
        sensitive_metadata?(Map.get(event, :metadata))

      _ ->
        Logger.warning(
          "Event #{event_id} is not in the registry, so its sensitive_content metadata " <>
            "cannot be read and its rendered bodies go into the job args"
        )

        false
    end
  end

  def sensitive?(_event_id), do: false

  defp sensitive_metadata?(metadata) when is_list(metadata),
    do: Keyword.get(metadata, :sensitive_content) == true

  defp sensitive_metadata?(%{} = metadata), do: Map.get(metadata, :sensitive_content) == true
  defp sensitive_metadata?(_), do: false

  defp full_job_args(receipt, context, channel) do
    # Build job args from receipt (which now has all recipient info)
    from = get_from_field(receipt)

    %{
      "receipt_id" => receipt.id,
      # Receipt already has recipient email
      "recipient_email" => receipt.recipient,
      "event_id" => context.event_id,
      "subject" => receipt.subject,
      "from" => from,
      "html_body" => receipt.body_html,
      "text_body" => receipt.body_text,
      # The reply address is already decided and sits in the receipt's
      # content; it rides along in the args so the common case avoids re-reading
      # the map, and the worker falls back to the receipt when the args lack it
      # (a retry).
      "reply_to" => AshDispatch.ContentMap.get_content(receipt.content, :reply_to),
      "attachments" => resolve_attachments(context, channel)
    }
    |> put_unless_nil("headers", AshDispatch.ContentMap.get_content(receipt.content, :headers))
  end

  @doc false
  # Resolve the event's attachments (optional `attachments/2` callback) and
  # base64-encode the raw binary `data` so it survives JSONB Oban-arg
  # serialization. Events without the callback → `[]` (EventResolver default).
  # `SendEmail` decodes these back to binary before handing them to the backend.
  # Public-but-undocumented so the encode → decode round-trip is testable
  # without an Oban instance.
  def resolve_attachments(context, channel) do
    Enum.map(default_attachments() ++ event_attachments(context, channel), &encode_attachment/1)
  end

  @doc false
  # The event's own attachments (`attachments/2`), not encoded. An email that
  # has any is never held for a digest: they exist only in the send job's
  # args, and a batched email has no job until it is released.
  def event_attachments(context, channel) do
    case EventResolver.find_module(Map.get(context, :event_id)) do
      {:ok, module} -> EventResolver.attachments(module, context, channel)
      _ -> []
    end
  end

  @doc false
  # Job args carrying the app-wide `default_email_attachments` (an inline
  # logo a shared layout references), for a send that has no original job to
  # carry them from: a released or digest email. `%{}` when there are none.
  def default_attachment_args do
    case default_attachments() do
      [] -> %{}
      attachments -> %{"attachments" => Enum.map(attachments, &encode_attachment/1)}
    end
  end

  # App-wide attachments included in EVERY outgoing email, configured as
  #
  #     config :ash_dispatch,
  #       default_email_attachments: {MyApp.EmailAssets, :defaults, []}
  #
  # The MFA (or zero-arity fun) returns a list of attachment maps in the same
  # shape as `attachments/2`. Typical use: an inline (`type: :inline`) logo
  # referenced from a shared layout as `<img src="cid:logo.png">`, so every
  # mail renders it without per-event `attachments/2` implementations and
  # without the recipient approving remote images. Resolution failures are
  # logged and degrade to [] — a branding asset must never block delivery.
  defp default_attachments do
    case Application.get_env(:ash_dispatch, :default_email_attachments) do
      nil -> []
      {mod, fun, args} -> List.wrap(apply(mod, fun, args))
      fun when is_function(fun, 0) -> List.wrap(fun.())
    end
  rescue
    error ->
      Logger.warning(
        "default_email_attachments resolution failed, sending without: #{inspect(error)}"
      )

      []
  end

  # `"type"` is only written for `:inline` attachments and `"cid"` only when
  # the event supplied one, so a plain attachment serializes byte-for-byte as
  # before inline support (nothing new in the JSONB args, nothing for older
  # workers to choke on).
  defp encode_attachment(attachment) do
    %{
      "filename" => attachment.filename,
      "content_type" => attachment.content_type,
      "data" => Base.encode64(attachment.data)
    }
    |> put_unless_nil("type", encode_attachment_type(Map.get(attachment, :type)))
    |> put_unless_nil("cid", Map.get(attachment, :cid))
  end

  defp encode_attachment_type(:inline), do: "inline"
  # `:attachment` (and a missing `:type`) is the default — left out of the args.
  defp encode_attachment_type(_), do: nil

  defp put_unless_nil(args, _key, nil), do: args
  defp put_unless_nil(args, key, value), do: Map.put(args, key, value)

  # Update receipt with oban_job_id and mark as scheduled
  # NOTE: In Oban inline testing mode, the job executes immediately within insert(),
  # so the receipt may already be in a terminal state (sent/failed) when we return.
  defp update_receipt_with_job(receipt, result, _channel) do
    case result do
      {:ok, job} ->
        # Refetch to get current state (may have changed in inline mode) — from
        # the schema the receipt was written to.
        case reread(receipt) do
          {:ok, current_receipt} ->
            if current_receipt.status in [:pending] do
              # Only schedule if still pending
              AshDispatch.ReceiptStatus.mark_scheduled(current_receipt,
                oban_job_id: job.id,
                scheduled_for: job.scheduled_at
              )
            else
              # Already processed (inline mode) - just return current state
              Logger.debug(
                "Receipt #{receipt.id} already in #{current_receipt.status} state, skipping schedule"
              )

              current_receipt
            end

          {:error, _} ->
            # Receipt not found, return original
            receipt
        end

      {:error, reason} ->
        AshDispatch.ReceiptStatus.mark_failed(receipt, inspect(reason))
    end
  end

  # The receipt as it is now, in its own tenant, still knowing which one that
  # is so the transition that follows lands there too.
  defp reread(receipt) do
    resource = receipt.__struct__
    tenant = AshDispatch.Tenancy.of(receipt)

    case Ash.get(resource, receipt.id, [authorize?: false] ++ Tenancy.opts(resource, tenant)) do
      {:ok, current} -> {:ok, Tenancy.remember(current, tenant)}
      other -> other
    end
  end

  defp get_from_field(receipt) do
    # Through `ContentMap`, like the reply address and the headers beside it:
    # `content` is a JSONB column, so a receipt read back from the database has
    # `"from"` and not `:from`. Read as `receipt.content[:from]` alone, the
    # lookup missed on every reloaded receipt and the event's own sender was
    # silently replaced by the configured default.
    from = AshDispatch.ContentMap.get_content(receipt.content, :from)

    cond do
      # From field stored as map with name/email (from event module)
      is_map(from) ->
        from

      # From field is a tuple {name, email} - convert to map for JSON serialization
      is_tuple(from) ->
        {name, email} = from
        %{"name" => name, "email" => email}

      # From field is a string email address
      is_binary(from) ->
        from

      # Fallback to configured default
      true ->
        %{"name" => Config.default_from_name(), "email" => Config.default_from_email()}
    end
  end

  @doc false
  # The channel's delivery time as an Oban `schedule_in` value.
  #
  # `{:at, %DateTime{}}` used to fall into the catch-all and send
  # IMMEDIATELY — the documented absolute-time API silently did nothing.
  # It now goes through `Channel.calculate_delay/1`, clamped at 0 so a
  # past datetime means "now" rather than a negative schedule_in.
  #
  # Public-but-undocumented so the mapping is testable without an Oban
  # instance (same reason as `resolve_attachments/2`).
  def schedule_seconds(%Channel{time: {:in, seconds}}), do: seconds

  def schedule_seconds(%Channel{time: {:at, %DateTime{}}} = channel) do
    channel
    |> Channel.calculate_delay()
    |> max(0)
  end

  # A digest channel never reaches the scheduler: its emails are batched (or,
  # when the digest does not apply, sent now).
  def schedule_seconds(%Channel{time: {:digest, _window}}), do: 0

  def schedule_seconds(%Channel{time: {:window, _window}}) do
    Channel.warn_window_deprecated()
    0
  end

  def schedule_seconds(_), do: 0
end
