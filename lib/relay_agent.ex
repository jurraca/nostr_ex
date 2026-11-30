defmodule NostrEx.RelayAgent do
  @moduledoc """
  ETS-backed store mapping relay connections to their active subscriptions.

  Rows are stored as `{{relay_name, sub_id}, serialized_req_payload}` in a
  public `:set` ETS table with `read_concurrency: true` and
  `write_concurrency: true`, owned by a supervised GenServer.

  This is the source of truth for subscription payloads: it survives socket
  process death, so a reconnecting socket can replay its REQs after coming
  back up (and a crash-respawned socket can restore subscriptions that were
  active before the crash), without serializing every read/write through a
  single Agent mailbox.
  """

  use GenServer

  @table __MODULE__

  @spec start_link(map()) :: GenServer.on_start()
  def start_link(initial_value \\ %{}) do
    GenServer.start_link(__MODULE__, initial_value, name: __MODULE__)
  end

  @impl GenServer
  def init(initial_value) do
    :ets.new(@table, [
      :named_table,
      :set,
      :public,
      read_concurrency: true,
      write_concurrency: true
    ])

    if is_map(initial_value) do
      for {relay_name, subs} <- initial_value,
          is_map(subs),
          {sub_id, payload} <- subs do
        :ets.insert(@table, {{relay_name, sub_id}, payload})
      end
    end

    {:ok, %{table: @table}}
  end

  @doc "Full state snapshot as `%{relay_name => %{sub_id => payload}}`."
  @spec state() :: %{String.t() => %{String.t() => binary()}}
  def state do
    :ets.foldl(
      fn {{relay_name, sub_id}, payload}, acc ->
        Map.update(acc, relay_name, %{sub_id => payload}, &Map.put(&1, sub_id, payload))
      end,
      %{},
      @table
    )
  end

  @doc "All subscriptions recorded for a relay: `%{sub_id => payload}` or `nil` if none."
  @spec get(String.t()) :: %{String.t() => binary()} | nil
  def get(relay_name) do
    case :ets.match_object(@table, {{relay_name, :_}, :_}) do
      [] ->
        nil

      rows ->
        Map.new(rows, fn {{_relay, sub_id}, payload} -> {sub_id, payload} end)
    end
  end

  @doc "Subscription IDs recorded for a relay."
  @spec subscription_ids(String.t()) :: [String.t()]
  def subscription_ids(relay_name) do
    :ets.select(@table, [{{{relay_name, :"$1"}, :_}, [], [:"$1"]}])
  end

  @doc "All relays currently tracking `sub_id`."
  @spec get_relays_for_sub(String.t()) :: [String.t()]
  def get_relays_for_sub(sub_id) do
    :ets.select(@table, [{{{:"$1", sub_id}, :_}, [], [:"$1"]}])
  end

  @doc "Invert the mapping to `%{sub_id => [relay_name]}`."
  @spec get_relays_by_sub() :: %{String.t() => [String.t()]}
  def get_relays_by_sub do
    :ets.foldl(
      fn {{relay_name, sub_id}, _payload}, acc ->
        Map.update(acc, sub_id, [relay_name], &[relay_name | &1])
      end,
      %{},
      @table
    )
  end

  @doc "Unique subscription IDs across all relays."
  @spec get_unique_subscriptions() :: [String.t()]
  def get_unique_subscriptions do
    @table
    |> :ets.select([{{{:_, :"$1"}, :_}, [], [:"$1"]}])
    |> Enum.uniq()
  end

  # Records before sending (see Client.subscribe_to_relay): a fast relay
  # rejection must be able to clean up an entry that already exists.
  @spec put_subscription(String.t(), String.t(), binary()) :: :ok
  def put_subscription(relay_name, sub_id, payload) when is_binary(payload) do
    :ets.insert(@table, {{relay_name, sub_id}, payload})
    :ok
  end

  @spec delete_subscription(String.t(), String.t()) :: :ok
  def delete_subscription(relay_name, sub_id) do
    :ets.delete(@table, {relay_name, sub_id})
    :ok
  end

  @spec delete_relay(String.t()) :: :ok
  def delete_relay(relay_name) do
    :ets.match_delete(@table, {{relay_name, :_}, :_})
    :ok
  end

  @doc "Remove all recorded subscriptions (primarily for test cleanup)."
  @spec clear() :: :ok
  def clear do
    :ets.delete_all_objects(@table)
    :ok
  end
end
