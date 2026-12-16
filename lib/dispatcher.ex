defmodule AshDispatch.Dispatcher do
  @moduledoc """
  Core dispatcher that handles event delivery across all transports.

  This module orchestrates the dispatch process:
  1. Creates DeliveryReceipt with full content
  2. Routes to appropriate transport handler
  3. Updates receipt status based on delivery result

  ## Receipt-First Pattern

  All deliveries follow the receipt-first pattern:
  - Receipt created BEFORE delivery attempt
  - Full content stored in receipt (enables retries without re-rendering)
  - Status tracked through lifecycle: pending → scheduled/sent → failed

  ## Transport Routing

  - `:in_app` → `AshDispatch.Transports.InApp` (synchronous)
  - `:email` → `AshDispatch.Transports.Email` (async via Oban)
  - `:discord` → `AshDispatch.Transports.Discord` (async via Oban)
  - `:slack` → `AshDispatch.Transports.Slack` (async via Oban)
  - `:slack_dm` → `AshDispatch.Transports.SlackDM` (async via Oban)
  - `:slack_channel` → `AshDispatch.Transports.SlackChannel` (async via Oban)
  - `:sms` → `AshDispatch.Transports.SMS` (async via Oban)
  - `:webhook` → `AshDispatch.Transports.Webhook` (async via Oban)
  - `:broadcast` → `AshDispatch.Transports.Broadcast` (lightweight, no receipt)
  - `:oban` → `AshDispatch.Transports.Oban` (lightweight, enqueues
    arbitrary worker named in event `:metadata`; no receipt)
  """

  alias AshDispatch.Config
  alias AshDispatch.Context
  alias AshDispatch.ChannelResolver
  alias AshDispatch.Delivery
  alias AshDispatch.EligibleRecipient
  alias AshDispatch.EventResolver
  alias AshDispatch.Gate
  alias AshDispatch.Tenancy
  alias AshDispatch.Naming
  alias AshDispatch.Transports.SlackChannel
  alias AshDispatch.Event.RecipientExtractor
  alias AshDispatch.Helpers.RecordReader

  require Logger

  @doc """
  Dispatches an event by ID with data and variables.

  This is the high-level dispatch function that applications use.
  It looks up the event module, creates channels, and dispatches to all of them.

  ## Parameters

  - `event_id` - The event identifier (e.g., "requests.new_reseller_request")
  - `data` - Map of domain data (resources, users, etc.)
  - `variables` - Map of template variables (tokens, simple values, etc.) - defaults to %{}
  - `opts` - dispatch options, for manual sends (the ManualTrigger `:trigger`
    action passes them):
    - `:channels` - only dispatch channels matching one of these filter maps,
      e.g. `[%{transport: :email, audience: :user}]`
    - `:recipient_email` - send to this address instead of the resolved
      recipient. Only email channels are dispatched; each renders for its
      first resolved recipient and creates one receipt, to this address and
      without a `user_id`, with `content.manual_override` recording the
      address, the recipient it replaced and the actor
    - `:skip_preferences` - bypass the recipients' opt-out for this dispatch
      (recorded the same way)
    - `:actor` - who caused the event (a user struct or a map with `:id`).
      Kept as `context.actor`, and its id is stored on every receipt as
      `actor_id`. A channel with `exclude_actor: true` leaves them out — the
      default since 0.9.0; `config :ash_dispatch,
      exclude_actor_on_manual_dispatch: false` turns that off. `context.user`
      is not changed by it: it is still found in `data`. It is also who
      asked, for the override record above
    - `:tenant` - the tenant the event happened in, as `context.tenant`. The
      preference checker gets it as `opts[:tenant]` and in-app notifications
      store it

  ## Returns

  - `{:ok, results}` - List of delivery receipt results
  - `{:error, reason}` - If event not found or dispatch fails

  ## Data vs Variables

  Use `data` for:
  - Domain resources (User, Order, Ticket, etc.)
  - Structured Ash resources
  - Objects that need relationship traversal

  Use `variables` for:
  - Authentication tokens (reset_token, confirmation_token)
  - Simple template values
  - Computed values that don't need relationships

  This separation prevents naming conflicts and makes the intent clearer.

  ## Examples

      # Dispatch with authentication token
      AshDispatch.Dispatcher.dispatch(
        "accounts.password_reset",
        %{user: user},
        %{reset_token: token}
      )

      # Dispatch with invitation data
      AshDispatch.Dispatcher.dispatch(
        "accounts.invited",
        %{invited_user: user, invited_by: admin},
        %{invitation_token: token, custom_message: message}
      )

      # Dispatch an order created event (no variables needed)
      AshDispatch.Dispatcher.dispatch(
        "orders.created",
        %{order: order, user: user}
      )
  """
  # Function head with default parameters
  def dispatch(event_id, data, variables \\ %{}, opts \\ [])

  # Module-typed overload — resolve event_id via EventRegistry reverse-lookup.
  # Eliminates hand-typed event_id strings at call sites (typo risk). Forge.Binding
  # 019e2795-afd4 (Mosis project) — surfaced during predict_incremental wiring
  # where the dispatch ID `"admin_events.corpus_fill_completed"` was typed by hand
  # at the emission site with no compile-time validation against the DSL.
  #
  # Usage:
  #     AshDispatch.Dispatcher.dispatch(MyApp.Events.OrderCreated, %{...}, %{...})
  # Equivalent to:
  #     AshDispatch.Dispatcher.dispatch(MyApp.Events.OrderCreated.id() or registry-id, ...)
  def dispatch(module, data, variables, opts)
      when is_atom(module) and is_map(data) and is_map(variables) and is_list(opts) do
    case resolve_event_id_for_module(module) do
      {:ok, event_id} ->
        dispatch(event_id, data, variables, opts)

      :error ->
        {:error,
         {:event_module_not_registered,
          "module #{inspect(module)} is not registered in any Ash domain's dispatch DSL — " <>
            "either register it via `event(:x, module: #{inspect(module)})` or use the string-id form."}}
    end
  end

  def dispatch(event_id, data, variables, opts)
      when is_binary(event_id) and is_map(data) and is_map(variables) and is_list(opts) do
    with {:ok, override} <- build_override(opts),
         {:ok, prepared} <-
           prepare(event_id, data, variables, Keyword.take(opts, [:actor, :tenant])) do
      context = put_override(prepared.context, override)
      channels = filter_channels(prepared.channels, Keyword.get(opts, :channels), override)

      # Dispatch to all channels
      # Deduplication is opt-in via deduplicate_in_app: true in event config
      results =
        AshDispatch.UserPreference.with_dispatch_scope(fn ->
          dispatch_all_channels(channels, context, prepared.event_config)
        end)

      # Return success if any dispatch succeeded
      if Enum.any?(results, fn
           {:ok, _} -> true
           _ -> false
         end) do
        {:ok, results}
      else
        {:error, :all_dispatches_failed}
      end
    end
  end

  @doc false
  # The opening of the send path — the event's module, the context after
  # `generate_send_variables/2`, the event config and the channels — as one
  # function, because `AshDispatch.Preview` must open the same way. A preview
  # that resolved these itself would be a second implementation of the send
  # path, and a preview that drifts from the send is worse than none: it is
  # believed.
  #
  # Options: `:actor` (`context.actor`), `:tenant` (`context.tenant`) and
  # `:send_variables?`.
  @spec prepare(String.t(), map(), map(), keyword()) ::
          {:ok, %{module: module(), context: Context.t(), event_config: map(), channels: list()}}
          | {:error, term()}
  def prepare(event_id, data, variables, opts \\ []) do
    # Use centralized EventResolver for consistent event lookup
    case EventResolver.find_module(event_id) do
      {:ok, event_module} ->
        # Create initial context (before generate_send_variables)
        initial_context = %Context{
          event_id: event_id,
          data: data,
          variables: variables,
          user: extract_user_from_data(data),
          actor: Keyword.get(opts, :actor),
          tenant: Keyword.get(opts, :tenant)
        }

        # Generate real variables using EventResolver (handles function_exported? and error handling)
        # This allows events to provide real data (tokens, etc.) for actual sending
        # while using sample_data() for previews.
        #
        # `send_variables?: false` is the preview: generate_send_variables/2 is
        # where events MINT things — reset tokens, invitation JWTs, rows in the
        # database — and a preview must never do that. It renders with the
        # variables it was given.
        generated =
          if Keyword.get(opts, :send_variables?, true) do
            EventResolver.generate_send_variables(event_module, initial_context, variables)
          else
            {:ok, variables}
          end

        case generated do
          {:ok, enhanced_variables} ->
            # Update context with enhanced variables
            context = %{initial_context | variables: enhanced_variables}

            # Use centralized ChannelResolver for consistent priority logic
            channels = ChannelResolver.resolve(event_id, event_module, context)

            {:ok,
             %{
               module: event_module,
               context: context,
               event_config: registry_event_config(event_id, event_module),
               channels: channels
             }}

          {:error, reason} ->
            Logger.error("generate_send_variables failed for #{event_id}: #{inspect(reason)}")
            {:error, reason}
        end

      {:error, :not_found} ->
        Logger.error("Event module not found for event_id: #{event_id}")
        {:error, :event_not_found}
    end
  end

  # Build event config — pull the inline event's :metadata +
  # :content into event_config so transports that depend on
  # them (e.g. AshDispatch.Transports.Oban needs
  # event_config[:metadata][:oban_worker]) read the substrate
  # the DSL declared. Pre-fix, event_config only carried
  # :module, so :oban transport always logged
  # "missing oban_worker in metadata" and silently skipped
  # the enqueue. ω.13.swarm-2c103-test-bugs.
  defp registry_event_config(event_id, event_module) do
    case AshDispatch.EventRegistry.find_event(event_id) do
      {:ok, event_info} ->
        %{
          module: event_module,
          metadata: event_info[:metadata] || [],
          content: event_info[:content] || []
        }

      {:error, _} ->
        %{module: event_module}
    end
  end

  # ── Manual overrides (the `dispatch/4` options) ─────────────────────
  #
  # `:recipient_email` replaces the resolved recipient. It exists for "send a
  # test to myself", where the one thing that must never happen is that the
  # REAL recipient gets the letter — so the override is total:
  #
  # - only `:email` channels are dispatched: an in-app notification or an SMS
  #   cannot be redirected to an address, and would reach the real person;
  # - each channel renders for its first resolved recipient, so the letter
  #   reads exactly like theirs, and creates ONE receipt — to the override
  #   address and without a `user_id`, so the real user's preferences,
  #   notifications and counters are never touched;
  # - the receipt says so: `content.manual_override` records the address, the
  #   recipient it replaced and who asked for it.
  #
  # `:skip_preferences` bypasses the opt-out gate for this dispatch and is
  # recorded the same way.
  defp build_override(opts) do
    recipient_email =
      case Keyword.get(opts, :recipient_email) do
        nil -> nil
        email -> email |> to_string() |> String.trim()
      end

    skip_preferences = Keyword.get(opts, :skip_preferences, false) == true

    cond do
      recipient_email == "" ->
        {:error, :invalid_recipient_email}

      is_nil(recipient_email) and not skip_preferences ->
        {:ok, nil}

      true ->
        {:ok,
         %{
           recipient_email: recipient_email,
           skip_preferences: skip_preferences,
           actor_id: extract_user_id_from_recipient(Keyword.get(opts, :actor))
         }}
    end
  end

  defp put_override(context, nil), do: context

  defp put_override(context, override) do
    Context.merge_metadata(context, %{ash_dispatch_override: override})
  end

  @doc false
  # The override `dispatch/4` put on the context, or `nil`. Read by the
  # transports' opt-out gate and when the receipt is built.
  def override(%{metadata: %{ash_dispatch_override: override}}), do: override
  def override(_context), do: nil

  defp filter_channels(channels, filters, override) do
    channels =
      case filters do
        [_ | _] ->
          Enum.filter(channels, fn channel ->
            Enum.any?(filters, fn filter ->
              Enum.all?(filter, fn {key, value} -> Map.get(channel, key) == value end)
            end)
          end)

        _ ->
          channels
      end

    case override do
      %{recipient_email: email} when is_binary(email) ->
        {email_channels, other} = Enum.split_with(channels, &(&1.transport == :email))

        Enum.each(other, fn channel ->
          Logger.info(
            "Recipient override: #{channel.transport}/#{channel.audience} not dispatched " <>
              "(only email can be redirected to #{email})"
          )
        end)

        email_channels

      _ ->
        channels
    end
  end

  @doc """
  `dispatch/3` wrapped in rescue + log, always returning `:ok`. Never raises.

  For call sites where dispatch failure must NOT fail the upstream operation:
  background fan-out signals, observability events, admin broadcasts. Where
  delivery failure should fail the caller (transactional side-effects,
  user-facing notifications the action depends on), call `dispatch/3`
  directly and handle the return value.
  """
  @spec dispatch_safely(String.t() | module(), map(), map()) :: :ok
  def dispatch_safely(event, data \\ %{}, variables \\ %{}) do
    case dispatch(event, data, variables) do
      {:ok, _} ->
        :ok

      {:error, reason} ->
        Logger.warning("dispatch_safely: #{inspect(event)} failed: #{inspect(reason)}")
        :ok
    end
  rescue
    error ->
      Logger.warning("dispatch_safely: #{inspect(event)} raised: #{Exception.message(error)}")
      :ok
  end

  @doc """
  Low-level dispatch function that dispatches to a specific channel with a pre-built context.

  This is used internally and by DSL-based events that build their own context.
  Most applications should use the high-level `dispatch/2` or `dispatch/3` functions instead.

  ## Parameters

  - `context` - Pre-built AshDispatch.Context struct
  - `channel` - AshDispatch.Channel struct
  - `event_config` - Event configuration map (with :module, :content, etc.)

  ## Returns

  - `{:ok, receipt}` - DeliveryReceipt if successful
  - `{:error, reason}` - If dispatch fails
  """
  def dispatch_channel(context, channel, event_config) do
    cond do
      not channel_should_send?(context, channel, event_config) ->
        should_send_skip(context, channel)

      # Something this dispatch would write lives in one schema per tenant and
      # it does not know which. Asked once per channel, and refused rather
      # than written to `public`: a row in the wrong schema is worse than no
      # row, because it looks like one.
      resource = per_tenant_resource(context, channel) ->
        Logger.error("""
        AshDispatch: this dispatch has no tenant, and #{inspect(resource)}
        stores its rows per tenant. Nothing was sent.

        Event: #{context.event_id} (#{channel.transport}/#{channel.audience})

        Pass `tenant:` to `Dispatcher.dispatch/4`, or run the action that triggers
        the event with a tenant. An event that genuinely has no tenant needs
        resources that are not per tenant (see AshDispatch.Tenancy).
        """)

        {:error, :tenant_required}

      true ->
        do_dispatch_channel(
          context,
          channel,
          event_config,
          gate_hold(context, channel, event_config)
        )
    end
  end

  # Which of the library's resources this dispatch would have to write without
  # a tenant, or `nil`.
  #
  # Until 0.9.4-rc.1 only the receipt was consulted, so a host that switched
  # only `Notification.Base` or `Preference.Base` to `:context` got
  # `TenantRequired` from deep inside the in-app create or the preference
  # read — which `ReceiptStatus.mark_failed` turns into an Oban retry, for
  # ever — instead of the loud refusal this release is proud of.
  defp per_tenant_resource(context, channel) do
    if is_nil(Map.get(context, :tenant)) do
      cond do
        not skip_receipt_for_transport?(channel.transport) and Tenancy.receipts_per_tenant?() ->
          Config.delivery_receipt_resource()

        channel.transport == :in_app and Tenancy.notifications_per_tenant?() ->
          Config.notification_resource()

        Tenancy.preferences_per_tenant?() ->
          Config.preference_resource()

        true ->
          nil
      end
    end
  end

  defp should_send_skip(context, channel) do
    Logger.debug(
      "Dispatch skipped by should_send?/2: #{context.event_id} (#{channel.transport}/#{channel.audience})"
    )

    {:ok, :skipped_should_send}
  end

  # The event's gate (`AshDispatch.Gate`), asked once per channel. A closed
  # gate does not abort the channel: the recipients are still resolved and
  # their receipts still written, and then held — "a skipped record for each
  # channel that would have been used" is the whole point of a gate over a
  # boolean guard.
  defp gate_hold(context, channel, event_config) do
    case Gate.dispatch_verdict(context, channel, event_config) do
      :open -> nil
      {:closed, reason} -> reason
    end
  end

  defp do_dispatch_channel(context, channel, event_config, hold) do
    {context, recipients} = recipients_for(context, channel, event_config)

    # One preference read for the whole channel instead of one per receipt,
    # when the configured checker can batch (`c:UserPreference.prefetch/2`).
    # Nothing is delivered under a hold, so nothing is read for it either.
    if is_nil(hold) do
      AshDispatch.UserPreference.prefetch(
        Enum.map(recipients, &get_user_id(&1, channel, event_config)),
        context,
        channel,
        event_config
      )
    end

    # Create one receipt per recipient
    results =
      Enum.map(recipients, fn recipient ->
        dispatch_to_recipient(context, channel, event_config, recipient, hold)
      end)

    # Return success if at least one dispatch succeeded
    successful =
      Enum.filter(results, fn
        {:ok, _} -> true
        _ -> false
      end)

    if length(successful) > 0 do
      {:ok, Enum.map(successful, fn {:ok, receipt} -> receipt end)}
    else
      {:error, :all_dispatches_failed}
    end
  end

  @doc false
  # Who one channel goes to, and the context it is rendered in: the
  # channel-level load applied, the recipients resolved, the actor filtered
  # out when the channel says so. Shared with `AshDispatch.Preview`, which
  # renders for the first of these recipients — the same person the send
  # would have written to first.
  #
  # Under a recipient override (`dispatch/4`) a channel goes to exactly ONE
  # recipient: the first resolved one, whose letter is rendered and then
  # addressed to the override. Without anyone resolved there is still a letter
  # to test, so the override address stands in for the recipient too.
  @spec recipients_for(Context.t(), AshDispatch.Channel.t(), map()) :: {Context.t(), list()}
  def recipients_for(context, %{transport: :slack_channel} = channel, _event_config) do
    # A Slack channel is one address, not a set of people: one post, one
    # receipt, whatever the audience is called and however many people it
    # would have resolved to. No user either, so one person's opt-out cannot
    # silence the channel.
    {apply_channel_load(context, channel), [SlackChannel.recipient(channel)]}
  end

  def recipients_for(context, channel, event_config) do
    # Apply channel-level load (additional to event-level load)
    context = apply_channel_load(context, channel)

    # Resolve recipients for this channel
    recipients = resolve_recipients_for_channel(context, channel, event_config)

    # Filter out actor if exclude_actor is set
    recipients = filter_out_actor(recipients, context, channel, event_config)

    case override(context) do
      %{recipient_email: email} when is_binary(email) ->
        case recipients do
          [first | _] -> {context, [first]}
          [] -> {context, [%{email: email}]}
        end

      _ ->
        {context, recipients}
    end
  end

  # Dispatch to all channels with optional deduplication based on deduplicate_group
  # Channels with the same deduplicate_group are deduplicated - user gets max one notification per group
  defp dispatch_all_channels(channels, context, event_config) do
    # Check if any channels have deduplicate_group set
    has_dedup_groups? = Enum.any?(channels, & &1.deduplicate_group)

    if has_dedup_groups? do
      dispatch_with_deduplication(channels, context, event_config)
    else
      # No deduplication - dispatch each channel independently (default)
      Enum.map(channels, fn channel ->
        dispatch_channel(context, channel, event_config)
      end)
    end
  end

  # `should_send?/2` is the event's last-moment guard (e.g. "skip the welcome
  # mail if the user confirmed in the meantime"). It was declared on the
  # behaviour — and implemented by consumer events — but never invoked by the
  # send path, so those guards silently never ran. A guard must never abort
  # dispatch by raising: default to send.
  defp channel_should_send?(context, channel, event_config) do
    case event_config[:module] do
      nil ->
        true

      module ->
        if function_exported?(module, :should_send?, 2) do
          module.should_send?(context, channel) != false
        else
          true
        end
    end
  rescue
    error ->
      Logger.warning(
        "should_send?/2 raised for #{context.event_id}; sending anyway: #{inspect(error)}"
      )

      true
  end

  # Dispatch channels with deduplication based on deduplicate_group
  defp dispatch_with_deduplication(channels, context, event_config) do
    # Skip channels the event's should_send?/2 guard rejects (same gate as
    # dispatch_channel/3 — this path collects recipients itself).
    channels = Enum.filter(channels, &channel_should_send?(context, &1, event_config))

    # Collect all recipients from all channels with their channel info
    recipients_with_channels =
      Enum.flat_map(channels, fn channel ->
        {_channel_context, recipients} = recipients_for(context, channel, event_config)

        Enum.map(recipients, fn recipient ->
          {recipient, channel}
        end)
      end)

    # Apply deduplication - users in the same deduplicate_group get max one notification
    deduplicated_recipients = apply_group_deduplication(recipients_with_channels, event_config)

    # The gate is asked once per channel here too, not once per recipient.
    holds = Map.new(channels, &{&1, gate_hold(context, &1, event_config)})

    deduplicated_recipients
    |> Enum.group_by(fn {_recipient, channel} -> channel end, fn {recipient, _} -> recipient end)
    |> Enum.each(fn {channel, recipients} ->
      if is_nil(holds[channel]) do
        AshDispatch.UserPreference.prefetch(
          Enum.map(recipients, &get_user_id(&1, channel, event_config)),
          context,
          channel,
          event_config
        )
      end
    end)

    # Dispatch to each recipient using their associated channel
    Enum.map(deduplicated_recipients, fn {recipient, channel} ->
      channel_context = apply_channel_load(context, channel)
      dispatch_to_recipient(channel_context, channel, event_config, recipient, holds[channel])
    end)
  end

  # Apply deduplication based on channel's deduplicate_group
  # Channels with same group are deduplicated - first channel (by DSL order) wins
  # Channels without a group are never deduplicated
  defp apply_group_deduplication(recipients_with_channels, event_config) do
    # Track which user IDs we've seen per dedup group
    {result, _seen} =
      Enum.reduce(recipients_with_channels, {[], %{}}, fn {recipient, channel} = item,
                                                          {acc, seen} ->
        user_id = get_user_id(recipient, channel, event_config)
        dedup_group = channel.deduplicate_group

        cond do
          # No dedup group - always include
          is_nil(dedup_group) ->
            {[item | acc], seen}

          # Check if we've already seen this user in this dedup group
          MapSet.member?(Map.get(seen, dedup_group, MapSet.new()), user_id) ->
            # Skip - user already received notification for this group
            {acc, seen}

          true ->
            # First time seeing this user in this group - include and mark as seen
            new_seen =
              Map.update(seen, dedup_group, MapSet.new([user_id]), &MapSet.put(&1, user_id))

            {[item | acc], new_seen}
        end
      end)

    Enum.reverse(result)
  end

  # Private function that dispatches to a specific recipient.
  #
  # `hold` is the event gate's reason when it is closed, `nil` when it is open
  # (or when the event declares no gate). It is decided once per channel, above.
  defp dispatch_to_recipient(context, channel, event_config, recipient, hold) do
    # Skip receipt creation for lightweight transports (e.g., :broadcast)
    if skip_receipt_for_transport?(channel.transport) do
      dispatch_without_receipt(context, channel, event_config, recipient, hold)
    else
      dispatch_with_receipt(context, channel, event_config, recipient, hold)
    end
  end

  # F1 — receipt-skip is now declared on each Transport via the
  # `use AshDispatch.Transport, skip_receipt?: bool` macro. Lookup
  # routes through `AshDispatch.Transport.Registry` so adding a
  # lightweight transport (broadcast / oban / future) is a single
  # `use` line — no Dispatcher edit needed.
  defp skip_receipt_for_transport?(transport_atom),
    do: AshDispatch.Transport.Registry.skip_receipt?(transport_atom)

  defp extract_user_id_from_recipient(%{id: id}), do: id
  defp extract_user_id_from_recipient(%{"id" => id}), do: id
  defp extract_user_id_from_recipient(_), do: nil

  defp dispatch_without_receipt(context, channel, event_config, recipient, hold) do
    # Build a minimal pseudo-receipt for the transport (no DB write)
    pseudo_receipt = %{
      id: nil,
      event_id: context.event_id,
      transport: channel.transport,
      audience: channel.audience,
      user_id: extract_user_id_from_recipient(recipient),
      recipient: nil,
      content: %{},
      status: :pending,
      metadata: %{}
    }

    # A closed gate, or a recipient who must not be reached, stops a
    # `:broadcast` too — their browser is still subscribed to their topic.
    # There is no receipt to record it on (these transports have none by
    # design, which is what `skip_receipt?: true` means), so the log line is
    # the record.
    case hold ||
           hold_reason(
             EligibleRecipient.resolve_verdict(
               pseudo_receipt,
               context,
               channel,
               event_config,
               recipient
             )
           ) do
      reason when is_binary(reason) ->
        Logger.info(
          "#{channel.transport} not dispatched for #{context.event_id} " <>
            "(#{channel.audience}): #{reason}"
        )

        {:ok, :skipped_not_delivered}

      nil ->
        deliver_without_receipt(pseudo_receipt, context, channel, event_config)
    end
  end

  defp hold_reason({:skip, reason}), do: reason
  defp hold_reason(:send), do: nil

  defp deliver_without_receipt(pseudo_receipt, context, channel, event_config) do
    case dispatch_to_transport(pseudo_receipt, context, channel, event_config) do
      {:ok, _} ->
        Logger.debug("Broadcast dispatched: #{context.event_id} to #{channel.audience}")
        {:ok, :broadcast_sent}

      {:error, reason} ->
        Logger.warning("Broadcast failed: #{context.event_id} — #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp dispatch_with_receipt(context, channel, event_config, recipient, hold) do
    # The transports see the recipient this receipt is for, so the opt-out
    # gate can hand it to the checker (`opts[:recipient]`). In `opts`, not
    # `metadata`: event modules read `context.metadata` and may store it,
    # and a whole user struct must not travel with it.
    context = %{context | opts: Map.put(context.opts || %{}, :ash_dispatch_recipient, recipient)}

    case create_receipt(context, channel, event_config, recipient) do
      {:ok, :skipped_optional} ->
        # Optional channel that can't be delivered (e.g. SMS recipient
        # without a phone number). Counted as success — the channel
        # opted into "best-effort" delivery via `optional: true`.
        {:ok, :skipped_optional}

      {:ok, receipt} ->
        # The receipt is written before either hold is applied, and that is
        # deliberate: a closed gate or a recipient who must not be reached
        # leaves a `:skipped` receipt holding the letter that was written,
        # rather than vanishing from the fan-out without a trace.
        #
        # The gate's reason comes first: it is about the event as a whole, so
        # a host's eligibility check is not run for a letter that is not going
        # out anyway.
        case hold ||
               hold_reason(
                 EligibleRecipient.resolve_verdict(
                   receipt,
                   context,
                   channel,
                   event_config,
                   recipient
                 )
               ) do
          reason when is_binary(reason) ->
            {:ok, Delivery.hold(receipt, reason)}

          nil ->
            deliver_receipt(receipt, context, channel, event_config, recipient)
        end

      {:error, error} ->
        {:error, error}
    end
  end

  defp deliver_receipt(receipt, context, channel, event_config, recipient) do
    case dispatch_to_transport(receipt, context, channel, event_config) do
      {:ok, updated_receipt} ->
        Logger.debug("""
        Event dispatched successfully
        Event: #{context.event_id}
        Transport: #{channel.transport}
        Audience: #{channel.audience}
        Recipient: #{AshDispatch.Log.recipient(recipient)}
        Receipt ID: #{updated_receipt.id}
        Status: #{updated_receipt.status}
        """)

        # Broadcast counters if configured (once per recipient)
        broadcast_counters(context, channel, event_config)

        {:ok, updated_receipt}

      {:error, error} ->
        {:error, error}
    end
  end

  # Private functions

  defp resolve_recipients_for_channel(context, channel, event_config) do
    # Resolve module with runtime fallback (handles compilation order issues)
    module = resolve_event_module(event_config, context)

    # Priority order for recipient resolution:
    # 1. recipient_resolver config (new DSL-based system)
    # 2. Event module recipients/2 callback (if returns non-empty)
    # 3. Legacy audience config (MFA-based)
    cond do
      # New: Use configured recipient resolver module
      resolver = Config.recipient_resolver() ->
        resource = extract_primary_resource(context)
        resolver.resolve(channel.audience, resource, context)

      # If there's a recipient_filter in event_config, use it (inline DSL or event-level config)
      not is_nil(event_config[:recipient_filter]) ->
        AshDispatch.Event.Helpers.resolve_recipients_for_audience(context, channel, event_config)

      # If there's a module, try its recipients callback first
      # But fall back to audience-based resolution if it returns empty
      not is_nil(module) ->
        case EventResolver.recipients(module, context, channel) do
          # Module returned recipients - use them
          recipients when is_list(recipients) and recipients != [] ->
            recipients

          # Module returned empty list - fall back to audience-based resolution
          # This handles both explicit empty returns and default [] from call_if_exported
          _ ->
            AshDispatch.Event.Helpers.resolve_recipients_for_audience(
              context,
              channel,
              event_config
            )
        end

      # Pure inline DSL without module - use helpers with app-level config
      true ->
        AshDispatch.Event.Helpers.resolve_recipients_for_audience(context, channel, event_config)
    end
  end

  # Extract the primary resource from context for recipient resolution
  defp extract_primary_resource(context) do
    # Priority order:
    # 1. Use resource_key if specified
    # 2. Look for common resource keys in data
    # 3. Return first struct found in data
    cond do
      context.resource_key && Map.has_key?(context.data, context.resource_key) ->
        Map.get(context.data, context.resource_key)

      true ->
        # Try common resource keys, then fall back to first struct
        common_keys = [:project, :lead, :order, :meeting, :business_plan, :offer, :phase]

        Enum.find_value(common_keys, fn key ->
          case Map.get(context.data, key) do
            value when is_struct(value) -> value
            _ -> nil
          end
        end) ||
          context.data
          |> Map.values()
          |> Enum.find(&is_struct/1)
    end
  end

  defp create_receipt(context, channel, event_config, recipient) do
    case build_receipt(context, channel, event_config, recipient) do
      # `:skip` is the soft-fail return when `channel.optional: true` and
      # the identifier can't be extracted — propagate up so the caller
      # skips this channel without crashing the whole dispatch.
      {:skip, _attrs} ->
        {:ok, :skipped_optional}

      # This recipient could not be reached. An error for THIS row, not for
      # the channel — `do_dispatch_channel/3` already counts "at least one
      # succeeded", so the remaining recipients still go through.
      {:unreachable, _attrs} ->
        {:error, :recipient_unreachable}

      {:ok, attrs} ->
        # Always link email receipts to in-app notifications for the same user/event
        # This enables skip_if_read policy and provides useful linking for analytics
        notification_id =
          if channel.transport == :email and attrs.user_id do
            find_in_app_notification_id(context.event_id, attrs.user_id, context.tenant)
          else
            nil
          end

        # Create DeliveryReceipt
        # Use authorize?: false and skip_unknown_inputs to work within transaction context
        # `actor_id` arrived in 0.9.0 and `tenant` in 0.10.0 (`tenant_column:
        # true`): a receipt resource of its own that has neither attribute
        # still creates, without them.
        resource = Config.delivery_receipt_resource()

        resource
        |> Ash.Changeset.for_create(:create, Map.put(attrs, :notification_id, notification_id),
          skip_unknown_inputs: [:notification_id, :actor_id, :tenant]
        )
        |> Tenancy.set(context.tenant)
        |> Ash.create(authorize?: false)
        |> case do
          # The receipt remembers which schema it was written to, so every
          # transition that follows lands in the same one without being told.
          {:ok, receipt} -> {:ok, Tenancy.remember(receipt, context.tenant)}
          other -> other
        end
    end
  end

  @doc false
  # Everything a receipt is created from — the rendered content included —
  # without creating it. This is the seam `AshDispatch.Preview` renders
  # through: the receipt's subject, bodies and content come out of exactly
  # this function on both paths, so a preview cannot say one thing while the
  # send says another.
  #
  # Returns `{:ok, attrs}`, or `{:skip, attrs}` / `{:unreachable, attrs}` when
  # no recipient identifier could be extracted (`attrs.recipient` is then
  # `nil`). The content is rendered either way — a preview of an unreachable
  # recipient is still worth reading.
  #
  # The in-app `notification_id` link is NOT part of it: that is a database
  # read about what was already delivered, not part of the letter.
  @spec build_receipt(Context.t(), AshDispatch.Channel.t(), map(), term()) ::
          {:ok | :skip | :unreachable, map()}
  def build_receipt(context, channel, event_config, recipient) do
    # Build full content for the receipt. Recipient is threaded in so
    # per-recipient locale resolution (recipient.locale) can flip the
    # rendered subject/body/text per recipient — multi-recipient channels
    # no longer share a single pre-rendered content blob when locales
    # differ.
    content = build_receipt_content(context, channel, event_config, recipient)

    # Extract recipient identifier and name using configured fields.
    {status, recipient_identifier} =
      case extract_recipient_identifier(recipient, channel, event_config) do
        :skip -> {:skip, nil}
        :unreachable -> {:unreachable, nil}
        identifier -> {:ok, identifier}
      end

    # Only for a reachable recipient, as before — a name lookup on a recipient
    # without an address only adds warnings to the log.
    recipient_name =
      if status == :ok, do: extract_recipient_name(recipient, channel, event_config)

    # Extract source resource info for linking (e.g., link receipt to order)
    {source_type, source_id} = extract_source_info(context, event_config)

    # Resolve locale for traceability (which template was rendered).
    # Per-recipient locale (recipient.locale) is considered so the receipt
    # records the actual locale that was used to render the recipient's
    # content blob.
    locale = resolve_channel_locale(channel, context, recipient)

    # Build receipt attributes
    attrs = %{
      event_id: context.event_id,
      transport: channel.transport,
      audience: channel.audience,
      recipient: recipient_identifier,
      user_id: get_user_id(recipient, channel, event_config),
      actor_id: extract_user_id_from_recipient(context.actor || context.user),
      source_type: source_type,
      source_id: source_id,
      locale: locale
      # Note: scheduled_for removed - Oban handles scheduling via schedule_in parameter
    }

    # For a receipt resource built with `tenant_column: true`: which tenant
    # this receipt was for, in one table. Dropped by `skip_unknown_inputs` for
    # a resource without the column, which includes every per-tenant receipt —
    # there the schema already says it.
    #
    # `maybe_put/3`, not a key with a nil value: `skip_unknown_inputs` drops an
    # input the action does not accept and does NOT drop one it does, and Ash
    # applies an attribute's default only when the input is ABSENT. A host with
    # a receipt resource of its own that already has a `tenant` attribute its
    # `:create` accepts — explicitly supported, and the reason
    # `skip_unknown_inputs` is here at all — therefore had the library's
    # explicit `nil` defeat its own default on every dispatch without a
    # tenant. On a host that opted into nothing.
    attrs = maybe_put(attrs, :tenant, Context.tenant_key(context.tenant))

    # Add recipient name to content if available
    content =
      if recipient_name do
        Map.put(content, :recipient_name, recipient_name)
      else
        content
      end

    # An in-app notification files itself under the event's category and
    # tenant. Kept in the content, so a retry from the receipt has them too.
    content =
      if channel.transport == :in_app do
        content
        |> maybe_put(:category, notification_category(event_config))
        |> maybe_put(:tenant, Context.tenant_key(context.tenant))
      else
        content
      end

    # Add transport-specific content fields
    attrs =
      case channel.transport do
        :email ->
          Map.merge(attrs, %{
            subject: content[:subject],
            body_html: content[:html_body],
            body_text: content[:text_body],
            content: content
          })

        _ ->
          Map.put(attrs, :content, content)
      end

    apply_override(status, attrs, override(context))
  end

  # A recipient override readdresses the receipt AFTER the letter was rendered
  # for the real recipient, and drops the user link: the real user's
  # preferences and notifications are not this receipt's business. The audit
  # trail goes into the content, which every receipt resource already stores.
  defp apply_override(status, attrs, nil), do: {status, attrs}

  defp apply_override(status, attrs, override) do
    audit = %{
      recipient_email: override.recipient_email,
      original_recipient: attrs.recipient,
      skip_preferences: override.skip_preferences,
      actor_id: override.actor_id
    }

    attrs = Map.update!(attrs, :content, &Map.put(&1, :manual_override, audit))

    case override.recipient_email do
      nil ->
        {status, attrs}

      email ->
        {:ok, %{attrs | recipient: email, user_id: nil}}
    end
  end

  # Extract recipient identifier using RecipientExtractor with cascading config.
  # When the channel is marked `optional: true` and the identifier can't be
  # extracted (e.g. SMS channel where the user has no phone_number), we
  # log + return `:skip` instead of crashing the whole dispatch — the
  # caller skips the receipt creation for this channel only.
  #
  # A `:slack_channel` is addressed by the channel's own `channel_id`, not by
  # anything on a recipient.
  defp extract_recipient_identifier(_recipient, %{transport: :slack_channel} = channel, _config) do
    case SlackChannel.channel_id(channel) do
      nil ->
        if Map.get(channel, :optional, false), do: :skip, else: SlackChannel.missing_recipient()

      id ->
        id
    end
  end

  defp extract_recipient_identifier(recipient, channel, event_config) do
    RecipientExtractor.extract_identifier(
      recipient,
      channel.transport,
      channel.audience,
      event_config[:recipient]
    )
  rescue
    error ->
      cond do
        Map.get(channel, :optional, false) ->
          Logger.info(
            "Skipping optional channel — recipient has no #{channel.transport} identifier " <>
              "(transport=#{channel.transport} audience=#{channel.audience})"
          )

          :skip

        # A Slack DM recipient without a Slack user id is the normal case — not
        # everybody has linked an account — and the receipt is where a host
        # sees it: `AshDispatch.Transports.SlackDM` skips it with
        # "recipient has no Slack user id" instead of the recipient vanishing.
        channel.transport == :slack_dm ->
          Logger.info(
            "Slack DM recipient has no Slack user id (or recipient_fields names no " <>
              ":slack_dm identifier); the receipt will be skipped (audience=#{channel.audience})"
          )

          AshDispatch.Transports.SlackDM.missing_recipient()

        true ->
          unreachable_recipient(recipient, channel, error)
      end
  end

  defp unreachable_recipient(recipient, channel, error) do
    Logger.error("""
    Failed to extract recipient identifier — SKIPPING THIS RECIPIENT
    Transport: #{channel.transport}
    Audience: #{channel.audience}
    Recipient: #{AshDispatch.Log.recipient(recipient)}
    Error: #{inspect(error)}
    """)

    # `:unreachable` and NOT `reraise`. The raise escaped `Enum.map/2` in
    # `do_dispatch_channel/3` and took the WHOLE CHANNEL down — every other
    # recipient included — even though that function already tolerates
    # partial failure and returns success when at least one dispatch
    # worked. One unreachable recipient must cost exactly one recipient.
    #
    # Seen at a consumer on 2026-09-02: an audience resolved to the buyer plus
    # their company, the company was a login-less grouping row with no
    # email, and the customer's order confirmation was never created. The
    # buyer had a perfectly good address; they lost their letter to
    # somebody else's missing one.
    #
    # The error is still logged, and loudly — the change is who pays for
    # it.
    #
    # A distinct atom from the `optional: true` case above: that one is a
    # deliberate skip and counts as success, this one is a failure that
    # happens to be survivable. Collapsing them would report a channel as
    # delivered when nobody could be reached.
    :unreachable
  end

  # Extract recipient name using RecipientExtractor (returns nil if not configured)
  defp extract_recipient_name(_recipient, %{transport: :slack_channel}, _event_config), do: nil

  defp extract_recipient_name(recipient, channel, event_config) do
    RecipientExtractor.extract_name(
      recipient,
      channel.transport,
      channel.audience,
      event_config[:recipient]
    )
  rescue
    error ->
      Logger.warning("""
      Failed to extract recipient name (continuing with nil)
      Transport: #{channel.transport}
      Audience: #{channel.audience}
      Recipient: #{AshDispatch.Log.recipient(recipient)}
      Error: #{inspect(error)}
      """)

      nil
  end

  # Adds the recipient to the context's variables so both
  # `prepare_template_assigns/2` and the template can see who this copy is
  # for. Never overwrites an existing `:recipient` — an event that resolves a
  # richer shape of its own keeps it.
  defp put_recipient(%{variables: variables} = context, recipient)
       when is_map(variables) do
    %{context | variables: Map.put_new(variables, :recipient, recipient)}
  end

  defp put_recipient(context, _recipient), do: context

  # The recipient's user id: `recipient_fields` `id:` when configured (a map
  # recipient that carries its user under another key), else `:id`.
  defp get_user_id(recipient, channel, event_config) do
    RecipientExtractor.extract_user_id(
      recipient,
      channel.transport,
      channel.audience,
      event_config[:recipient]
    )
  end

  # Filter out the actor (user who triggered the event) from recipients.
  # Only applies when channel.exclude_actor is true. The actor is
  # `context.user` — the action's actor for an action-triggered event — and,
  # with `exclude_actor_on_manual_dispatch` on, also `context.actor`, the
  # `:actor` of a manual dispatch.
  defp filter_out_actor(recipients, context, %{exclude_actor: true} = channel, event_config) do
    case excluded_actor_ids(context) do
      [] ->
        recipients

      actor_ids ->
        Enum.reject(recipients, fn recipient ->
          get_user_id(recipient, channel, event_config) in actor_ids
        end)
    end
  end

  defp filter_out_actor(recipients, _context, _channel, _event_config), do: recipients

  defp excluded_actor_ids(context) do
    user_id = extract_user_id_from_recipient(context.user)

    actor_id =
      if Config.exclude_actor_on_manual_dispatch?(),
        do: extract_user_id_from_recipient(Map.get(context, :actor))

    Enum.uniq(Enum.reject([user_id, actor_id], &is_nil/1))
  end

  # Extract source resource info (type and ID) for linking receipts to source resources
  # Returns {source_type, source_id} tuple where values may be nil
  defp extract_source_info(context, event_config) do
    # Resolve module with runtime fallback (handles compilation order issues)
    module = resolve_event_module(event_config, context)

    cond do
      # Module-based events: use resource() callback to get the source type
      not is_nil(module) and not is_nil(EventResolver.resource(module)) ->
        resource_module = EventResolver.resource(module)
        resource_key = get_resource_key(module, context)

        case Map.get(context.data, resource_key) do
          %{id: id} = _record when not is_nil(id) ->
            {to_string(resource_module), id}

          _ ->
            {to_string(resource_module), nil}
        end

      # Inline DSL events: use resource_module from event_config if present
      not is_nil(event_config[:resource_module]) ->
        resource_module = event_config[:resource_module]
        resource_key = context.resource_key

        case Map.get(context.data, resource_key) do
          %{id: id} = _record when not is_nil(id) ->
            {to_string(resource_module), id}

          _ ->
            {to_string(resource_module), nil}
        end

      # No source info available
      true ->
        {nil, nil}
    end
  end

  # Get resource key from module callback or context
  defp get_resource_key(module, context) do
    # Use EventResolver for safe callback execution
    EventResolver.data_key(module) || context.resource_key
  end

  # Find the in-app notification ID for skip_if_read policy. In the dispatch's
  # own tenant: the in-app receipt it is looking for is in the same schema as
  # the email receipt being created, and a read of another tenant's would be a
  # link to a notification this recipient cannot see.
  defp find_in_app_notification_id(event_id, user_id, tenant) do
    require Ash.Query

    resource = Config.delivery_receipt_resource()

    case resource
         |> Ash.Query.filter(
           event_id == ^event_id and user_id == ^user_id and transport == :in_app
         )
         |> Ash.Query.select([:notification_id])
         |> Ash.Query.limit(1)
         |> Ash.read([authorize?: false] ++ Tenancy.opts(resource, tenant)) do
      {:ok, [receipt | _]} -> receipt.notification_id
      _ -> nil
    end
  end

  defp build_receipt_content(context, channel, event_config, recipient) do
    # Set per-recipient Gettext locale BEFORE rendering callbacks so any
    # `dgettext` invocations inside `prepare_template_assigns`,
    # `notification_title/message`, content-string interpolation, and
    # `EEx.eval_string` template rendering pick up the right locale.
    # This is the same backend referenced via the `:gettext_backend`
    # config — set to a no-op when not configured.
    #
    # `Gettext.put_locale/2` is process-local, so we wrap the body in
    # `try/after` to restore whatever locale was in effect when this
    # receipt started building. Without that, a worker that dispatches
    # to user A (locale="en") and then runs unrelated `t()` calls in
    # the same process would observe the leaked "en" locale until the
    # next explicit `put_locale`. See PR with regression test.
    prev_locale = current_locale()
    apply_recipient_locale(channel, context, recipient)

    try do
      do_build_receipt_content(context, channel, event_config, recipient)
    after
      restore_locale(prev_locale)
    end
  end

  defp do_build_receipt_content(context, channel, event_config, recipient) do
    # THE RECIPIENT BELONGS IN THE CONTEXT.
    #
    # This function runs once PER RECIPIENT and has always had it in scope,
    # but nothing downstream could see it: `prepare_template_assigns/2`
    # receives `(context, channel)`, and the template assigns were built from
    # that return value plus `Context.template_assigns/1`. A greeting by name
    # was therefore impossible without reaching outside the render path.
    #
    # It goes into `context.variables`, which is the one place that reaches
    # BOTH consumers — `Context.template_assigns/1` merges variables into the
    # assigns a template sees, and the callback can read
    # `context.variables[:recipient]` to PRECOMPUTE anything per-recipient.
    #
    # That second half is the point. Putting it only in the final assigns
    # would have forced consumers to branch inside templates, which is exactly
    # what a precomputed-assigns convention exists to prevent.
    #
    # Purely additive: a context key nothing reads changes no output, so an
    # event that never mentions the recipient renders byte-for-byte as before.
    context = put_recipient(context, recipient)

    # Resolve module with runtime fallback (handles compilation order issues)
    module = resolve_event_module(event_config, context)

    base_content =
      case module do
        nil ->
          # Pure inline DSL - use inline content only
          build_inline_content(context, channel, event_config, recipient)

        module ->
          # Hybrid mode: module + inline DSL
          # Step 1: Enhance context with module's prepare_template_assigns if available
          extra_assigns = safe_prepare_template_assigns(module, context, channel)

          enhanced_context =
            if map_size(extra_assigns) > 0 do
              # Add extra assigns to context variables
              Map.update(context, :variables, extra_assigns, fn vars ->
                Map.merge(vars, extra_assigns)
              end)
            else
              context
            end

          # Step 2: Build module content (with enhanced context)
          module_content =
            build_module_content(enhanced_context, channel, module, event_config, recipient)

          # Step 3: Check if there's inline DSL content to merge
          if has_inline_content?(event_config, channel) do
            # Build inline content with enhanced context (so interpolation has access to module assigns)
            inline_content =
              build_inline_content(enhanced_context, channel, event_config, recipient)

            # Inline DSL takes precedence over module callbacks
            Map.merge(module_content, inline_content)
          else
            # No inline DSL, use module content only
            module_content
          end
      end

    base_content =
      put_transport_body(base_content, context, channel, event_config, module, recipient)

    # Add policy to content if present on channel
    if channel.policy do
      Map.put(base_content, :policy, to_string(channel.policy))
    else
      base_content
    end
  end

  # The body from a transport's own template file (`sms.text.eex`,
  # `slack.text.eex`, …), for a transport that is not email.
  #
  # ONE place, after the module and inline content have been merged, because
  # the rule is about the merged answer: **a template fills a body the host
  # never wrote, and never overrides one it did.** So an inline
  # `content: [message: ...]`, a DSL `notification_message:`, or a module that
  # overrides `notification_message/2` all win over a file — and the
  # placeholder `use AshDispatch.Event` answers when nothing was declared
  # ("You have a new notification") loses to one.
  #
  # The alternative, a file beating a callback, was what 0.10.0 first did. It
  # meant a host that upgraded and changed nothing could get a different SMS,
  # which is not a thing a patch may do.
  defp put_transport_body(content, context, channel, event_config, module, recipient) do
    # `:message` OR `:notification_message`: Slack and Discord carry the body
    # under both (see their branches above), and either one being declared
    # means the host said what the body is.
    declared? =
      EventResolver.declared?(module, :notification_message, Map.get(content, :message)) or
        EventResolver.declared?(
          module,
          :notification_message,
          Map.get(content, :notification_message)
        )

    if declared? do
      content
    else
      case render_transport_body(context, channel, event_config, module, recipient) do
        nil ->
          content

        body ->
          # BOTH keys, for the same reason the branches above write both: the
          # transports read `:notification_message` for the one required text
          # field of their payload, and `AshDispatch.Preview` renders a
          # non-email channel's body from `:message`. A template that landed
          # under one of them only would have rendered in the preview and
          # arrived empty, or the other way round — which is the bug this
          # release already had to fix once for a declared body.
          content
          |> Map.put(:message, body)
          |> Map.put(:notification_message, body)
      end
    end
  end

  # Read the current process-level Gettext locale so `build_receipt_content/4`
  # can restore it after rendering. Returns nil when no backend is configured
  # or when `Gettext` isn't loaded.
  defp current_locale do
    case Config.gettext_backend() do
      nil ->
        nil

      backend ->
        if Code.ensure_loaded?(Gettext) do
          try do
            apply(Gettext, :get_locale, [backend])
          rescue
            _ -> nil
          end
        else
          nil
        end
    end
  end

  # Restore a previously-captured Gettext locale. Used in the `after`
  # block of `build_receipt_content/4` so per-recipient locale changes
  # don't leak to subsequent code paths in the same process.
  defp restore_locale(nil), do: :ok

  defp restore_locale(locale) when is_binary(locale) do
    case Config.gettext_backend() do
      nil ->
        :ok

      backend ->
        if Code.ensure_loaded?(Gettext) do
          try do
            apply(Gettext, :put_locale, [backend, locale])
            :ok
          rescue
            _ -> :ok
          end
        else
          :ok
        end
    end
  end

  # Set Gettext locale to the resolved per-channel-per-recipient locale.
  # No-op when no backend is configured or when the resolved locale is nil.
  defp apply_recipient_locale(channel, context, recipient) do
    case Config.gettext_backend() do
      nil ->
        :ok

      backend ->
        case resolve_channel_locale(channel, context, recipient) do
          locale when is_binary(locale) and locale != "" ->
            try do
              apply(Gettext, :put_locale, [backend, locale])
              :ok
            rescue
              _ -> :ok
            end

          _ ->
            :ok
        end
    end
  end

  # Check if there's inline DSL content configuration
  defp has_inline_content?(event_config, channel) do
    # Check if channel or event has content/metadata defined
    (channel.content && map_size(channel.content) > 0) ||
      (channel.metadata && map_size(channel.metadata) > 0) ||
      (event_config[:content] && length(event_config[:content]) > 0) ||
      (event_config[:metadata] && length(event_config[:metadata]) > 0)
  end

  defp build_inline_content(context, channel, event_config, recipient) do
    # Prefer channel-level content/metadata, fall back to event-level
    # This allows both patterns:
    # 1. Transport-specific: channels: [[transport: :email, content: [subject: "..."]]]
    # 2. Shared: content: [subject: "..."], channels: [[transport: :email]]
    channel_content = channel.content || %{}
    channel_metadata = channel.metadata || %{}
    event_content = (event_config[:content] || %{}) |> Enum.into(%{})
    event_metadata = (event_config[:metadata] || %{}) |> Enum.into(%{})

    # Merge with channel-level taking precedence
    content_config = Map.merge(event_content, channel_content)
    metadata_config = Map.merge(event_metadata, channel_metadata)

    base_content = %{
      transport: channel.transport,
      audience: channel.audience
    }

    # Add transport-specific content with variable interpolation
    transport_content =
      case channel.transport do
        :email ->
          # Try to render templates (convention-based or explicit path).
          # Recipient threaded through so locale resolution can pick
          # recipient.locale when present.
          {html_body, text_body} =
            render_inline_email_templates(context, channel, event_config, recipient)

          # Build content - only include fields with actual values (to not overwrite module callbacks in hybrid mode)
          %{}
          |> maybe_put(:from, content_config[:from_email])
          |> maybe_put(:subject, interpolate(content_config[:subject], context))
          |> maybe_put(:html_body, html_body)
          |> maybe_put(:text_body, text_body)

        :in_app ->
          # Build base content with required fields
          base = %{
            notification_type: metadata_config[:notification_type] || :info
          }

          # Add optional fields only if they have values (to not overwrite module callbacks in hybrid mode)
          base
          |> maybe_put(
            :title,
            interpolate(content_config[:title] || content_config[:notification_title], context)
          )
          |> maybe_put(
            :message,
            interpolate(
              content_config[:message] || content_config[:notification_message],
              context
            )
          )
          |> maybe_put(:action_url, interpolate(content_config[:action_url], context))
          |> maybe_put(:action_label, interpolate(content_config[:action_label], context))

        :discord ->
          # `maybe_put` rather than a literal key: `interpolate(nil, _)`
          # returns `nil`, and a `%{message: nil}` would overwrite the module
          # callback's text with nothing in hybrid mode. See `:webhook` below.
          #
          # BOTH keys carry the body, and the reason is the transport:
          # `AshDispatch.Transports.Discord` builds its `"content"` — the one
          # required field of a Discord webhook payload — from
          # `get_content(content, :notification_message)`, which is also the
          # "Expected content structure" its moduledoc documents. A branch that
          # wrote only `:message` therefore sent a payload whose text was
          # `nil`: the declared body reached the receipt and never reached
          # Discord. `:message` stays because the receipt is read by more than
          # the transport — `AshDispatch.Preview` renders a non-email channel's
          # body from it.
          #
          # `AshDispatch.Workers.ScrubSensitiveContent` subtracts both names,
          # and has to: a `sensitive_content: true` event with a Slack or
          # Discord channel would otherwise keep its text past the retention
          # window under whichever key the scrub did not know.
          text =
            interpolate(
              content_config[:message] || content_config[:notification_message],
              context
            )

          %{}
          |> maybe_put(:message, text)
          |> maybe_put(:notification_message, text)
          # The mention options too: an inline event's `content:` is where a
          # host declares them, and copying only the body and the URL meant
          # `discord_suppress_mentions` and `discord_allowed_mentions` were
          # accepted in the DSL and silently dropped on the way to the
          # payload. `maybe_put`, so a channel that declares neither carries
          # neither — which is what rc.5 sent.
          |> maybe_put(:discord_suppress_mentions, content_config[:discord_suppress_mentions])
          |> maybe_put(:discord_allowed_mentions, content_config[:discord_allowed_mentions])
          |> Map.put(:webhook_url, channel.webhook_url)

        :slack ->
          # `maybe_put` rather than a literal key: `interpolate(nil, _)`
          # returns `nil`, and a `%{message: nil}` would overwrite the module
          # callback's text with nothing in hybrid mode. See `:webhook` below.
          #
          # Both keys, for the reason spelled out under `:discord` above:
          # `AshDispatch.Transports.Slack` reads
          # `get_content(content, :notification_message)` for the payload's
          # `"text"`, and `:message` alone left that `nil`.
          text =
            interpolate(
              content_config[:message] || content_config[:notification_message],
              context
            )

          %{}
          |> maybe_put(:message, text)
          |> maybe_put(:notification_message, text)
          |> Map.put(:webhook_url, channel.webhook_url)

        transport when transport in [:slack_dm, :slack_channel] ->
          # The same body keys as `:slack` above, and no webhook URL: a DM is
          # addressed by the recipient's Slack user id, a channel post by the
          # channel's id, and both with a bot token the worker reads from the
          # environment. `slack_blocks` with every string in
          # them interpolated, so a `{{variable}}` in a block is filled in the
          # same way as in the text.
          text =
            interpolate(
              content_config[:message] || content_config[:notification_message],
              context
            )

          %{}
          |> maybe_put(:message, text)
          |> maybe_put(:notification_message, text)
          |> maybe_put(:slack_blocks, interpolate_blocks(content_config[:slack_blocks], context))
          |> put_slack_channel_content(transport, content_config, context)

        :sms ->
          # See `:discord` above for why `maybe_put`.
          %{}
          |> maybe_put(
            :message,
            interpolate(
              content_config[:message] || content_config[:notification_message],
              context
            )
          )

        :webhook ->
          # The body is read HERE too, exactly as in every other transport.
          #
          # This branch was the only one that did not, and the consequence was
          # silent: an event with a module falls back on the module's
          # `notification_message/2`, whose generated default is "You have a
          # new notification". The merge order in `build_content/5` lets the
          # module's value stand for every key inline content does NOT set — so
          # a declared `content: [message: ...]` on a `transport: :webhook`
          # channel was decoration, and the recipient got the placeholder: the
          # right shape with the wrong content.
          #
          # Measured at a consumer before the fix: 41 of 41 delivered webhook
          # receipts carried the placeholder, across nine declared channels.
          # None of the written text had ever arrived.
          #
          # `maybe_put` rather than `Map.put`: when the DSL omits the body, the
          # module's callback should keep winning (hybrid mode). Compare
          # `:discord` and `:slack` above, which write `message:`
          # unconditionally and can therefore overwrite a module value with
          # `nil`.
          #
          # `action_url`/`action_label` are read for the same reason, and the
          # same measurement showed the need: a recipient reported channel
          # entries as "dead notifications" — the team learned something had
          # happened but had no way to get there. `:in_app` above has always
          # carried them; `:webhook` was the only transport where a declared
          # `action_url:` was silently dropped, so a sender who wrote one had
          # no way to notice except by reading what arrived.
          #
          # `:discord`, `:slack` and `:sms` DELIBERATELY do not get them: their
          # payloads have no button shape of their own, and a url without a
          # surface that renders it is a key that only looks like it does
          # something.
          %{}
          |> maybe_put(
            :title,
            interpolate(content_config[:title] || content_config[:notification_title], context)
          )
          |> maybe_put(
            :message,
            interpolate(
              content_config[:message] || content_config[:notification_message],
              context
            )
          )
          |> maybe_put(:action_url, interpolate(content_config[:action_url], context))
          |> maybe_put(:action_label, interpolate(content_config[:action_label], context))
          |> Map.put(:payload, content_config[:webhook_payload] || %{})
          |> Map.put(:webhook_url, channel.webhook_url)

        :push ->
          # Title, body and destination. Keep it small: push services cut
          # encrypted payloads off around 4 KB, and everything else can be
          # fetched once the user has tapped.
          %{}
          |> maybe_put(
            :title,
            interpolate(content_config[:title] || content_config[:notification_title], context)
          )
          |> maybe_put(
            :message,
            interpolate(
              content_config[:message] || content_config[:notification_message],
              context
            )
          )
          |> maybe_put(:action_url, interpolate(content_config[:action_url], context))

        # Catch-all. Without it the WHOLE dispatch crashes with a
        # CaseClauseError as soon as a transport is registered without a branch
        # here — which is exactly what the `AshDispatch.Transport` behaviour
        # promises you are spared ("one new file plus one line in the
        # registry"). A transport with no inline content gets empty content and
        # still delivers; its backend typically reads receipt.content or the
        # context itself.
        _ ->
          %{}
      end

    Map.merge(base_content, transport_content)
  end

  # Transports with no body of their own: `:broadcast` reaches a PubSub topic
  # and `:oban` a queue, neither of which renders anything for a person.
  @bodyless_transports [:broadcast, :oban]

  # The body for a transport that is not email, from a template file where the
  # host wrote one (`sms.text.eex`, `slack.text.eex`, …).
  #
  # The resolver has always built its candidates as `#{transport}.#{extension}`
  # and could therefore always have found these; the dispatcher only ever
  # called it with `transport: :email`, so a host with an `sms.text.eex` had a
  # file that rendered nothing and no way to tell. Several did.
  #
  # `nil` when no template exists, which is every installation that has not
  # written one — and `nil` through `maybe_put/3` leaves whatever the content
  # callbacks said, so nothing moves for them.
  #
  # TWO things keep that promise true, and both were wrong in 0.10.0's first
  # attempt:
  #
  #   * `fallback?: false`. The candidate list normally ends with
  #     `default.<ext>`, the documented "ultimate fallback" that until now only
  #     EMAIL could reach. A host's `default.text.eex` is its generic LETTER:
  #     read as an SMS it is several paid segments, and as an in-app
  #     notification it is an email in a bell menu. Only a name that says the
  #     transport — `sms.text.eex` — is a body somebody wrote for it.
  #   * lazy assigns. `prepare_template_assigns/2` is host code, and it must
  #     not run on every dispatch of every non-email channel just to discover
  #     there is no template. The function below is called by the resolver only
  #     after a template has been found.
  defp render_transport_body(
         _context,
         %{transport: transport},
         _event_config,
         _module,
         _recipient
       )
       when transport in [:email | @bodyless_transports] do
    nil
  end

  defp render_transport_body(context, channel, event_config, module, recipient) do
    locale = resolve_channel_locale(channel, context, recipient)
    layout = resolve_channel_layout(channel, context)
    variant = channel.variant || variant_for(module, context, channel)

    assigns = fn ->
      case module do
        nil ->
          Context.template_assigns(context)

        module ->
          module
          |> safe_prepare_template_assigns(context, channel)
          |> Map.merge(Context.template_assigns(context))
      end
    end

    located =
      case module do
        nil ->
          otp_app = get_otp_app(context)

          [
            template_path: event_config[:template_path],
            event_id: context.event_id,
            otp_app: otp_app,
            domain: event_config[:domain],
            resource_name: event_config[:resource_name]
          ]

        module ->
          otp_app = derive_otp_app_from_event_id(context.event_id)

          [
            event_module: module,
            event_dir: derive_event_dir_from_module(module, otp_app),
            otp_app: otp_app
          ]
      end

    case AshDispatch.TemplateResolver.render(
           located ++
             [
               format: :text,
               transport: channel.transport,
               variant: variant,
               locale: locale,
               layout: layout,
               fallback?: false,
               assigns: assigns
             ]
         ) do
      {:ok, rendered} ->
        # The trailing newline every text file ends with. For an email body it
        # is invisible and the receipt's `:string` casting trims it anyway; an
        # SMS pays for characters, and a Slack or Discord message renders a
        # blank line. Only the trailing whitespace: a template that formats
        # with leading indentation meant it.
        String.trim_trailing(rendered)

      {:error, :template_not_found} ->
        nil

      # strict_templates: a refused template is not "no body".
      {:error, %AshDispatch.TemplateError{} = error} ->
        raise error

      {:error, error} ->
        Logger.warning(
          "Failed to render #{channel.transport} template for #{context.event_id}: #{inspect(error)}"
        )

        nil
    end
  end

  defp variant_for(nil, _context, _channel), do: nil

  defp variant_for(module, context, channel),
    do: EventResolver.template_variant(module, context, channel)

  # Render email templates for inline DSL events
  defp render_inline_email_templates(context, channel, event_config, recipient) do
    # Get template configuration
    template_path = event_config[:template_path]
    event_id = context.event_id
    otp_app = get_otp_app(context)
    # Domain name for template path resolution
    domain = event_config[:domain]
    # Resource name for template path resolution
    resource_name = event_config[:resource_name]
    variant = channel.variant
    # Locale priority: channel.locale > channel.locale_from (dynamic) >
    # recipient.locale > context.locale
    locale = resolve_channel_locale(channel, context, recipient)
    # Which layout wraps the body: channel.layout, or channel.layout_from read
    # off the record. nil is the transport's default layout.
    layout = resolve_channel_layout(channel, context)

    # Prepare template assigns
    assigns = Context.template_assigns(context)

    # Try to render HTML template
    html =
      case AshDispatch.TemplateResolver.render(
             template_path: template_path,
             event_id: event_id,
             otp_app: otp_app,
             # Pass domain for correct path derivation
             domain: domain,
             # Pass resource_name for collision prevention
             resource_name: resource_name,
             format: :html,
             transport: :email,
             variant: variant,
             locale: locale,
             layout: layout,
             assigns: assigns
           ) do
        {:ok, rendered} ->
          rendered

        {:error, :template_not_found} ->
          nil

        {:error, %AshDispatch.TemplateError{} = error} ->
          raise error

        {:error, error} ->
          Logger.warning("Failed to render HTML template for #{event_id}: #{inspect(error)}")
          nil
      end

    # Try to render text template
    text =
      case AshDispatch.TemplateResolver.render(
             template_path: template_path,
             event_id: event_id,
             otp_app: otp_app,
             # Pass domain for correct path derivation
             domain: domain,
             # Pass resource_name for collision prevention
             resource_name: resource_name,
             format: :text,
             transport: :email,
             variant: variant,
             locale: locale,
             layout: layout,
             assigns: assigns
           ) do
        {:ok, rendered} ->
          rendered

        {:error, :template_not_found} ->
          nil

        {:error, %AshDispatch.TemplateError{} = error} ->
          raise error

        {:error, error} ->
          Logger.warning("Failed to render text template for #{event_id}: #{inspect(error)}")
          nil
      end

    {html, text}
  end

  # Get OTP app name from context or fallback to default
  defp get_otp_app(context) do
    # Try to extract from resource_module if available (for module-based events)
    resource_module = Map.get(context, :resource_module)

    if resource_module do
      case Atom.to_string(resource_module) do
        "Elixir." <> rest ->
          rest
          |> String.split(".")
          |> List.first()
          |> String.downcase()
          |> String.to_atom()

        _ ->
          :ash_dispatch
      end
    else
      # For inline DSL events, derive from event_id
      # e.g. "requests.new_reseller_request" -> derive the app from the data key
      derive_otp_app_from_event_id(context.event_id)
    end
  end

  # Derive OTP app - use configured value (single source of truth)
  defp derive_otp_app_from_event_id(_event_id) do
    # Falls back to the library's own app rather than guessing a consumer's:
    # an unset `:otp_app` should fail to find templates, not look for them
    # under some other application's name.
    Config.otp_app() || :ash_dispatch
  end

  # Derive event directory from module name for file-based template loading
  # Uses Naming.module_directory for consistent path derivation
  # Example: MyApp.Accounts.Events.PasswordReset.Event -> lib/my_app/accounts/events/password_reset
  defp derive_event_dir_from_module(module, _otp_app) when is_atom(module) do
    # Use Naming for consistent path derivation
    relative_path = Naming.module_directory(module)

    # Convert to absolute path for file operations
    # In development/test: use source directory
    # In production: this won't be called (uses priv manifest instead)
    source_path = Path.join([File.cwd!(), relative_path])
    if File.exists?(source_path), do: source_path, else: nil
  rescue
    _ -> nil
  end

  # Interpolate variables in a string template
  defp interpolate(nil, _context), do: nil

  defp interpolate(template, context) when is_binary(template) do
    # Step 1: Translate via Gettext if backend configured
    translated = translate_content(template, context.locale)

    # Step 2: Variable interpolation ({{variable}} → value)
    assigns = Context.template_assigns(context)
    AshDispatch.VariableInterpolator.interpolate(translated, assigns, context.resource_key)
  end

  defp interpolate(value, _context), do: value

  # What only a channel post has: the thread it answers in and the reaction it
  # gets. A thread or reaction that renders to an empty string is the same as
  # none, so `"{{thread_ts}}"` with no value starts a new thread.
  defp put_slack_channel_content(content, :slack_channel, config, context) do
    content
    |> maybe_put(:slack_attachments, interpolate_blocks(config[:slack_attachments], context))
    |> maybe_put(:slack_thread_ts, blank_to_nil(interpolate(config[:slack_thread_ts], context)))
    |> maybe_put(:slack_reply_broadcast, config[:slack_reply_broadcast])
    |> maybe_put(:slack_reaction, blank_to_nil(interpolate(config[:slack_reaction], context)))
  end

  defp put_slack_channel_content(content, _transport, _config, _context), do: content

  defp blank_to_nil(value) when is_binary(value),
    do: if(String.trim(value) == "", do: nil, else: value)

  defp blank_to_nil(value), do: value

  # Block Kit blocks are nested lists and maps; only their string VALUES are
  # templates. Keys (`"type"`, `"text"`) and non-strings are left as they are.
  defp interpolate_blocks(blocks, context) when is_list(blocks),
    do: Enum.map(blocks, &interpolate_blocks(&1, context))

  defp interpolate_blocks(%{} = map, context) when not is_struct(map),
    do: Map.new(map, fn {key, value} -> {key, interpolate_blocks(value, context)} end)

  defp interpolate_blocks(value, context) when is_binary(value), do: interpolate(value, context)
  defp interpolate_blocks(value, _context), do: value

  # Translate content string via Gettext if a backend is configured.
  # The content string is the msgid, looked up in the configured domain
  # (`AshDispatch.Config.gettext_domain/0`, default `"notifications"`).
  # Gettext calls are dynamic to avoid requiring gettext as a dependency.
  #
  # **Locale handling:** if `locale` is non-nil we set it explicitly;
  # otherwise we trust the process-level locale that
  # `apply_recipient_locale/3` already put in place (per-recipient
  # resolution from 0.4.5). Previously this unconditionally reset the
  # locale to `"en"` for nil input, which silently undid recipient-locale
  # resolution for DSL-content lookups.
  defp translate_content(string, locale) do
    case AshDispatch.Config.gettext_backend() do
      nil ->
        string

      backend ->
        if Code.ensure_loaded?(Gettext) do
          if is_binary(locale) and locale != "" do
            apply(Gettext, :put_locale, [backend, locale])
          end

          apply(Gettext, :dgettext, [backend, AshDispatch.Config.gettext_domain(), string])
        else
          string
        end
    end
  end

  # Helper to conditionally add a key-value pair to a map only if value is not nil
  # This prevents overwriting module callback values with nil in hybrid mode
  defp notification_category(event_config) do
    case event_config[:metadata] do
      metadata when is_list(metadata) or is_map(metadata) ->
        case metadata[:category] do
          nil -> nil
          category -> to_string(category)
        end

      _ ->
        nil
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp build_module_content(context, channel, module, _event_config, recipient) do
    base_content = %{
      transport: channel.transport,
      audience: channel.audience
    }

    # Add transport-specific content from callback module
    transport_content =
      case channel.transport do
        :email ->
          # Get variant for template resolution
          # Prefer channel.variant (from inline DSL) over EventResolver callback
          variant = channel.variant || EventResolver.template_variant(module, context, channel)
          # Locale priority: channel.locale > channel.locale_from (dynamic) >
          # recipient.locale > context.locale
          locale = resolve_channel_locale(channel, context, recipient)
          layout = resolve_channel_layout(channel, context)

          # Prepare template assigns using EventResolver
          base_assigns = safe_prepare_template_assigns(module, context, channel)

          # Merge context data and variables into assigns (variables take precedence)
          assigns =
            base_assigns
            |> Map.merge(Context.template_assigns(context))

          # Get subject early and add to assigns so layout template can access it
          subject = module.subject(context, channel)
          assigns_with_subject = Map.put(assigns, :subject, subject)

          # Check if module has body_html/body_text callbacks (for test modules without templates)
          {html_body, text_body} =
            if EventResolver.has_body_callbacks?(module) do
              # Use callbacks directly (for test modules or simple modules)
              {EventResolver.body_html(module, context, channel),
               EventResolver.body_text(module, context, channel)}
            else
              # Try to render templates using TemplateResolver (uses compiled templates or event_dir)
              # For hybrid mode with inline DSL, templates may not be found - that's OK,
              # inline DSL rendering will handle it

              # Derive OTP app from event_id for template resolution
              otp_app = derive_otp_app_from_event_id(context.event_id)

              # Derive event directory from module name for file-based loading in development
              event_dir = derive_event_dir_from_module(module, otp_app)

              html =
                case AshDispatch.TemplateResolver.render(
                       event_module: module,
                       event_dir: event_dir,
                       otp_app: otp_app,
                       format: :html,
                       transport: :email,
                       variant: variant,
                       locale: locale,
                       layout: layout,
                       assigns: assigns_with_subject
                     ) do
                  {:ok, rendered} -> rendered
                  {:error, :template_not_found} -> nil
                  # strict_templates: a refused template is not "no HTML"
                  {:error, %AshDispatch.TemplateError{} = error} -> raise error
                  _ -> nil
                end

              text =
                case AshDispatch.TemplateResolver.render(
                       event_module: module,
                       event_dir: event_dir,
                       otp_app: otp_app,
                       format: :text,
                       transport: :email,
                       variant: variant,
                       locale: locale,
                       layout: layout,
                       assigns: assigns_with_subject
                     ) do
                  {:ok, rendered} -> rendered
                  {:error, :template_not_found} -> nil
                  # strict_templates: a refused template is not "no HTML"
                  {:error, %AshDispatch.TemplateError{} = error} -> raise error
                  _ -> nil
                end

              {html, text}
            end

          # Get from as tuple and convert to map for JSON encoding
          {from_name, from_email} = module.from(context, channel)

          %{
            subject: subject,
            from: %{"name" => from_name, "email" => from_email},
            # `nil` when the event has no reply path — the key is carried
            # anyway, so a receipt can be read afterwards without having to
            # tell "no reply address" apart from "the library predated the
            # field".
            reply_to: EventResolver.reply_to(module, context, channel),
            html_body: html_body,
            text_body: text_body
          }
          # Extra headers live in the content, like the reply address, so a
          # retry (which rebuilds its job from the receipt) keeps them. Only
          # written when there are any: a receipt of an event without
          # `headers/2` stays exactly what it was before 0.8.6.
          |> then(fn content ->
            case EventResolver.headers(module, context, channel) do
              headers when map_size(headers) > 0 -> Map.put(content, :headers, headers)
              _ -> content
            end
          end)

        :in_app ->
          %{
            title: module.notification_title(context, channel),
            message: module.notification_message(context, channel),
            action_url: module.action_url(context, channel),
            action_label: module.action_label(context, channel),
            notification_type: get_notification_type(module, context)
          }

        transport when transport in [:slack, :slack_dm, :slack_channel, :discord] ->
          # The other half of the same mismatch the inline branches carried.
          # These two transports read the body from `:notification_message` —
          # Slack's `"text"`, Discord's `"content"` — and both fell through to
          # the catch-all below, which writes `:message` only. So a module-based
          # Slack or Discord event posted a payload whose text was `nil`, and
          # `notification_message/2` returning the right string changed nothing
          # about what arrived.
          #
          # One branch for both: they differ in the name of the field, not in
          # where it comes from.
          #
          # Both keys, as in the inline branches, so the two paths cannot
          # disagree about which one holds the body when `Map.merge/2` puts
          # them together in hybrid mode.
          text = module.notification_message(context, channel)

          %{message: text, notification_message: text}

        :webhook ->
          # The same keys as `:in_app`, and for the same reason: the receiver
          # renders a CARD. Until 0.8.0 a module-based webhook event could only
          # contribute `message` — so it could set neither a heading nor a way
          # onward, however much it wanted to.
          #
          # Measured at a consumer: of six distinct channel entries in
          # production, ONE carried a heading and none carried a link. It read
          # as "nobody bothered", but the path did not exist.
          %{
            title: module.notification_title(context, channel),
            message: module.notification_message(context, channel),
            action_url: module.action_url(context, channel),
            action_label: module.action_label(context, channel)
          }

        _ ->
          # For other transports, use basic message.
          %{
            message: module.notification_message(context, channel)
          }
      end

    # `extra_content/2` — the module's own keys, for whatever the receiver can
    # render and the library knows nothing about.
    #
    # It sits BELOW the transport's own keys deliberately: a module returning
    # `%{message: ...}` here must not be able to silence
    # `notification_message/2`, and anyone wanting to change the body already
    # has a callback for it. The addition is for what is missing, never for
    # rewriting what is there.
    extra = EventResolver.extra_content(module, context, channel)

    base_content
    |> Map.merge(extra)
    |> Map.merge(transport_content)
  end

  defp get_notification_type(module, context) do
    # Use EventResolver for safe callback execution with default :info
    EventResolver.notification_type(module, context)
  end

  # F1 — transport dispatch routes through `AshDispatch.Transport.Registry`
  # (compile-time `atom => module` map). Adding a transport is one new
  # file + one entry in the registry's @transports list — no edit here.
  defp dispatch_to_transport(receipt, context, channel, event_config) do
    case AshDispatch.Transport.Registry.module_for(channel.transport) do
      {:ok, module} ->
        module.deliver(receipt, context, channel, event_config)

      :error ->
        Logger.warning("Unknown transport: #{channel.transport}, skipping delivery")

        AshDispatch.ReceiptStatus.skip(receipt, "Unknown transport: #{channel.transport}")
    end
  end

  # Helper to extract user from data map using Ash introspection
  # No hardcoded patterns - derives from Ash resource relationships
  defp extract_user_from_data(data) do
    user_module = Config.user_module()

    if is_nil(user_module) do
      # An app without a user resource is a valid configuration (custom
      # recipient resolvers handle non-user recipients) — this runs on every
      # dispatch, so warning-level would be permanent log spam there.
      Logger.debug("No :user_module configured in :ash_dispatch config")
      nil
    else
      # Strategy 1: Check if any value in data IS the user module struct
      # Strategy 2: Use Ash introspection to find user via relationships
      # Strategy 3: Accept bare map with :id under :user or :actor key
      # (manual pipeline events pass %{user: %{id: user_id}} without loading the full struct)
      Enum.find_value(data, fn {_key, value} ->
        if is_struct(value) && value.__struct__ == user_module do
          value
        end
      end) ||
        find_user_via_ash_relationships(data, user_module) ||
        extract_bare_user_map(data)
    end
  end

  defp extract_bare_user_map(data) do
    case data do
      %{user: %{id: _} = bare} when not is_struct(bare) -> bare
      %{actor: %{id: _} = bare} when not is_struct(bare) -> bare
      _ -> nil
    end
  end

  # Find user by introspecting Ash resource relationships
  # Works for ANY resource that has a relationship to User module
  defp find_user_via_ash_relationships(data, user_module) do
    Enum.find_value(data, fn {_key, resource} ->
      # Only process Ash resources
      if is_struct(resource) && Ash.Resource.Info.resource?(resource.__struct__) do
        # Get all relationships defined on this resource
        relationships = Ash.Resource.Info.relationships(resource.__struct__)

        # Find any relationship pointing to the configured User module
        user_relationship =
          Enum.find(relationships, fn rel ->
            rel.destination == user_module
          end)

        # Extract user from that relationship if found
        if user_relationship do
          Map.get(resource, user_relationship.name)
        end
      end
    end)
  end

  # Counter broadcasting integration
  defp broadcast_counters(context, channel, event_config) do
    counter_broadcaster = Config.counter_broadcaster()

    if counter_broadcaster && Code.ensure_loaded?(counter_broadcaster) &&
         function_exported?(counter_broadcaster, :broadcast, 3) do
      # Resolve module with runtime fallback (handles compilation order issues)
      module = resolve_event_module(event_config, context)

      # Hybrid mode: prefer inline DSL counters over module callback
      counters =
        cond do
          # Check if channel has counters defined in inline DSL
          is_list(channel.counters) and channel.counters != [] ->
            channel.counters

          # Fall back to event module callback using EventResolver
          not is_nil(module) ->
            EventResolver.counters(module, context, channel)

          # No counters defined
          true ->
            []
        end

      # Broadcast each counter via configured broadcaster
      Enum.each(counters, fn counter_name ->
        try do
          counter_broadcaster.broadcast(counter_name, context, channel)
        rescue
          error ->
            Logger.warning("""
            Failed to broadcast counter
            Counter: #{counter_name}
            Event: #{context.event_id}
            Error: #{inspect(error)}
            """)
        end
      end)
    end

    :ok
  end

  # Apply channel-level load to the primary resource in context
  defp apply_channel_load(context, %{load: []} = _channel), do: context
  defp apply_channel_load(context, %{load: nil} = _channel), do: context

  defp apply_channel_load(context, %{load: load} = _channel) when is_list(load) do
    # Get the primary resource from context.data using resource_key
    resource_key = context.resource_key

    case Map.get(context.data, resource_key) do
      nil ->
        # No primary resource to load, return context as-is
        context

      record when is_struct(record) ->
        # Load additional relationships on the record
        # Use Ash.Resource.Info.domain/1 to safely get the domain
        case Ash.Resource.Info.domain(record.__struct__) do
          nil ->
            Logger.warning("""
            Cannot load channel-level relationships #{inspect(load)}
            Resource #{inspect(record.__struct__)} has no domain configured
            Continuing with unloaded record...
            """)

            context

          domain ->
            # In the dispatch's tenant when the host's own record is per
            # tenant: a relationship loaded from the wrong schema is either
            # empty or somebody else's.
            load_opts =
              [domain: domain, authorize?: false] ++
                Tenancy.opts(record.__struct__, context.tenant)

            case Ash.load(record, load, load_opts) do
              {:ok, loaded_record} ->
                # Update context with loaded record
                updated_data = Map.put(context.data, resource_key, loaded_record)
                %{context | data: updated_data}

              {:error, error} ->
                Logger.warning("""
                Failed to load channel-level relationships #{inspect(load)}
                Error: #{inspect(error)}
                Continuing with unloaded record...
                """)

                context
            end
        end

      _other ->
        # Not a struct, can't load
        context
    end
  end

  defp apply_channel_load(context, _channel), do: context

  # The event's module: the one its config names, and otherwise the registry's
  # for this event id.
  #
  # The registry lookup stays the general answer, because most configs name no
  # module: the DSL transformer derives the module NAME at compile time, when
  # the event modules have not been compiled yet and `Code.ensure_loaded?`
  # says no, so it persists `module: nil` and the registry — which derives the
  # same name at runtime, when it does load — is what finds it. Compile-time
  # resolution is unreliable for exactly that reason.
  # Warning is only logged in dispatch_event.ex on first resolution failure
  #
  # But a config that DOES name a module names the only module there is, and
  # the registry has no say in it: a caller that builds its own context and
  # event config — the documented `dispatch_channel/3` path — has no registry
  # entry to be found, and until this read `:module`, its `recipients/2` was
  # never called. The dispatch fell through to audience-based resolution and
  # reached nobody, so an event had to be registered on a resource just to
  # have its recipients resolved. The same config was already trusted for the
  # event's `should_send?/2` guard (`channel_should_send?/3`).
  #
  # A name that does not load is no module at all — the derived name of an
  # event module the host never wrote reaches the config the same way — so it
  # falls back as before. Nothing else is asked of it: the registry's module is
  # not validated either, and every callback on it goes through
  # `EventResolver.call_if_exported/4`.
  defp resolve_event_module(event_config, context) do
    case event_config[:module] do
      module when is_atom(module) and not is_nil(module) ->
        if Code.ensure_loaded?(module), do: module, else: registry_event_module(context)

      _other ->
        registry_event_module(context)
    end
  end

  defp registry_event_module(context) do
    case EventResolver.find_module(context.event_id) do
      {:ok, m} -> m
      {:error, :not_found} -> nil
    end
  end

  # Resolve locale for a channel with priority:
  # 1. channel.locale - static locale configured on channel
  # 2. channel.locale_from - dynamic locale from record field
  # 3. recipient.locale - per-recipient preference (NEW in 0.4.5; only
  #    consulted when the recipient struct carries a non-nil `:locale`
  #    field — typically a User record for `audience: :user`)
  # 4. context.locale - event-level locale (already resolved from record
  #    or default)
  @doc false
  def resolve_channel_locale(channel, context, recipient) do
    cond do
      # Static locale on channel has highest priority
      channel.locale ->
        channel.locale

      # Dynamic locale from record field. When the field is set but
      # the record's value is nil/missing, cascade through the rest of
      # the chain (recipient.locale → context.locale) instead of
      # bailing on `context.locale`. Makes `locale_from` describe a
      # *preference*, not a hard constraint.
      channel.locale_from ->
        record_locale(context, channel.locale_from) ||
          recipient_locale(recipient) || context.locale

      # Per-recipient locale (e.g. User.locale) — wins over the
      # event/resource-level fallback so each recipient sees their own
      # language.
      locale = recipient_locale(recipient) ->
        locale

      # Fall back to context locale (event-level)
      true ->
        context.locale
    end
  end

  # Resolve the layout for a channel:
  # 1. channel.layout — named on the channel
  # 2. channel.layout_from — read off the event's record
  # 3. nil — the transport's default layout, which is what every channel got
  #    before 0.10.0
  #
  # The name becomes a path segment in
  # `priv/ash_dispatch/layouts/<layout>/<transport>.<ext>`, and `layout_from`
  # reads an arbitrary record field, so the value is CHECKED rather than
  # trusted: a record whose column held "../../../../etc" would otherwise
  # render a file outside the layouts directory.
  @doc false
  def resolve_channel_layout(channel, context) do
    raw =
      Map.get(channel, :layout) ||
        case Map.get(channel, :layout_from) do
          nil -> nil
          field -> record_layout(context, field)
        end

    safe_layout(raw)
  end

  defp record_layout(context, field) do
    case Map.get(context.data, context.resource_key) do
      record when is_map(record) -> RecordReader.safe_get(record, field)
      _ -> nil
    end
  end

  @layout_name ~r/^[A-Za-z0-9_\-.]+$/

  defp safe_layout(nil), do: nil

  defp safe_layout(layout) when is_atom(layout), do: safe_layout(Atom.to_string(layout))

  defp safe_layout(layout) when is_binary(layout) do
    cond do
      layout == "" ->
        nil

      Regex.match?(@layout_name, layout) and layout not in [".", ".."] ->
        layout

      true ->
        Logger.warning(
          "[AshDispatch] ignoring layout #{inspect(layout)}: a layout name is a directory " <>
            "name, so only letters, digits, _, - and . are accepted"
        )

        nil
    end
  end

  defp safe_layout(other) do
    Logger.warning("[AshDispatch] ignoring layout #{inspect(other)}: not a name")
    nil
  end

  # Extract `:locale` from a recipient struct/map. Returns nil if the
  # field is missing, nil, or not a non-empty binary — we explicitly
  # reject empty strings so a blank `User.locale` doesn't shadow
  # downstream fallbacks.
  defp recipient_locale(nil), do: nil

  defp recipient_locale(recipient) when is_map(recipient) do
    case Map.get(recipient, :locale) do
      locale when is_binary(locale) and locale != "" -> locale
      _ -> nil
    end
  end

  defp recipient_locale(_), do: nil

  # Read `locale_field` off `context.data[resource_key]`. Returns nil
  # (not `context.locale`) when missing so the caller controls the
  # cascade. Treats `%Ash.NotLoaded{}` as nil via RecordReader.
  defp record_locale(context, locale_field) do
    resource_key = context.resource_key

    case Map.get(context.data, resource_key) do
      record when is_map(record) -> RecordReader.safe_get(record, locale_field)
      _ -> nil
    end
  end

  # Wrap prepare_template_assigns with helpful error messages for unloaded relationships
  # Uses EventResolver for safe callback execution, but adds extra error handling for NotLoaded
  defp safe_prepare_template_assigns(module, context, channel) do
    # First check if the module exports the function
    if EventResolver.exports?(module, :prepare_template_assigns, 2) do
      try do
        module.prepare_template_assigns(context, channel)
      rescue
        e in KeyError ->
          reraise_with_load_hint(e, context, __STACKTRACE__)

        e in UndefinedFunctionError ->
          # Happens when trying to call functions on NotLoaded struct
          if String.contains?(Exception.message(e), "Ash.NotLoaded") do
            reraise_with_load_hint(e, context, __STACKTRACE__)
          else
            reraise e, __STACKTRACE__
          end

        e in Protocol.UndefinedError ->
          # Happens when trying to enumerate NotLoaded
          if String.contains?(Exception.message(e), "Ash.NotLoaded") do
            reraise_with_load_hint(e, context, __STACKTRACE__)
          else
            reraise e, __STACKTRACE__
          end
      end
    else
      %{}
    end
  end

  defp reraise_with_load_hint(original_error, context, stacktrace) do
    event_id = context.event_id
    original_message = Exception.message(original_error)

    message = """
    Failed to prepare template assigns for event "#{event_id}".

    #{original_message}

    This usually means a relationship wasn't loaded. Add it to the `load:` option in your event DSL:

        dispatch do
          event :your_event,
            trigger_on: :your_action,
            load: [:user, items: :product],  # <-- Add missing relationships here
            ...
        end

    Or for nested relationships:
        load: [:user, product_order_items: :product]
    """

    reraise RuntimeError.exception(message), stacktrace
  end

  # Reverse-lookup: module → event_id via EventRegistry.
  # Used by the module-typed dispatch/3 overload to resolve dispatch IDs
  # from event modules instead of hand-typed strings.
  @spec resolve_event_id_for_module(module()) :: {:ok, String.t()} | :error
  defp resolve_event_id_for_module(module) do
    case Enum.find(AshDispatch.EventRegistry.get_event_modules(), fn {_id, mod} ->
           mod == module
         end) do
      {event_id, _module} when is_binary(event_id) -> {:ok, event_id}
      _ -> :error
    end
  end
end
