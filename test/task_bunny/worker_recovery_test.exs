defmodule TaskBunny.WorkerRecoveryTest do
  use ExUnit.Case, async: false
  import TaskBunny.QueueTestHelper
  alias TaskBunny.{Connection, JobTestHelper, Message, Publisher, Queue, Worker}
  alias JobTestHelper.{TestJob, Tracer}

  @queue "task_bunny.worker_recovery_test"
  @rejected @queue <> ".rejected"

  defmodule Backend do
    use TaskBunny.FailureBackend

    def report_job_error(error), do: send(:recovery_test, {:reported, error})
  end

  setup do
    clean(Queue.queue_with_subqueues(@queue))
    JobTestHelper.setup()
    # The previous test may have closed it
    wait_until(fn -> match?({:ok, _}, Connection.get_connection()) end)

    Process.register(self(), :recovery_test)
    Application.put_env(:task_bunny, :failure_backend, Backend)

    on_exit(fn ->
      Application.delete_env(:task_bunny, :failure_backend)
      JobTestHelper.teardown()
    end)
  end

  # The worker runs outside TaskBunny's supervisor and must not be restarted
  defp start_worker(mode) do
    pid = start_supervised!({Worker, queue: @queue, mode: mode}, restart: :temporary)
    wait_until(fn -> consuming?(pid) end)
    pid
  end

  defp consuming?(pid), do: GenServer.call(pid, :status).consuming

  defp wait_until(fun, attempts \\ 500) do
    cond do
      fun.() -> :ok
      attempts == 0 -> flunk("condition not met in time")
      true -> Process.sleep(10) && wait_until(fun, attempts - 1)
    end
  end

  defp calls(function, payload),
    do: Enum.count(:meck.history(Tracer), &match?({_, {_, ^function, [^payload]}, _}, &1))

  defp publish_rejected(payload),
    do: :ok = Publisher.publish(:default, @rejected, Message.encode!(TestJob, payload))

  # Killing the channel process would take the whole connection down with it
  defp close_channel(channel), do: :ok = AMQP.Channel.close(channel)

  # Closing the consumer's channel queues an unacknowledged message again
  defp assert_empty_after_stop(queue) do
    :ok = stop_supervised(worker_id())
    Process.sleep(100)
    assert Queue.state(:default, queue).message_count == 0
  end

  defp worker_id, do: Worker.child_spec(queue: @queue, mode: :rejected).id

  describe "rejected mode" do
    test "invokes reject once and removes the message" do
      start_worker(:rejected)
      publish_rejected(%{"id" => 1})

      wait_until(fn -> calls(:rejected, %{"id" => 1}) > 0 end)
      Process.sleep(100)

      assert calls(:rejected, %{"id" => 1}) == 1
      assert calls(:performed, %{"id" => 1}) == 0
      refute_received {:reported, _}
      assert_empty_after_stop(@rejected)
    end

    test "reports a failed callback, removes the message and keeps consuming" do
      pid = start_worker(:rejected)
      publish_rejected(%{"raise_on_reject" => true})

      assert_receive {:reported, error}, 2_000
      assert %{queue: @rejected, reject: true, error_type: :exception, job: TestJob} = error

      publish_rejected(%{"id" => 2})
      wait_until(fn -> calls(:rejected, %{"id" => 2}) == 1 end)
      assert Process.alive?(pid)
      assert calls(:rejected, %{"raise_on_reject" => true}) == 1
      assert_empty_after_stop(@rejected)
    end

    test "reports and removes a message that can't be decoded" do
      start_worker(:rejected)
      :ok = Publisher.publish(:default, @rejected, "}")

      assert_receive {:reported, %{queue: @rejected, raw_body: "}", job: nil}}, 2_000
      assert_empty_after_stop(@rejected)
    end

    test "handles what the job worker rejects, next to it in one supervisor" do
      workers = [{Worker, queue: @queue}, {Worker, queue: @queue, mode: :rejected}]

      sup =
        start_supervised!(%{
          id: :sup,
          start: {Supervisor, :start_link, [workers, [strategy: :one_for_one]]}
        })

      for {_id, pid, _, _} <- Supervisor.which_children(sup),
          do: wait_until(fn -> consuming?(pid) end)

      TestJob.enqueue(%{"reject" => true}, queue: @queue)
      wait_until(fn -> calls(:rejected, %{"reject" => true}) == 1 end)
    end
  end

  describe "recovery without a restart" do
    for mode <- [:perform, :rejected] do
      test "#{mode}: the connection is lost" do
        assert_recovers(unquote(mode), fn _pid ->
          AMQP.Connection.close(Connection.get_connection!())
        end)
      end

      test "#{mode}: only the channel dies" do
        assert_recovers(unquote(mode), fn pid ->
          close_channel(:sys.get_state(pid).channel)
        end)
      end

      test "#{mode}: RabbitMQ cancels the consumer" do
        assert_recovers(unquote(mode), fn _pid ->
          {:ok, channel} = open_channel()
          Enum.each([@queue, @rejected], &AMQP.Queue.delete(channel, &1))
          AMQP.Channel.close(channel)
        end)
      end
    end

    defp assert_recovers(mode, break) do
      pid = start_worker(mode)
      break.(pid)
      wait_until(fn -> not consuming?(pid) end)
      wait_until(fn -> consuming?(pid) end)

      {function, publish} =
        case mode do
          :perform -> {:performed, &TestJob.enqueue(&1, queue: @queue)}
          :rejected -> {:rejected, &publish_rejected/1}
        end

      publish.(%{"after" => "recovery"})
      wait_until(fn -> calls(function, %{"after" => "recovery"}) == 1 end)
    end

    test "a job that outlives its channel doesn't acknowledge another message" do
      pid = start_worker(:perform)
      payload = %{"sleep" => 1_500}
      TestJob.enqueue(payload, queue: @queue)
      wait_until(fn -> calls(:performed, payload) == 1 end)

      close_channel(:sys.get_state(pid).channel)

      # Runs again, and is acknowledged only when the second run finishes
      wait_until(fn -> calls(:performed, payload) == 2 end)
      Process.sleep(900)
      assert %{runners: 1, stats: %{succeeded: 0}} = GenServer.call(pid, :status)

      wait_until(fn -> GenServer.call(pid, :status).stats.succeeded == 1 end)
      assert %{runners: 0} = GenServer.call(pid, :status)
      assert calls(:performed, payload) == 2
    end

    test "a halted worker doesn't start consuming again" do
      pid = start_worker(:perform)
      channel = :sys.get_state(pid).channel
      Worker.stop_consumer(pid)
      wait_until(fn -> not consuming?(pid) end)

      close_channel(channel)
      Process.sleep(1_500)

      refute consuming?(pid)
      assert Process.alive?(pid)
    end
  end
end
