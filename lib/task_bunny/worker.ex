defmodule TaskBunny.Worker do
  @moduledoc """
  A GenServer that listens a queue and consumes messages.

  You don't have to call or start worker explicity.
  TaskBunny loads config and starts workers automatically for you.

  ## Rejected jobs

  A worker started with `mode: :rejected` consumes the `.rejected` sub queue and
  invokes `c:TaskBunny.Job.reject/1` instead of `perform/1`. TaskBunny doesn't
  start it for you. Add it to your own supervision tree, after everything the
  callbacks need (a database, for example):

      {TaskBunny.Worker, queue: "jobs.default", mode: :rejected, concurrency: 1}

  A rejected job gets one attempt. If the callback fails, the failure is reported
  to the failure backends and the message is removed from the queue.

  ## Connection loss

  AMQP channels are not linked to the process that opens them, so the worker
  monitors its channel and the `TaskBunny.Connection` process. When either dies,
  or RabbitMQ cancels the consumer, the worker subscribes again and keeps trying
  until it consumes. It does so without crashing, so a long outage doesn't exceed
  the restart limit of whichever supervisor it runs under.

  """

  use GenServer
  require Logger

  alias TaskBunny.{
    Connection,
    Consumer,
    JobError,
    JobRunner,
    Queue,
    Publisher,
    Worker,
    Message,
    FailureBackend
  }

  @typedoc """
  Struct that represents a state of the worker GenServer.
  """
  @type t :: %__MODULE__{
          queue: String.t(),
          mode: :perform | :rejected,
          host: atom,
          concurrency: integer,
          channel: AMQP.Channel.t() | nil,
          consumer_tag: String.t() | nil,
          monitors: [reference],
          reconnect_timer: reference | nil,
          halted: boolean,
          runners: integer,
          job_stats: %{
            failed: integer,
            succeeded: integer,
            rejected: integer
          }
        }

  defstruct queue: nil,
            mode: :perform,
            host: :default,
            concurrency: 1,
            channel: nil,
            consumer_tag: nil,
            monitors: [],
            reconnect_timer: nil,
            halted: false,
            runners: 0,
            job_stats: %{
              failed: 0,
              succeeded: 0,
              rejected: 0
            }

  @reconnect_interval 1_000

  @doc false
  @spec child_spec(list | t) :: Supervisor.child_spec()
  def child_spec(config) do
    # Unique per consumed queue, so one supervisor can hold several workers
    %{
      id: {__MODULE__, config |> build_state() |> consumed_queue()},
      start: {__MODULE__, :start_link, [config]}
    }
  end

  # Starts a worker for a job with the given config options.
  @doc false
  @spec start_link(list) :: GenServer.on_start()
  def start_link(config) when is_list(config), do: config |> build_state() |> start_link()

  # Starts a worker given a worker's state
  @doc false
  @spec start_link(t) :: GenServer.on_start()
  def start_link(state = %Worker{}) do
    GenServer.start_link(__MODULE__, state, name: pname(consumed_queue(state)))
  end

  @spec build_state(list | t) :: t
  defp build_state(state = %Worker{}), do: state

  defp build_state(config) do
    %Worker{
      host: config[:host] || :default,
      queue: config[:queue],
      mode: config[:mode] || :perform,
      concurrency: config[:concurrency] || 1
    }
  end

  # Initialises GenServer. Send a request for RabbitMQ connection
  @doc false
  @spec init(t) :: {:ok, t} | {:stop, :connection_not_ready}
  def init(state = %Worker{}) do
    Logger.info(log_msg("initializing", state))

    Process.flag(:trap_exit, true)

    case subscribe(state) do
      {:ok, state} -> {:ok, state}
      # TaskBunny is restarting its connection
      {:error, :no_connection_process} -> {:ok, reconnect(state, :no_connection_process)}
      _ -> {:stop, :connection_not_ready}
    end
  end

  # Closes the AMQP Channel, when the worker exit is captured.
  @doc false
  @spec terminate(any, TaskBunny.Worker.t()) :: :normal
  def terminate(_reason, state) do
    Logger.info(log_msg("terminating", state))
    disconnect(state)

    :normal
  end

  @doc """
  Stops consuming messages from queue.
  Note this doesn't terminate the process and the jobs currently running will continue so.
  """
  @spec stop_consumer(pid) :: :ok
  def stop_consumer(pid) do
    if Process.alive?(pid), do: send(pid, {:stop_consumer})

    :ok
  end

  @doc false
  @spec handle_info(any, t) :: {:noreply, t} | {:stop, reason :: term, t}
  def handle_info(message, state)

  def handle_info({:stop_consumer}, state = %Worker{}) do
    if state.channel && state.consumer_tag do
      Logger.info(log_msg("stop consuming", state))
      Consumer.cancel(state.channel, state.consumer_tag)
      {:noreply, %{state | consumer_tag: nil, halted: true}}
    else
      Logger.info(log_msg("received :stop_consumer but already stopped", state))
      {:noreply, %{state | halted: true}}
    end
  end

  # Called when connection to RabbitMQ was established.
  # Start consumer loop
  def handle_info({:connected, _connection}, state = %Worker{halted: true}) do
    {:noreply, state}
  end

  def handle_info({:connected, connection}, state = %Worker{}) do
    case consume(connection, state) do
      {:ok, channel, consumer_tag} ->
        Logger.info(log_msg("start consuming", state))
        monitors = [Process.monitor(channel.pid) | state.monitors]

        {:noreply, %{state | channel: channel, consumer_tag: consumer_tag, monitors: monitors}}

      {:error, error} ->
        {:noreply, reconnect(state, {:failed_to_consume, error})}
    end
  end

  # The channel or the TaskBunny.Connection process died.
  def handle_info({:DOWN, ref, :process, _pid, reason}, state = %Worker{}) do
    if ref in state.monitors do
      {:noreply, reconnect(state, reason)}
    else
      {:noreply, state}
    end
  end

  # RabbitMQ cancelled the consumer, e.g. because the queue was deleted.
  def handle_info(
        {:basic_cancel, %{consumer_tag: tag}},
        state = %Worker{consumer_tag: tag}
      ) do
    {:noreply, reconnect(state, :consumer_cancelled)}
  end

  def handle_info(:reconnect, state = %Worker{halted: true}), do: {:noreply, state}

  def handle_info(:reconnect, state = %Worker{}) do
    state = %{state | reconnect_timer: nil}

    case subscribe(state) do
      {:ok, state} -> {:noreply, state}
      {:error, error} -> {:noreply, reconnect(state, error)}
    end
  end

  # Called when message was delivered from RabbitMQ.
  # Invokes a job here.
  #
  # A delivery sent through a channel that is gone can't be acknowledged. RabbitMQ
  # delivers it again.
  def handle_info({:basic_deliver, _body, _meta}, state = %Worker{channel: nil}) do
    {:noreply, state}
  end

  def handle_info(
        {:basic_deliver, _body, %{consumer_tag: tag}},
        state = %Worker{consumer_tag: current}
      )
      when current != nil and tag != current do
    {:noreply, state}
  end

  def handle_info({:basic_deliver, body, meta}, state) do
    case Message.decode(body) do
      {:ok, decoded} ->
        Logger.debug(log_msg("basic_deliver", state, body: body))

        JobRunner.invoke(
          decoded["job"],
          decoded["payload"],
          {body, meta, state.channel},
          callback(state)
        )

        {:noreply, %{state | runners: state.runners + 1}}

      error ->
        Logger.error(log_msg("basic_deliver invalid body", state, body: body, error: error))

        reject_invalid_message(state, body, meta, error)

        # Needs state.runners + 1, because reject_payload does state.runners - 1
        state = %{state | runners: state.runners + 1}
        {:noreply, update_job_stats(state, :rejected)}
    end
  end

  # Called when job was done.
  # Acknowledge to RabbitMQ.
  def handle_info({:job_finished, result, {body, meta, channel}}, state = %{channel: channel}) do
    Logger.debug(log_msg("job_finished", state, body: body, meta: meta))

    case succeeded?(result) do
      true ->
        Consumer.ack(state.channel, meta, true)

        {:noreply, update_job_stats(state, :succeeded)}

      false ->
        handle_failed_job(state, body, meta, result)
    end
  end

  # The job was delivered through a channel that is gone. Its delivery tag means
  # nothing on the current one, where it could acknowledge another message.
  # RabbitMQ has already queued the message again, so don't retry or reject it either.
  def handle_info({:job_finished, _result, {body, _meta, _channel}}, state) do
    Logger.warning(
      log_msg("job finished after its channel was lost, it will run again", state, body: body)
    )

    {:noreply, %{state | runners: state.runners - 1}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  # Retreive worker status
  @spec handle_call(atom, {pid, any}, any) :: {:reply, map, t}
  def handle_call(:status, _from, state) do
    channel =
      case state.channel do
        nil -> false
        _channel -> "#{consumed_queue(state)} (#{state.consumer_tag})"
      end

    status = %TaskBunny.Status.Worker{
      queue: consumed_queue(state),
      runners: state.runners,
      channel: channel,
      stats: state.job_stats,
      consuming: !is_nil(state.consumer_tag)
    }

    {:reply, status, state}
  end

  defp consumed_queue(%{mode: :rejected, queue: queue}), do: Queue.rejected_queue(queue)
  defp consumed_queue(%{queue: queue}), do: queue

  defp callback(%{mode: :rejected}), do: :reject
  defp callback(_state), do: :perform

  # The Connection process is monitored before it's asked for a connection, because
  # it forgets its subscribers when it dies.
  defp subscribe(state) do
    monitors =
      case Connection.whereis(state.host) do
        nil -> []
        pid -> [Process.monitor(pid)]
      end

    case Connection.subscribe_connection(state.host, self()) do
      :ok ->
        {:ok, %{state | monitors: monitors}}

      error ->
        Enum.each(monitors, &Process.demonitor(&1, [:flush]))
        error
    end
  end

  defp consume(connection, state) do
    Queue.declare_with_subqueues(connection, state.queue)
    Consumer.consume(connection, consumed_queue(state), state.concurrency)
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end

  defp reconnect(state = %Worker{halted: true}, _reason), do: disconnect(state)

  defp reconnect(state, reason) do
    Logger.warning(
      log_msg("not consuming, trying again in #{@reconnect_interval} ms", state, reason: reason)
    )

    state = disconnect(state)
    %{state | reconnect_timer: Process.send_after(self(), :reconnect, @reconnect_interval)}
  end

  # Closing the channel makes RabbitMQ queue its unacknowledged messages again.
  defp disconnect(state) do
    Enum.each(state.monitors, &Process.demonitor(&1, [:flush]))
    if state.reconnect_timer, do: Process.cancel_timer(state.reconnect_timer)
    if state.channel, do: Consumer.close(state.channel)

    %{state | channel: nil, consumer_tag: nil, monitors: [], reconnect_timer: nil}
  end

  @spec pname(String.t()) :: atom
  defp pname(queue) do
    String.to_atom("TaskBunny.Worker.#{queue}")
  end

  @spec update_job_stats(Worker.t(), :succeeded | :failed | :rejected) :: Worker.t()
  defp update_job_stats(state, success) do
    stats =
      case success do
        :succeeded -> %{state.job_stats | succeeded: state.job_stats.succeeded + 1}
        :failed -> %{state.job_stats | failed: state.job_stats.failed + 1}
        :rejected -> %{state.job_stats | rejected: state.job_stats.rejected + 1}
      end

    %{state | runners: state.runners - 1, job_stats: stats}
  end

  defp succeeded?(:ok), do: true
  defp succeeded?({:ok, _}), do: true
  defp succeeded?(_), do: false

  # A rejected job isn't retried
  defp handle_failed_job(state = %{mode: :rejected}, body, meta, {:error, job_error}) do
    report_rejected_failure(state, body, meta, job_error)
    Consumer.ack(state.channel, meta, true)

    {:noreply, update_job_stats(state, :failed)}
  end

  defp handle_failed_job(state, body, meta, {:error, job_error}) do
    {:ok, decoded} = Message.decode(body)
    failed_count = Message.failed_count(decoded) + 1
    job = decoded["job"]

    job_error =
      Map.merge(job_error, %{
        raw_body: body,
        meta: meta,
        failed_count: failed_count,
        queue: state.queue,
        concurrency: state.concurrency,
        pid: self(),
        reject: failed_count > job.max_retry()
      })

    new_body = Message.add_error_log(body, job_error)

    FailureBackend.report_job_error(job_error)

    if reject?(job, failed_count, job_error) do
      reject_message(state, new_body, meta)
      {:noreply, update_job_stats(state, :rejected)}
    else
      retry_message(job, state, new_body, meta, failed_count)
      {:noreply, update_job_stats(state, :failed)}
    end
  end

  defp reject?(_, _, %{return_value: :reject}), do: true
  defp reject?(_, _, %{return_value: {:reject, _}}), do: true
  defp reject?(job, failed_count, _), do: failed_count > job.max_retry()

  @spec retry_message(atom, Worker.t(), any, any, integer) :: :ok
  defp retry_message(job, state, body, meta, failed_count) do
    retry_queue = Queue.retry_queue(state.queue)

    options = [
      expiration: "#{job.retry_interval(failed_count)}"
    ]

    Publisher.publish(state.host, retry_queue, body, options)

    Consumer.ack(state.channel, meta, true)
    :ok
  end

  # It's already in the rejected queue, so publishing it there would loop
  defp reject_invalid_message(state = %{mode: :rejected}, body, meta, error) do
    report_rejected_failure(state, body, meta, %JobError{reason: error})
    Consumer.ack(state.channel, meta, true)
  end

  defp reject_invalid_message(state, body, meta, _error), do: reject_message(state, body, meta)

  defp report_rejected_failure(state, body, meta, job_error) do
    FailureBackend.report_job_error(%{
      job_error
      | raw_body: body,
        meta: meta,
        queue: consumed_queue(state),
        concurrency: state.concurrency,
        pid: self(),
        reject: true
    })
  end

  @spec reject_message(Worker.t(), any, any) :: :ok
  defp reject_message(state, body, meta) do
    rejected_queue = Queue.rejected_queue(state.queue)
    Publisher.publish(state.host, rejected_queue, body)

    Consumer.ack(state.channel, meta, true)
    :ok
  end

  defp log_msg(message, state, additional \\ nil) do
    message =
      "TaskBunny.Worker: #{message}. Queue: #{consumed_queue(state)}. Concurrency: #{state.concurrency}. PID: #{inspect(self())}."

    if additional do
      "#{message} #{inspect(additional)}"
    else
      message
    end
  end
end
