defmodule Badger.Poller.Dispatcher do
  @moduledoc """
  Serialised callback dispatch for `Badger.Poller`.

  Every lifecycle callback the Poller emits is cast here and executed
  one-at-a-time, in emission order. Two properties this buys:

  - **Bounded fan-out** — a deposit flood (e.g. dust spam to a watched
    address) produces a queue, not a task storm into the consumer's
    write path. The Poller never blocks; consumers never get hammered.
  - **Ordering** — callbacks run in the order the Poller emitted them,
    so documented sequences (e.g. `on_reorg` always precedes
    `on_unconfirmed`) hold by construction. Pre-dispatcher, concurrent
    tasks made that ordering racy.

  Callback exceptions are caught and logged so a broken consumer
  callback can never take the dispatcher (or the Poller) down. Callbacks
  should be fast — a slow callback delays subsequent events; heavy work
  belongs in the consumer's own tasks.
  """

  use GenServer

  require Logger

  @doc false
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts)
  end

  @doc "Enqueue a callback for serial execution. Always returns :ok immediately."
  @spec dispatch(GenServer.server(), (map() -> any()), map()) :: :ok
  def dispatch(server, callback, payload) when is_function(callback, 1) do
    GenServer.cast(server, {:dispatch, callback, payload})
  end

  @doc "Test seam: returns after every previously dispatched callback has run."
  @spec sync(GenServer.server()) :: :ok
  def sync(server), do: GenServer.call(server, :sync)

  @impl GenServer
  def init(_opts), do: {:ok, %{}}

  @impl GenServer
  def handle_cast({:dispatch, callback, payload}, state) do
    try do
      callback.(payload)
    catch
      kind, reason ->
        Logger.error("Poller.Dispatcher: callback failed (#{kind}): #{inspect(reason)}")
    end

    {:noreply, state}
  end

  @impl GenServer
  def handle_call(:sync, _from, state), do: {:reply, :ok, state}
end
