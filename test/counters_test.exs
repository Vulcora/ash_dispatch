defmodule AshDispatch.CountersTest do
  @moduledoc """
  `AshDispatch.Counters`: the reading a broadcast makes, made once and
  reachable.

  Two promises are held here. The number a host reads before anything has
  changed is the number the next update will carry, because both come out of
  this module; and the tenant the action ran in reaches the host's
  `counter_broadcast_fn`, so that a client of a per-tenant host can be told
  **which** tenant's number moved.
  """

  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AshDispatch.Counters

  defmodule Domain do
    @moduledoc false
    use Ash.Domain, validate_config_inclusion?: false

    resources do
      allow_unregistered? true
    end
  end

  defmodule Task do
    @moduledoc false
    use Ash.Resource,
      domain: AshDispatch.CountersTest.Domain,
      data_layer: Ash.DataLayer.Ets,
      extensions: [AshDispatch.Resource]

    require Ash.Expr

    ets do
      private? true
    end

    multitenancy do
      strategy :context
      global? true
    end

    attributes do
      uuid_primary_key :id
      attribute :title, :string, public?: true
      attribute :done, :boolean, allow_nil?: false, default: false, public?: true
      attribute :team, :string, public?: true
    end

    actions do
      defaults [:read]

      create :create do
        accept [:title, :done, :team]
      end

      update :finish do
        accept []
        change set_attribute(:done, true)
      end
    end

    counters do
      # An audience only the host's own code can answer, which is the case
      # `AshDispatch.Helpers.CounterLoader` cannot: no filter to run against
      # one user.
      counter :open_tasks,
        trigger_on: [:create, :finish],
        query_filter: [done: false],
        audience: :watchers,
        authorize?: false,
        invalidates: ["tasks"]

      counter :nobodys_tasks,
        trigger_on: [:create],
        query_filter: [done: false],
        audience: :nobody,
        authorize?: false

      # The DSL's own documented shape for "what subset do we WANT to count":
      # an expression reading a value off the recipient.
      counter :my_team_tasks,
        trigger_on: [:create, :finish],
        query_filter: [done: false],
        scope: Ash.Expr.expr(team == ^Ash.Expr.actor(:team)),
        audience: :teams,
        authorize?: false
    end
  end

  defmodule Watchers do
    @moduledoc false

    # The recipients carry more than an id, which is the whole reason a host
    # needs its own resolver: `scope` reads whatever it put there off the
    # actor, and the first reading has to put the same thing there.
    def of(%{tenant: tenant}) do
      [%{id: "watcher-1", tenant: tenant}, %{id: "watcher-2", tenant: tenant}]
    end

    def none(_context), do: []

    def teams(_context) do
      [%{id: "north-lead", team: "north"}, %{id: "south-lead", team: "south"}]
    end
  end

  setup do
    test_pid = self()

    fun = fn user_id, counter_name, count, opts ->
      send(test_pid, {:counter, user_id, counter_name, count, opts})
      :ok
    end

    put(:counter_broadcast_fn, fun)

    put(:audiences,
      watchers: {Watchers, :of, [:context]},
      nobody: {Watchers, :none, [:context]},
      teams: {Watchers, :teams, [:context]}
    )

    :ok
  end

  describe "the tenant the action ran in" do
    test "reaches counter_broadcast_fn in the metadata" do
      create!("one", "north")

      assert_receive {:counter, "watcher-1", :open_tasks, 1, opts}, 1000
      assert Keyword.fetch!(opts, :metadata).tenant == "north"
      assert Keyword.fetch!(opts, :metadata).invalidate_queries == ["tasks"]
    end

    test "is counted in: a second tenant's rows are not in the first's number" do
      create!("north one", "north")
      assert_receive {:counter, "watcher-1", :open_tasks, 1, _}, 1000

      create!("south one", "south")
      assert_receive {:counter, "watcher-1", :open_tasks, south, opts}, 1000
      assert south == 1
      assert Keyword.fetch!(opts, :metadata).tenant == "south"
    end
  end

  describe "value/3 is the number the broadcast sends" do
    test "for every recipient, before and after a change" do
      task = create!("one", "north")
      create!("two", "north")

      counter = counter_named(:open_tasks)

      for recipient <- Counters.recipients(counter, tenant: "north") do
        assert Counters.value(counter, recipient, tenant: "north") == 2
      end

      drain()

      task
      |> Ash.Changeset.for_update(:finish, %{}, tenant: "north")
      |> Ash.update!(authorize?: false)

      assert_receive {:counter, "watcher-1", :open_tasks, pushed, _}, 1000

      assert pushed ==
               Counters.value(counter, %{id: "watcher-1", tenant: "north"}, tenant: "north")
    end

    test "and it goes to every recipient the audience resolves to" do
      create!("one", "north")

      assert_receive {:counter, "watcher-1", :open_tasks, 1, _}, 1000
      assert_receive {:counter, "watcher-2", :open_tasks, 1, _}, 1000
    end
  end

  describe "a scope expression reading a value off the recipient" do
    test "narrows the count to that recipient, and reaches the data layer at all" do
      create!("north one", "north", "north")
      create!("north two", "north", "north")
      create!("south one", "north", "south")

      assert_receive {:counter, "north-lead", :my_team_tasks, 2, _}, 1000
      assert_receive {:counter, "south-lead", :my_team_tasks, 1, _}, 1000
    end

    test "and value/3 answers the same, so the first number is the pushed one" do
      create!("north one", "north", "north")
      create!("south one", "north", "south")
      drain()

      counter = counter_named(:my_team_tasks)

      assert Counters.value(counter, %{id: "north-lead", team: "north"}, tenant: "north") == 1
      assert Counters.value(counter, %{id: "south-lead", team: "south"}, tenant: "north") == 1
      assert Counters.value(counter, %{id: "none", team: "west"}, tenant: "north") == 0
    end
  end

  describe "a counter nobody is in the audience of" do
    test "says nothing, because that is an ordinary state of the world" do
      log =
        capture_log(fn ->
          create!("one", "north")
          assert_receive {:counter, "watcher-1", :open_tasks, 1, _}, 1000
        end)

      refute log =~ "nobody"
      refute log =~ "returned no recipients"
    end

    test "and broadcasts to nobody" do
      create!("one", "north")
      drain()
      refute_receive {:counter, _, :nobodys_tasks, _, _}, 200
    end
  end

  describe "declared/1" do
    test "fills in the resource a counter counts" do
      assert Enum.map(Counters.declared(Task), & &1.resource) == [Task, Task, Task]
    end

    test "answers [] for a resource with no counters" do
      assert Counters.declared(AshDispatch.CountersTest.Domain) == []
    end
  end

  describe "a triggering action and a non-triggering one" do
    test "an action the counter does not name broadcasts nothing" do
      task = create!("one", "north")
      drain()

      task
      |> Ash.Changeset.for_update(:finish, %{}, tenant: "north")
      |> Ash.update!(authorize?: false)

      # `:finish` triggers `:open_tasks` and not `:nobodys_tasks`, which names
      # `:create` alone.
      assert_receive {:counter, _, :open_tasks, _, _}, 1000
      refute_receive {:counter, _, :nobodys_tasks, _, _}, 200
    end
  end

  defp create!(title, tenant, team \\ nil) do
    Task
    |> Ash.Changeset.for_create(:create, %{title: title, team: team}, tenant: tenant)
    |> Ash.create!(authorize?: false)
  end

  defp counter_named(name) do
    Enum.find(Counters.declared(Task), &(&1.name == name))
  end

  defp drain do
    receive do
      {:counter, _, _, _, _} -> drain()
    after
      0 -> :ok
    end
  end

  defp put(key, value) do
    prior = Application.fetch_env(:ash_dispatch, key)
    Application.put_env(:ash_dispatch, key, value)

    on_exit(fn ->
      case prior do
        {:ok, was} -> Application.put_env(:ash_dispatch, key, was)
        :error -> Application.delete_env(:ash_dispatch, key)
      end
    end)
  end
end
