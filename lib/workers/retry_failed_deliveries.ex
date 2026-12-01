defmodule AshDispatch.Workers.RetryFailedDeliveries do
  @moduledoc """
  Cron worker that automatically retries failed delivery receipts.

  Runs periodically via Oban.Plugins.Cron. Queries for delivery receipts that:
  - Have status == :failed (temporary failure)
  - Have retry_count < max_retries (default: 5)
  - Either haven't been retried yet OR last retry was > retry_delay_minutes ago
  - Are not permanently failed (:failed_permanent)

  ## Queue

  The worker runs in `:default`. To run it where the email workers run - so a
  host that pauses or scales the `:emails` queue pauses or scales the retries
  with it - set the queue:

      config :ash_dispatch, retry_queue: :emails

  or name it in the cron entry, which wins over the config:

      {"*/5 * * * *", AshDispatch.Workers.RetryFailedDeliveries, queue: :emails}

  The default stays `:default` in 0.9.x, because a host without an `:emails`
  entry for it would otherwise stop retrying without notice.

  For each eligible receipt:
  1. Re-enqueues appropriate Oban worker (SendEmail for now)
  2. Updates receipt status to :scheduled
  3. Increments retry_count
  4. Sets last_retry_at timestamp

  If a receipt has hit max_retries, it will be marked as :failed_permanent by the SendEmail
  worker on the final attempt.

  ## Configuration

  Configure retry behavior:

      config :ash_dispatch,
        max_retries: 5,              # Max retry attempts before permanent failure
        retry_delay_minutes: 15      # Minutes to wait between retries

  ## Scheduling

  Add to Oban cron config:

      config :my_app, Oban,
        plugins: [
          {Oban.Plugins.Cron,
           crontab: [
             # Retry failed deliveries every 15 minutes
             {"*/15 * * * *", AshDispatch.Workers.RetryFailedDeliveries}
           ]}
        ]

  ## Exponential Backoff

  The retry delay is constant (15 minutes by default), but you can implement
  exponential backoff by checking retry_count in the worker:

      # Custom delay based on retry count
      delay_minutes = retry_delay_minutes * (2 ** retry_count)

  ## Example Output

      [info] RetryFailedDeliveries: Found 3 failed deliveries to retry
      [info] Retried delivery: receipt_id=abc123, event=order.created, transport=email, retry_count=2
      [info] Retry results: 3 succeeded, 0 failed

  ## Monitoring

  Track retry metrics in your monitoring system:
  - Number of failed receipts retried per run
  - Success/failure rate of retries
  - Receipts hitting max_retries (becoming :failed_permanent)
  """

  use Oban.Worker,
    queue: :default,
    max_attempts: 1

  alias AshDispatch.Config
  alias AshDispatch.Tenancy
  alias AshDispatch.Workers.Stranded

  require Ash.Query
  require Logger

  # The queue is read at runtime rather than baked in by `use Oban.Worker`, so
  # a host can move the retries to the queue its mail runs in without a fork.
  # `Oban.Cron` merges the crontab entry's options over these, so a `queue:` in
  # the cron entry still wins.
  @impl Oban.Worker
  def __opts__ do
    Keyword.put(super(), :queue, Config.retry_queue())
  end

  @default_max_retries 5
  @default_retry_delay_minutes 15

  @doc """
  Processes the retry job.

  Queries for eligible failed receipts and retries them.

  ## Returns

  - `:ok` on success (even if individual retries fail)
  - `{:error, reason}` if the query itself fails
  """
  @impl Oban.Worker
  def perform(%Oban.Job{args: args}) do
    case AshDispatch.Tenancy.Cron.plan(args) do
      {:run, tenant} -> run(tenant)
      {:fan_out, tenants} -> AshDispatch.Tenancy.Cron.fan_out(__MODULE__, tenants)
      :no_tenants -> AshDispatch.Tenancy.Cron.no_tenants(__MODULE__)
    end
  end

  @doc false
  # How recent is too recent: a receipt whose `last_retry_at` is after this is
  # left for the next pass. On `AshDispatch.Clock`, so a host that configured
  # one can move this cut-off in a test without waiting for the delay. Public
  # for that reason only; not API.
  @spec cutoff(number()) :: DateTime.t()
  def cutoff(retry_delay_minutes) do
    DateTime.add(AshDispatch.Clock.utc_now(), -retry_delay_minutes * 60, :second)
  end

  defp run(tenant) do
    max_retries = get_config(:max_retries, @default_max_retries)
    retry_delay_minutes = get_config(:retry_delay_minutes, @default_retry_delay_minutes)

    # Calculate cutoff time (don't retry if last attempt was too recent)
    cutoff_time = cutoff(retry_delay_minutes)

    Logger.info(
      "RetryFailedDeliveries: Starting retry job (max_retries=#{max_retries}, delay=#{retry_delay_minutes}m)"
    )

    # Query for eligible failed receipts, in this pass's tenant
    resource = Config.delivery_receipt_resource()

    query =
      resource
      |> Ash.Query.filter(status == :failed)
      |> Ash.Query.filter(retry_count < ^max_retries)
      |> Ash.Query.filter(is_nil(last_retry_at) or last_retry_at < ^cutoff_time)
      |> Ash.Query.limit(100)
      # Oldest failures first
      |> Ash.Query.sort(inserted_at: :asc)

    # Receipts stranded in :scheduled are swept FIRST, so anything rescued in
    # this pass is already `:failed` when the query below runs and gets its
    # retry immediately instead of waiting a further cycle.
    sweep_stranded(tenant)

    # Digests whose flush job was lost or raced (`AshDispatch.Digest`): every
    # group that is due goes out now, so a missing job costs at most one retry
    # interval. A group that is not due yet is left to its own job. Errors are
    # logged inside and never stop the retry pass.
    AshDispatch.Digest.sweep(tenant)

    case Ash.read(query, [authorize?: false] ++ Tenancy.opts(resource, tenant)) do
      {:ok, receipts} ->
        receipts = Enum.map(receipts, &Tenancy.remember(&1, tenant))
        count = length(receipts)

        if count > 0 do
          Logger.info("RetryFailedDeliveries: Found #{count} failed deliveries to retry")

          results =
            Enum.map(receipts, fn receipt ->
              retry_receipt(receipt, max_retries)
            end)

          succeeded = Enum.count(results, &(&1 == :ok))
          failed = Enum.count(results, &(&1 != :ok))

          Logger.info(
            "RetryFailedDeliveries: Retry results: #{succeeded} succeeded, #{failed} failed"
          )
        else
          Logger.debug("RetryFailedDeliveries: No failed deliveries to retry")
        end

        :ok

      {:error, reason} ->
        Logger.error(
          "RetryFailedDeliveries: Failed to query for failed deliveries: #{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  @doc """
  Sweeps receipts stranded in `:scheduled`, and in `:sending` when a host has
  asked for it.

  `:scheduled` promises that a job is coming. Nothing ever checked whether one
  actually was, and this sweep is that check. See
  `AshDispatch.Workers.Stranded` for why the three outcomes are what they are
  — the short version is that the grace period stops us racing a live job,
  and the staleness ceiling stops us delivering a months-old mail to someone
  who has long since moved on.

  `:sending` is swept only under `config :ash_dispatch, stranded_sending:`
  (`:close` or `:rescue`); `:ignore` is the default and the behaviour of every
  release before 0.10.0. The reason it is a choice at all is that a `:sending`
  receipt may already have reached the provider, so resending it is an
  at-least-once delivery.

  Errors are logged and swallowed: a sweep that cannot read must not take the
  ordinary retry pass down with it, and the two passes cannot take each other
  down either.
  """
  @spec sweep_stranded(term()) :: :ok
  def sweep_stranded(tenant \\ nil) do
    stuck_after =
      get_config(:stranded_stuck_after_minutes, Stranded.default_stuck_after_minutes())

    stale_after = get_config(:stranded_stale_after_hours, Stranded.default_stale_after_hours())
    opts = [stuck_after_minutes: stuck_after, stale_after_hours: stale_after]

    # Once per sweep, not once per receipt: a misspelled `stranded_sending:`
    # should say so on every pass and not a hundred times on one.
    Stranded.forget_warning()

    sweep_status(:scheduled, tenant, opts)

    # `:sending` is a separate pass and a separate query, because what it means
    # is different: the provider may already have the message. Off unless a
    # host says otherwise — see `AshDispatch.Workers.Stranded`.
    if Stranded.sending_mode() != :ignore do
      sweep_status(:sending, tenant, opts)
    end

    :ok
  end

  defp sweep_status(status, tenant, opts) do
    resource = Config.delivery_receipt_resource()

    query =
      resource
      |> Ash.Query.filter(status == ^status)
      |> Ash.Query.limit(100)
      |> Ash.Query.sort(inserted_at: :asc)

    case Ash.read(query, [authorize?: false] ++ Tenancy.opts(resource, tenant)) do
      {:ok, []} ->
        :ok

      {:ok, receipts} ->
        # One read for the whole pass, for the receipts already loaded.
        job_states = job_states(receipts)

        tally =
          receipts
          |> Enum.map(fn receipt ->
            job_state = Map.get(job_states, Map.get(receipt, :oban_job_id))

            handle_stranded(
              Tenancy.remember(receipt, tenant),
              status,
              Keyword.put(opts, :job_state, job_state)
            )
          end)
          |> Enum.frequencies()

        if Map.get(tally, :leave, 0) != length(receipts) do
          Logger.warning(
            "RetryFailedDeliveries: stranded sweep (#{status}) — " <>
              "#{Map.get(tally, :rescue, 0)} rescued, #{Map.get(tally, :close, 0)} closed, " <>
              "#{Map.get(tally, :leave, 0)} still in flight"
          )
        end

        :ok

      {:error, reason} ->
        Logger.error(
          "RetryFailedDeliveries: stranded sweep (#{status}) query failed: #{inspect(reason)}"
        )

        :ok
    end
  rescue
    error ->
      Logger.error(
        "RetryFailedDeliveries: stranded sweep (#{status}) crashed: #{Exception.message(error)}"
      )

      :ok
  end

  # The state of each receipt's Oban job, by job id. A receipt in `:scheduled`
  # whose job is still waiting is a delayed send, not a stranded one, and the
  # sweep must leave it alone (`Stranded.action/2`). Without a configured repo,
  # or if the lookup fails, no state is known and age alone decides, as it did
  # before the sweep looked at jobs at all.
  defp job_states(receipts) do
    ids =
      receipts
      |> Enum.map(&Map.get(&1, :oban_job_id))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    case {ids, Config.repo()} do
      {[], _} ->
        %{}

      {_, nil} ->
        %{}

      {ids, repo} ->
        import Ecto.Query, only: [from: 2]

        from(j in Oban.Job, where: j.id in ^ids, select: {j.id, j.state})
        |> repo.all(oban_prefix())
        |> Map.new()
    end
  rescue
    error ->
      Logger.warning(
        "RetryFailedDeliveries: could not read job states, deciding on age alone: " <>
          Exception.message(error)
      )

      %{}
  end

  @doc false
  # A host that runs Oban in a schema of its own (`prefix: "oban"`) keeps its
  # job table there, and a query without the prefix reads `public.oban_jobs`
  # — which either does not exist, or is somebody else's. Asked of Oban
  # rather than configured again here, and `[]` when Oban is not running,
  # which is the same "no state known" the rest of this function falls back
  # to. Public-but-undocumented so the two answers can be tested.
  @spec oban_prefix() :: keyword()
  def oban_prefix do
    case Oban.config() do
      %{prefix: prefix} when is_binary(prefix) and prefix != "" -> [prefix: prefix]
      _ -> []
    end
  rescue
    _ -> []
  catch
    _, _ -> []
  end

  defp handle_stranded(receipt, status, opts) do
    reference = Map.get(receipt, :updated_at) || Map.get(receipt, :inserted_at)

    decision =
      case status do
        :scheduled ->
          Stranded.action(reference, opts)

        :sending ->
          # The receipt's own budget goes with it: `:rescue` hands a receipt to
          # machinery that only looks at receipts with retries LEFT, so one
          # whose budget is spent is closed rather than parked in `:failed`
          # for ever.
          Stranded.sending_action(
            reference,
            nil,
            opts ++
              [
                retry_count: Map.get(receipt, :retry_count) || 0,
                max_retries: get_config(:max_retries, @default_max_retries)
              ]
          )
      end

    case decision do
      :leave ->
        :leave

      :rescue ->
        # Moved to :failed so the machinery that already exists takes over.
        # No second send path, no new terminal state.
        mark_failed(receipt, rescue_reason(status))
        :rescue

      :close ->
        mark_failed_permanent(receipt, close_reason(status, reference, opts))
        :close
    end
  end

  defp rescue_reason(:scheduled),
    do: "Stranded in :scheduled with no live job — returned for retry."

  defp rescue_reason(:sending), do: Stranded.sending_rescue_reason()

  defp close_reason(:scheduled, reference, opts), do: Stranded.close_reason(reference, opts)
  defp close_reason(:sending, reference, opts), do: Stranded.sending_close_reason(reference, opts)

  @doc """
  Retry a single failed delivery receipt.

  Re-enqueues the appropriate worker based on transport and updates receipt state.

  ## Parameters

  - `receipt` - DeliveryReceipt struct to retry
  - `max_retries` - Maximum number of retries allowed

  ## Returns

  - `:ok` on success
  - `{:error, reason}` on failure
  """
  # ORDERING MATTERS: the receipt must be moved to `:scheduled` BEFORE the
  # Oban job is enqueued.
  #
  # This used to enqueue first. Oban picks a job up within milliseconds, so
  # the worker regularly ran while the receipt was still `:failed`.
  # `mark_sending` had no transition from `:failed`, so the worker hit its
  # no-matching-transition branch, logged "likely duplicate job" and returned
  # `:ok`. The job completed green, no mail was sent, and the receipt was then
  # set to `:scheduled` — a state nothing monitors and that this worker
  # (which queries `status == :failed`) never picks up again.
  #
  # Every retry was a coin flip. In one production deployment this had
  # silently dropped 17 emails over eight months — every enqueued job showed
  # `completed` and zero receipts showed `failed`, so nothing surfaced
  # anywhere.
  def retry_receipt(%{__struct__: _} = receipt, max_retries) do
    # Check if this will be the final retry
    next_retry_count = (receipt.retry_count || 0) + 1
    is_final_retry = next_retry_count >= max_retries

    # `ash_dispatch_enqueue?: false`: the `:retry` action enqueues on its own
    # (Changes.EnqueueRetryJob, for the admin path), and this function enqueues
    # below because it needs the result. Both used to run.
    case receipt
         |> Ash.Changeset.new()
         |> Ash.Changeset.set_context(%{ash_dispatch_enqueue?: false})
         |> Ash.Changeset.for_update(:retry, %{})
         |> Tenancy.set(Tenancy.of(receipt))
         |> Ash.update(authorize?: false) do
      {:ok, updated_receipt} ->
        updated_receipt = Tenancy.remember(updated_receipt, Tenancy.of(receipt))

        case enqueue_worker(updated_receipt, is_final_retry) do
          {:ok, :already_handled} ->
            # Transport handled the full lifecycle synchronously (e.g. in_app
            # retry) — the receipt has already been marked :sent.
            Logger.info(
              "RetryFailedDeliveries: Retried delivery (direct): receipt_id=#{receipt.id}, event=#{receipt.event_id}, transport=#{receipt.transport}"
            )

            :ok

          {:ok, _job} ->
            log_level = if is_final_retry, do: :warning, else: :info

            Logger.log(
              log_level,
              "RetryFailedDeliveries: Retried delivery: receipt_id=#{receipt.id}, event=#{receipt.event_id}, transport=#{receipt.transport}, retry_count=#{updated_receipt.retry_count}#{if is_final_retry, do: " (FINAL RETRY)", else: ""}"
            )

            :ok

          {:error, reason} ->
            Logger.error(
              "RetryFailedDeliveries: Failed to enqueue retry job: receipt_id=#{receipt.id}, transport=#{receipt.transport}, reason=#{inspect(reason)}"
            )

            # The receipt is now `:scheduled` with no job behind it — exactly
            # the invisible state this function exists to avoid. Put it back
            # to `:failed` so the next cron run sees it, or retire it for good
            # once the retries are spent.
            if (receipt.retry_count || 0) >= max_retries - 1 do
              mark_failed_permanent(
                updated_receipt,
                "Failed to enqueue retry after #{max_retries} attempts: #{inspect(reason)}"
              )
            else
              mark_failed(updated_receipt, "Failed to enqueue retry job: #{inspect(reason)}")
            end

            {:error, reason}
        end

      {:error, reason} ->
        Logger.error(
          "RetryFailedDeliveries: Failed to update receipt before retry: receipt_id=#{receipt.id}, reason=#{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  # Private functions

  defp get_config(key, default) do
    # These are worker-specific config options not in Config module
    Application.get_env(:ash_dispatch, key, default)
  end

  # Which transports can be retried, and how, lives in
  # AshDispatch.Transport.Retry — the same map the admin actions in
  # Changes.EnqueueRetryJob use. It used to exist in two copies, so a transport
  # could be retried by the cron but not from admin.
  #
  # `new_for_receipt/1` rather than a bare %{receipt_id: _}: the email variant
  # carries the original job's attachments, which live only in the job args.
  defp enqueue_worker(%{transport: transport} = receipt, _is_final_retry) do
    case AshDispatch.Transport.Retry.strategy(transport) do
      {:worker, _} ->
        AshDispatch.Transport.Retry.enqueue_worker(receipt)

      {:direct, module} ->
        # Synchronous delivery — retried inline. retry_from_receipt/1 handles
        # the whole lifecycle (creates the notification and marks :sent), so
        # :already_handled tells the caller to skip its own status update.
        case module.retry_from_receipt(receipt) do
          :ok -> {:ok, :already_handled}
          error -> error
        end

      :unsupported ->
        Logger.warning(
          "RetryFailedDeliveries: Retry not yet implemented for transport: #{transport}, receipt_id=#{receipt.id}"
        )

        {:error, :transport_not_supported}
    end
  end

  defp mark_failed(receipt, error_message) do
    receipt
    |> Tenancy.changeset_for_update(:mark_failed, %{error_message: error_message})
    |> Ash.update(authorize?: false)
    |> case do
      {:ok, _updated} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "RetryFailedDeliveries: Failed to mark receipt back as failed: receipt_id=#{receipt.id}, reason=#{inspect(reason)}"
        )

        {:error, reason}
    end
  end

  defp mark_failed_permanent(receipt, error_message) do
    Logger.error(
      "RetryFailedDeliveries: Marking receipt as permanently failed: receipt_id=#{receipt.id}, error=#{error_message}"
    )

    receipt
    |> Tenancy.changeset_for_update(:mark_failed_permanent, %{error_message: error_message})
    |> Ash.update(authorize?: false)
    |> case do
      {:ok, _updated} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "RetryFailedDeliveries: Failed to mark receipt as permanently failed: receipt_id=#{receipt.id}, reason=#{inspect(reason)}"
        )

        {:error, reason}
    end
  end
end
