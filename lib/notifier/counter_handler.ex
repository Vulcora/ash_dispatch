defmodule AshDispatch.Notifier.CounterHandler do
  @moduledoc """
  Side-effect orchestration for counter broadcasts — extracted from the
  prior `AshDispatch.Changes.BroadcastCounterUpdate` module.

  ## Why this exists separately from the notifier

  `AshDispatch.Notifier` is a thin adapter that pattern-matches the
  notification's action and looks up per-action config. The actual
  counter logic — recipient resolution and query execution — lives in
  `AshDispatch.Counters`, and what is left here is the orchestration
  this module was extracted for: read the action's tenant off the
  notification, ask who the counter goes to, ask what it is for each of
  them, and hand each number to the configured `counter_broadcast_fn`.

  ## Why the counting itself is not here any more

  A host putting the first number on a screen reads the same
  declaration, and two readings of one declaration drift: a counter
  whose first value disagrees with its first update is worse than no
  counter, because the number moves on its own and nobody can say which
  reading was right. So the reading is `AshDispatch.Counters`, and that
  module is public — a host that cannot use
  `AshDispatch.Helpers.CounterLoader` (it needs `:user_module`, and it
  cannot match an audience that is a function or an MFA resolver) can
  still read a counter with the very code that broadcasts it.

  `CounterLoader` keeps a reading of its own, because it answers two
  things this path never meets: a counter declared with an `aggregate`,
  and a counter whose `filter_by_record` has no record to filter by. Its
  own documentation says so.

  ## Preserved from the prior change module

  The recipient resolution, query construction, scope-expression
  application, filter-by-record and broadcast invocation behave as they
  did; they have moved, not changed. The one behavioural change was
  **when** this code runs: it used to fire via
  `Ash.Changeset.after_action/2` synchronously inside the action's
  transaction; it fires from `Ash.Notifier.notify/1` post-commit (or is
  dropped on rollback).
  """

  alias AshDispatch.{Config, Counters}

  require Logger

  @doc """
  Broadcast a single counter for a notification.

  Takes the notification (an `%Ash.Notifier.Notification{}`) and the
  per-action `counter_config` persisted by `InjectCounterBroadcasts`.
  """
  @spec broadcast(Ash.Notifier.Notification.t(), keyword() | map()) :: :ok
  def broadcast(%Ash.Notifier.Notification{} = notification, config) do
    record = notification.data

    # The action's tenant: a count of a per-tenant resource has to happen in
    # the schema the action ran in, and the notifier is the only place that
    # knows it. It goes out with the number too, because a client of a
    # per-tenant host keeps what it has read per tenant and a counter with no
    # tenant on it is a number about one of several places.
    tenant = notification.changeset && notification.changeset.tenant

    counter = config_to_opts(config)
    counter_name = Keyword.fetch!(counter, :counter_name)
    invalidates = Keyword.get(counter, :invalidates, [])
    audience = Keyword.get(counter, :audience)

    counter
    |> Counters.recipients(record: record, tenant: tenant)
    |> Enum.each(fn recipient ->
      count = Counters.value(counter, recipient, record: record, tenant: tenant)
      broadcast_to_user(recipient.id, counter_name, count, invalidates, audience, tenant)
    end)
  end

  defp config_to_opts(config) when is_list(config), do: config

  defp config_to_opts(config) when is_map(config) do
    config
    |> Map.to_list()
    |> Enum.reject(fn {k, _} -> k == :__struct__ end)
  end

  # ── Broadcast ──────────────────────────────────────────────────

  defp broadcast_to_user(user_id, counter_name, count, invalidates, _audience, tenant) do
    metadata = %{invalidate_queries: invalidates, tenant: tenant}

    case Config.counter_broadcast_fn() do
      nil ->
        Logger.warning(
          "[AshDispatch.Notifier.CounterHandler] No counter_broadcast_fn configured, skipping broadcast"
        )

      broadcast_fn when is_function(broadcast_fn, 4) ->
        broadcast_fn.(user_id, counter_name, count, metadata: metadata)

      {module, function} when is_atom(module) and is_atom(function) ->
        apply(module, function, [user_id, counter_name, count, [metadata: metadata]])

      other ->
        Logger.error(
          "[AshDispatch.Notifier.CounterHandler] Invalid counter_broadcast_fn config: #{inspect(other)}"
        )
    end
  end
end
