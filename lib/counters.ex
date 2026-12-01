defmodule AshDispatch.Counters do
  @moduledoc """
  A counter's recipients and a counter's value: the one implementation of
  both, and the one a host can call.

  ## Why this is public

  A counter is declared once and read twice. The library reads it after an
  action, to say "this counter is now N"
  (`AshDispatch.Notifier.CounterHandler`); a host reads it when a screen is
  first drawn, to put a number in the page before anything has changed. If
  those two readings are two pieces of code, they drift - and a counter whose
  first value disagrees with its first update is worse than no counter at
  all, because the number moves on its own and nobody can say which of the
  two was right.

  `AshDispatch.Helpers.CounterLoader` is the generic answer to the second
  reading: it discovers every counter in every configured domain and answers
  the ones a user is in the audience of. It cannot answer every host. It
  needs `:user_module` to load the user, it matches an audience by running
  the audience's **filter** against that user, and an audience that is a
  function or an MFA resolver has no filter to run - so it fails closed and
  answers nothing (which is the right way to fail, and still no answer). A
  host whose audience is a question only its own code can answer - "the staff
  of this company who hold this permission" - is that host.

  This module is what that host calls instead. `recipients/2` is the
  library's own audience resolution and `value/3` the library's own count,
  both exactly as the broadcast performs them, because the broadcast performs
  them *through here*. There is no second reading to keep right.

  ## What a value is counted with

  Three layers, as the DSL documents them: the audience says who, `authorize?`
  says what the recipient may see, and `query_filter`/`scope`/`user_id_path`
  say which subset is wanted. All three are read from the counter itself, so a
  host calling `value/3` gets the number the broadcast would have sent that
  recipient and not an approximation of it.

  ## Usage

      counters = AshDispatch.Counters.declared(MyApp.Access.Controller)

      for counter <- counters, into: %{} do
        {counter.counter_name || counter.name,
         AshDispatch.Counters.value(counter, recipient, tenant: company)}
      end

  `recipient` is whatever the audience resolves to - a user record, or a map
  carrying `:id` and whatever the counter's `scope` reads off an actor. It is
  the same value `recipients/2` answers, and a host that builds it itself is
  responsible for building the same thing; `recipients/2` is there so that it
  does not have to.

  Since 0.10.0.
  """

  alias AshDispatch.Helpers.ResourceIntrospection

  require Ash.Query
  require Logger

  @doc """
  The counters declared on a resource, each with `:resource` filled in.

  `:resource` is what the counter counts, which is the declaring resource
  unless the counter named another one (a cross-resource counter). The entity
  leaves it `nil` in the first case, so every reader would otherwise have to
  remember the fallback.
  """
  @spec declared(Ash.Resource.t()) :: [struct()]
  def declared(resource) do
    resource
    |> Spark.Dsl.Extension.get_entities([:counters])
    |> Enum.map(&%{&1 | resource: &1.resource || resource})
  rescue
    error ->
      Logger.warning(
        "[AshDispatch.Counters] Failed to read the counters of #{inspect(resource)}: #{inspect(error)}"
      )

      []
  end

  @doc """
  Who a counter's broadcast goes to.

  The audience is resolved exactly as the broadcast resolves it: a
  relationship audience reads the recipient off the triggering record, and
  anything else goes through `AshDispatch.Event.Helpers`, which is where a
  filter, a function and an MFA resolver are each understood.

  ## Options

    * `:tenant` - the tenant the action ran in. A filter-based audience is a
      read of the host's user resource, and a per-tenant one raises without
      it.
    * `:record` - the record the action wrote, where there is one. A
      relationship audience is read off it, and a resolver may be given it.
      Left out for the reading a host does before anything has changed.
  """
  @spec recipients(keyword() | struct() | map(), keyword()) :: [map()]
  def recipients(counter, opts \\ []) do
    counter = to_opts(counter)
    audience = Keyword.get(counter, :audience)
    record = Keyword.get(opts, :record)
    tenant = Keyword.get(opts, :tenant)

    if ResourceIntrospection.is_relationship_audience?(audience) do
      case from_record(record, audience, counter, tenant) do
        nil -> []
        recipient -> [recipient]
      end
    else
      # The tenant goes into the context, because that is where
      # `resolve_recipients_for_audience/2` reads it from: a filter-based
      # audience is a read of the host's user resource, and without a tenant
      # it raises for a per-tenant one and resolves to nobody.
      #
      # **`optional: true`**, because a counter is not a channel. A channel
      # with no recipients is a letter nobody gets and worth a warning; a
      # counter with no recipients is "nobody at this company holds that
      # permission", which is an ordinary state of the world and would
      # otherwise be written to the log on every single action.
      context = %{data: %{record: record}, tenant: tenant}
      channel = %{audience: audience, optional: true}

      AshDispatch.Event.Helpers.resolve_recipients_for_audience(context, channel)
    end
  end

  @doc """
  What a counter counts for one recipient, right now.

  The number the broadcast would send that recipient: the same query, the
  same authorization, the same scope. Answers 0 for anything that goes wrong,
  which is what the broadcast does, and says so in the log.

  ## Options

    * `:tenant` - the tenant to count in. Required when the counted resource
      is per tenant; ignored for one that is not.
    * `:record` - the record the action wrote, for a counter with
      `filter_by_record`. Left out, such a counter counts without that
      filter, so a host reading an initial value passes the record it is
      about or does not use `filter_by_record`.
  """
  @spec value(keyword() | struct() | map(), map(), keyword()) :: non_neg_integer()
  def value(counter, recipient, opts \\ []) do
    counter = to_opts(counter)
    resource = Keyword.fetch!(counter, :resource)
    counter_name = Keyword.get(counter, :counter_name) || Keyword.get(counter, :name)
    query_filter = Keyword.get(counter, :query_filter)
    authorize? = Keyword.get(counter, :authorize?, true)
    scope = Keyword.get(counter, :scope)
    filter_by_record = Keyword.get(counter, :filter_by_record)
    record = Keyword.get(opts, :record)
    tenant = Keyword.get(opts, :tenant)

    user_id_path =
      ResourceIntrospection.resolve_user_id_path_for_scoping(resource,
        authorize?: authorize?,
        scope: scope,
        user_id_path: Keyword.get(counter, :user_id_path),
        audience: Keyword.get(counter, :audience)
      )

    query =
      resource
      |> Ash.Query.new()
      |> apply_query_filter(query_filter, counter_name)

    query =
      cond do
        scope && !filter_by_record ->
          apply_scope_expression(query, scope, recipient)

        user_id_path && !filter_by_record ->
          user_filter = ResourceIntrospection.build_user_filter(user_id_path, recipient.id)
          Ash.Query.do_filter(query, user_filter)

        true ->
          query
      end

    query = apply_filter_by_record(query, record, filter_by_record, counter_name)

    Ash.count!(
      query,
      [authorize?: authorize?, actor: recipient] ++ AshDispatch.Tenancy.opts(resource, tenant)
    )
  rescue
    error ->
      Logger.error(
        "[AshDispatch.Counters] Failed to count #{inspect(name_of(counter))}: #{inspect(error)}\n" <>
          "Resource: #{inspect(resource_of(counter))}"
      )

      0
  end

  # A counter reaches here in three shapes and they all carry the same keys:
  # the DSL entity, the keyword list `InjectCounterBroadcasts` persists per
  # action, and a plain map. One reading of each, here, so that nothing below
  # has to ask which it was given.
  defp to_opts(counter) when is_list(counter), do: counter

  defp to_opts(%_struct{} = counter) do
    counter |> Map.from_struct() |> Map.to_list()
  end

  defp to_opts(counter) when is_map(counter) do
    counter |> Map.to_list() |> Enum.reject(fn {key, _} -> key == :__struct__ end)
  end

  defp name_of(counter) when is_list(counter),
    do: Keyword.get(counter, :counter_name) || Keyword.get(counter, :name)

  defp name_of(counter), do: counter |> to_opts() |> name_of()

  defp resource_of(counter) when is_list(counter), do: Keyword.get(counter, :resource)
  defp resource_of(counter), do: counter |> to_opts() |> resource_of()

  defp from_record(nil, _audience, _counter, _tenant), do: nil

  defp from_record(record, audience, counter, tenant) do
    case user_id_from_record(record, audience, counter, tenant) do
      nil -> nil
      user_id -> %{id: user_id}
    end
  end

  defp user_id_from_record(record, audience, counter, tenant) do
    case Keyword.get(counter, :user_id_path) do
      nil ->
        relationship_name = ResourceIntrospection.get_audience_relationship(audience)

        user_id_field =
          Keyword.get(counter, :user_id_field) ||
            (relationship_name && String.to_atom("#{relationship_name}_id")) ||
            :user_id

        AshDispatch.Helpers.RecordReader.safe_get(record, user_id_field)

      path when is_list(path) ->
        traverse(record, path, tenant)
    end
  end

  defp traverse(record, path, tenant) do
    {relationships, [_final_field]} = Enum.split(path, -1)

    load_opts = [authorize?: false] ++ AshDispatch.Tenancy.opts(record.__struct__, tenant)

    case Ash.load(record, relationships, load_opts) do
      {:ok, loaded} ->
        nested(loaded, path)

      {:error, reason} ->
        Logger.warning(
          "[AshDispatch.Counters] Failed to resolve user_id via path #{inspect(path)}: #{inspect(reason)}"
        )

        nil
    end
  end

  defp nested(record, [field]), do: AshDispatch.Helpers.RecordReader.safe_get(record, field)

  defp nested(record, [field | rest]) do
    case AshDispatch.Helpers.RecordReader.safe_get(record, field) do
      nil -> nil
      nested_record -> nested(nested_record, rest)
    end
  end

  # The filter itself is `AshDispatch.CounterFilter`. A filter that cannot be
  # applied is logged and the count is taken without it, as it always was.
  defp apply_query_filter(query, query_filter, counter_name) do
    AshDispatch.CounterFilter.apply(query, query_filter)
  rescue
    error ->
      Logger.warning(
        "[AshDispatch.Counters] Failed to apply the query_filter of #{inspect(counter_name)}: " <>
          "#{inspect(error)}, filter: #{inspect(query_filter)}"
      )

      query
  end

  # **The actor's values are put into the expression here**, and that is not a
  # tidying. `scope: expr(region == ^actor(:region))` is what the DSL
  # documents, and `^actor(:field)` in an expression is a *template*: Ash
  # fills one in the filters it builds itself - a policy's, a relationship's,
  # a resource's base filter - and not in one a caller hands to
  # `Ash.Query.filter/2`. So the template reached the data layer intact and
  # **no counter with a `scope` has ever answered its own number**: against
  # AshPostgres every one of them raised `Unsupported expression in
  # AshPostgres.SqlImplementation query: {:_actor, :region}`, was rescued by
  # the caller below, and broadcast 0 to everybody.
  #
  # The actor stays in the context as well, for the expressions Ash does fill
  # itself once the query runs.
  defp apply_scope_expression(query, scope_expr, recipient) do
    query
    |> Ash.Query.set_context(%{actor: recipient})
    |> Ash.Query.filter(^Ash.Expr.fill_template(scope_expr, recipient, %{}, %{}))
  end

  defp apply_filter_by_record(query, _record, nil, _counter_name), do: query

  defp apply_filter_by_record(query, record, config, counter_name) do
    filter_field = config_value(config, :field)
    record_field = config_value(config, :record_field) || :id

    with field when not is_nil(field) <- filter_field,
         value when not is_nil(value) <-
           record && AshDispatch.Helpers.RecordReader.safe_get(record, record_field) do
      Ash.Query.filter(query, ^Ash.Expr.ref(field) == ^value)
    else
      _nothing_to_filter_by ->
        if filter_field do
          Logger.warning(
            "[AshDispatch.Counters] Could not read #{inspect(record_field)} off the record " <>
              "to filter #{inspect(counter_name)} by"
          )
        end

        query
    end
  end

  defp config_value(config, key) when is_list(config), do: Keyword.get(config, key)
  defp config_value(config, key) when is_map(config), do: Map.get(config, key)
  defp config_value(_config, _key), do: nil
end
