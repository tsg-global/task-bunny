defmodule TaskBunny.Consumer do
  # Handles consumer concerns.
  #
  # This module is private to TaskBunny and should not be accessed directly.
  #
  @moduledoc false
  require Logger

  @doc """
  Opens a channel and start consuming messages for the queue.
  """
  @spec consume(AMQP.Connection.t(), String.t(), integer) ::
          {:ok, AMQP.Channel.t(), String.t()} | {:error, any}
  def consume(connection, queue, concurrency) do
    with {:ok, channel} <- AMQP.Channel.open(connection),
         :ok <- AMQP.Basic.qos(channel, prefetch_count: concurrency),
         {:ok, consumer_tag} <- AMQP.Basic.consume(channel, queue) do
      {:ok, channel, consumer_tag}
    else
      error ->
        Logger.warning("""
        TaskBunny.Consumer: start consumer for #{queue}.
        Detail: #{inspect(error)}"
        """)

        {:error, error}
    end
  end

  @doc """
  Cancel the consumer to stop receiving messages.
  """
  @spec cancel(AMQP.Channel.t(), String.t()) :: {:ok, String.t()}
  def cancel(channel, consumer_tag) do
    AMQP.Basic.cancel(channel, consumer_tag)
  end

  @doc """
  Closes the channel, which may already be dead.
  """
  @spec close(AMQP.Channel.t()) :: :ok
  def close(channel) do
    AMQP.Channel.close(channel)
    :ok
  catch
    :exit, _reason -> :ok
  end

  @doc """
  Acknowledges to the message.

  Does nothing when the channel is dead: RabbitMQ queues the message again and the
  worker, which monitors the channel, replaces it.
  """
  @spec ack(AMQP.Channel.t(), map, boolean) :: :ok
  def ack(channel, %{delivery_tag: tag}, succeeded) do
    if succeeded do
      AMQP.Basic.ack(channel, tag)
    else
      # You have to set false to requeue option to be dead lettered
      AMQP.Basic.nack(channel, tag, requeue: false)
    end
  catch
    :exit, reason ->
      Logger.warning(
        "TaskBunny.Consumer: could not acknowledge, the channel is dead: #{inspect(reason)}"
      )

      :ok
  end
end
