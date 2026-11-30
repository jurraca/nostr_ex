defmodule NostrEx.Client do
  @moduledoc """
  Internal client operations for the Nostr protocol.

  This module provides the low-level implementation for NostrEx.
  Most users should use the `NostrEx` module instead.
  """

  alias NostrCore.{Event, Message}
  alias NostrEx.{RelayAgent, RelayManager, Socket, Utils}

  @type failure :: {relay :: String.t() | term(), reason :: term()}
  @type signer :: binary() | pid() | atom() | {module(), pid() | atom()}

  @type send_result ::
          {:ok, event_id :: binary(), [failure()]}
          | {:error, :no_relays | :unsigned_event | term(), [failure()]}

  # === Event Publishing ===

  @doc """
  Send a signed event as an `%Event{}` struct.

  Fan-out contract shared by all multi-relay operations:

  - `{:ok, value, failures}` - at least one relay accepted the message;
    `failures` lists per-relay problems as `{relay_or_input, reason}` tuples,
    including unknown `send_via` names (`{:name, :not_connected}`).
  - `{:error, reason, failures}` - nothing was delivered. `reason` is
    `:no_relays` when no relay was targeted at all, or a string describing
    why every attempted send failed.

  ## Options
  - `:send_via` - List of relays to send the event to. Defaults to all connected relays.
  """
  @spec send_event(Event.t(), keyword()) :: send_result()
  def send_event(event, opts \\ [])

  def send_event(%Event{} = event, opts) do
    {relay_names, rejected_inputs} = get_relays(opts[:send_via])
    payload = serialize(event)

    fanout(relay_names, rejected_inputs, "send failed", fn _delivered -> event.id end, fn relay ->
      send_to_relay(relay, payload)
    end)
  end

  @doc """
  Send an event and the private key or Signer process to sign the event with.
  """
  def sign_and_send_event(event, signer_or_privkey, opts \\ [])

  @spec sign_and_send_event(Event.t(), signer(), keyword()) :: send_result()
  def sign_and_send_event(%Event{} = event, signer_or_privkey, opts) do
    case sign_event(event, signer_or_privkey) do
      {:ok, signed_event} -> send_event(signed_event, opts)
      {:error, reason} -> {:error, {:signing_failed, reason}, []}
    end
  end

  def sign_and_send_event(_event, _signer_or_privkey, _opts),
    do: {:error, {:invalid_event, "must be an %Event{} struct"}, []}

  @spec send_to_relay(String.t(), binary()) :: :ok | {:error, atom() | String.t()}
  defp send_to_relay(relay, payload) when is_binary(payload) do
    Socket.send_message(relay, payload)
  end

  # === Subscription Management ===

  @doc """
  Send a Subscription struct to relays.

  This is pure transport: it sends the REQ and records the sub in the
  RelayAgent. It does NOT register any process to receive the subscription's
  messages — call `NostrEx.listen/1` (before sending, to avoid missing early
  events) from the process that should receive them.

  Returns the same fan-out contract as `send_event/2`:

  - `{:ok, sub_id, failures}` when at least one relay accepted the REQ
  - `{:error, :no_relays, failures}` / `{:error, "subscribe failed", failures}`

  ## Options
  - `:send_via` - List of relay names. Defaults to all connected relays.
  """
  @spec send_sub(NostrEx.Subscription.t(), keyword()) ::
          {:ok, String.t(), [failure()]} | {:error, term(), [failure()]}
  def send_sub(%NostrEx.Subscription{} = sub, opts \\ []) do
    case send_sub_with_delivered(sub, opts) do
      {:ok, sub_id, _delivered, failures} -> {:ok, sub_id, failures}
      error -> error
    end
  end

  @doc false
  @spec send_sub_with_delivered(NostrEx.Subscription.t(), keyword()) ::
          {:ok, String.t(), [String.t()], [failure()]} | {:error, term(), [failure()]}
  def send_sub_with_delivered(%NostrEx.Subscription{id: sub_id, filters: filters}, opts \\ []) do
    message = serialize_subscription(sub_id, filters)
    {relay_names, rejected_inputs} = get_relays(opts[:send_via])

    case fanout(
           relay_names,
           rejected_inputs,
           "subscribe failed",
           &Function.identity/1,
           fn relay_name ->
             subscribe_to_relay(relay_name, sub_id, message)
           end
         ) do
      {:ok, delivered, failures} -> {:ok, sub_id, delivered, failures}
      error -> error
    end
  end

  @type close_result ::
          {:ok, closed :: [String.t()], [failure()]}
          | {:error, term(), [failure()]}

  @doc """
  Close a subscription by ID.

  Sends CLOSE message to all relays that know about this subscription and
  always removes the subscription from `RelayAgent` so closed subscriptions
  are never replayed on reconnect.

  Returns the fan-out contract: `{:ok, closed_relays, failures}`,
  `{:error, "close failed", failures}` when no relay acknowledged, or
  `{:error, :sub_not_found, []}` for an unknown subscription ID.
  """
  @spec close_sub(String.t()) :: close_result()
  def close_sub(sub_id) when is_binary(sub_id) do
    case RelayAgent.get_relays_for_sub(sub_id) do
      [] ->
        {:error, :sub_not_found, []}

      relays ->
        request = Message.close(sub_id) |> Message.serialize()

        fanout(relays, [], "close failed", &Function.identity/1, fn relay_name ->
          # Always remove from RelayAgent even if the relay is currently down
          # or not ready, so a closed subscription is never resurrected on reconnect.
          RelayAgent.delete_subscription(relay_name, sub_id)
          send_to_relay(relay_name, request)
        end)
    end
  end

  @doc """
  Close a connection to a relay by name or pid.
  """
  @spec close_conn(String.t() | pid()) :: :ok | {:error, :not_found}
  def close_conn(relay_name) when is_binary(relay_name) do
    RelayManager.disconnect(relay_name)
  end

  def close_conn(pid) when is_pid(pid), do: DynamicSupervisor.terminate_child(RelayManager, pid)
  def close_conn(_), do: {:error, :not_found}

  @spec subscribe_to_relay(String.t(), String.t(), binary()) ::
          :ok | {:error, atom() | String.t()}
  defp subscribe_to_relay(relay_name, sub_id, payload) when is_binary(sub_id) do
    # Record before writing the REQ. The entry persists even if the write
    # fails (relay down): subscriptions recorded during an outage are
    # replayed automatically once the socket reconnects. Only a genuine
    # relay rejection (CLOSED) or explicit close_sub removes an entry.
    :ok = RelayAgent.put_subscription(relay_name, sub_id, payload)
    send_to_relay(relay_name, payload)
  end

  def sign_event(%Event{} = event, privkey) when is_binary(privkey) do
    Event.sign(event, privkey)
  end

  def sign_event(%Event{} = event, {signer_mod, signer_server})
      when is_atom(signer_mod) and (is_pid(signer_server) or is_atom(signer_server)) do
    signer_mod.sign_event(signer_server, event)
  end

  def sign_event(%Event{} = event, signer_server)
      when is_pid(signer_server) or is_atom(signer_server) do
    NostrEx.Signer.Local.sign_event(signer_server, event)
  end

  def sign_event(%Event{}, signer_or_privkey),
    do:
      {:error,
       "signer must be a binary private key, a signer pid/name, or {SignerModule, server}, got: #{inspect(signer_or_privkey)}"}

  @doc """
  Sign an event with a private key or signer and serialize it as a JSON message.
  """
  @spec sign_and_serialize(Event.t(), signer()) ::
          {:ok, binary(), binary()} | {:error, String.t()}
  def sign_and_serialize(%Event{} = event, signer_or_privkey) do
    case sign_event(event, signer_or_privkey) do
      {:ok, signed_event} ->
        serialized = serialize(signed_event)
        {:ok, signed_event.id, serialized}

      err ->
        err
    end
  end

  def sign_and_serialize(_, _),
    do: {:error, "invalid event provided, must be an %Event{} struct."}

  def serialize(%Event{} = signed_event) do
    signed_event
    |> Message.create_event()
    |> Message.serialize()
  end

  defp serialize_subscription(sub_id, filters) do
    filters
    |> Message.request(sub_id)
    |> Message.serialize()
  end

  @fanout_concurrency 16
  @fanout_timeout 15_000

  # Runs `fun` against every relay concurrently (input order preserved) and
  # folds the outcomes plus any rejected inputs into the shared fan-out
  # contract. `fun` returns :ok or {:error, reason} per relay.
  #
  # Functional timeouts belong to the inner GenServer.call
  # (Socket.send_message, 5s); @fanout_timeout is only a hang-guard ceiling
  # for the tasks and must stay above it.
  #
  # - {:ok, success_value.(delivered_relays), failures}
  # - {:error, :no_relays | fail_reason, failures}
  @spec fanout([String.t()], [failure()], term(), ([String.t()] -> term()), fun()) ::
          {:ok, term(), [failure()]} | {:error, term(), [failure()]}
  defp fanout([], rejected_inputs, _fail_reason, _success_value, _fun) do
    {:error, :no_relays, rejected_inputs}
  end

  defp fanout([single], rejected_inputs, fail_reason, success_value, fun) do
    case run_one(single, fun) do
      {^single, :ok} ->
        {:ok, success_value.([single]), rejected_inputs}

      {^single, reason} ->
        {:error, fail_reason, [{single, reason} | rejected_inputs]}
    end
  end

  defp fanout(targets, rejected_inputs, fail_reason, success_value, fun) do
    outcomes =
      targets
      |> Task.async_stream(&run_one(&1, fun),
        max_concurrency: @fanout_concurrency,
        timeout: @fanout_timeout,
        on_timeout: :kill_task
      )
      |> Enum.zip(targets)
      |> Enum.map(&unwrap/1)

    failures =
      for({relay, outcome} <- outcomes, outcome != :ok, do: {relay, outcome})
      |> Enum.concat(rejected_inputs)

    case for({relay, :ok} <- outcomes, do: relay) do
      [] -> {:error, fail_reason, failures}
      delivered -> {:ok, success_value.(delivered), failures}
    end
  end

  defp run_one(relay, fun) do
    outcome =
      try do
        case fun.(relay) do
          :ok -> :ok
          {:error, reason} -> reason
        end
      rescue
        e -> Exception.message(e)
      catch
        kind, value -> {kind, value}
      end

    {relay, outcome}
  end

  # async_stream rows are in input order, so the zip pairs every target with
  # exactly one outcome - including killed tasks, keeping aggregation total.
  defp unwrap({{:ok, pair}, _relay}), do: pair
  defp unwrap({{:exit, :timeout}, relay}), do: {relay, :fanout_timeout}
  defp unwrap({{:exit, reason}, relay}), do: {relay, {:task_exit, reason}}

  @spec get_relays(nil | :all | String.t() | [String.t()]) :: {[String.t()], [failure()]}
  defp get_relays(nil), do: get_relays(:all)
  defp get_relays(:all), do: {RelayManager.registered_names(), []}

  # Unknown or disconnected entries are returned as rejected inputs instead
  # of being silently dropped.
  defp get_relays(input) do
    input
    |> List.wrap()
    |> Enum.reduce({[], []}, fn relay, {names, bad} ->
      case normalize(relay) do
        {:ok, name} -> {[name | names], bad}
        {:error, _reason} -> {names, [{relay, :not_connected} | bad]}
      end
    end)
    |> then(fn {names, bad} -> {Enum.reverse(names), Enum.reverse(bad)} end)
  end

  @spec normalize(relay :: term()) :: {:ok, String.t()} | {:error, :not_connected}
  defp normalize(relay) when is_binary(relay) do
    case RelayManager.lookup(relay) do
      {:ok, _pid} ->
        {:ok, relay}

      {:error, :not_found} ->
        case URI.parse(relay) do
          %URI{host: host} when is_binary(host) and host != "" ->
            name = Utils.name_from_host(host)

            case RelayManager.lookup(name) do
              {:ok, _pid} -> {:ok, name}
              {:error, :not_found} -> {:error, :not_connected}
            end

          _ ->
            {:error, :not_connected}
        end
    end
  end

  defp normalize(_relay), do: {:error, :not_connected}
end
