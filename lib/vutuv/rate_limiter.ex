defmodule Vutuv.RateLimiter do
  @moduledoc """
  A small in-memory fixed-window rate limiter backed by ETS.

  It throttles the PIN flows' email-entry and PIN-entry steps per IP and per
  email (issue #759 C.3), on top of the per-PIN 3-attempt lockout. Each counter
  lives in one shared ETS table keyed by `{caller_key, window}`, where the window
  index rolls over every `window_ms`; a fresh window starts a fresh count. A
  periodic sweep drops buckets whose window has passed so the table stays bounded.

  This is a process-local limiter (one node). It is good enough for the abuse and
  enumeration mitigation the issue asks for; it is not a distributed quota.
  """

  use GenServer

  @table __MODULE__
  @sweep_interval :timer.minutes(5)

  # ── Public API ──

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Records one hit for `key` and returns `:ok` while at or under `limit` within
  the current `window_ms` window, or `{:error, :rate_limited}` once the limit is
  exceeded. Creating the table lazily means callers work even if the limiter
  process has not been started (e.g. some unit tests).
  """
  def hit(key, limit, window_ms) do
    case hit_remaining(key, limit, window_ms) do
      {:ok, _remaining} -> :ok
      {:error, :rate_limited} -> {:error, :rate_limited}
    end
  end

  @doc """
  Like `hit/3`, but returns `{:ok, remaining}` so callers can expose the
  budget (the API's `X-RateLimit-Remaining` header).
  """
  def hit_remaining(key, limit, window_ms)
      when is_integer(limit) and limit > 0 and is_integer(window_ms) and window_ms > 0 do
    now = System.system_time(:millisecond)
    window = div(now, window_ms)
    window_end = (window + 1) * window_ms
    bucket = {key, window}

    count = count_hit(bucket, window_end)

    if count <= limit, do: {:ok, limit - count}, else: {:error, :rate_limited}
  end

  @doc """
  Reads the current hit count for `key` in the active `window_ms` window
  **without** recording a hit (0 when the window holds none). Lets a caller
  surface how much of a budget has been spent — e.g. an admin viewing a
  member's cold-outreach counter — without moving the counter.
  """
  def peek(key, window_ms) when is_integer(window_ms) and window_ms > 0 do
    now = System.system_time(:millisecond)
    window = div(now, window_ms)

    case :ets.lookup(@table, {key, window}) do
      [{_bucket, count, _window_end}] -> count
      [] -> 0
    end
  rescue
    # A table that is not there holds no buckets, so the answer is 0 either
    # way. No retry to make: build it for the next caller and say 0.
    ArgumentError ->
      ensure_table()
      0
  end

  @doc """
  Takes back one hit recorded in the current window, for a budget that is meant
  to count failures but has to be spent *before* the outcome is known (otherwise
  parallel requests all pass the check first). Never goes below zero, and does
  nothing when the window holds no bucket.
  """
  def refund(key, window_ms) when is_integer(window_ms) and window_ms > 0 do
    window = div(System.system_time(:millisecond), window_ms)
    :ets.update_counter(@table, {key, window}, {2, -1, 0, 0})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc false
  # Test helper: forget every recorded hit.
  def reset do
    ensure_table()
    :ets.delete_all_objects(@table)
    :ok
  end

  # ── GenServer ──

  @impl true
  def init(_opts) do
    ensure_table()
    schedule_sweep()
    {:ok, %{}}
  end

  @impl true
  def handle_info(:sweep, state) do
    sweep()
    schedule_sweep()
    {:noreply, state}
  end

  # ── Internals ──

  # `init/1` creates the table and `Vutuv.RateLimiter` is an unconditional
  # supervised child, so in a running app it always exists — probing first only
  # spends an `:ets.whereis/1` on every rate-limited request, and
  # `VutuvWeb.RateLimit.check/4` alone asks two to three times per login. Go
  # straight at the table instead and pay for the missing one where it actually
  # happens: a unit test calling `hit/3` with nothing supervised. Every other
  # ETS owner here (`Vutuv.SocialFeed.Cache`, `VutuvWeb.Live.MountHandoff`, the
  # three top-N caches) already reads this way; this module was the last one
  # probing.
  #
  # Those five may fail soft, because a missed cache entry costs one slower
  # render. An uncounted hit does not, so this one heals and retries. The retry
  # is deliberately **one-shot** and sits outside the `rescue`, so a badarg the
  # missing table cannot explain — a malformed counter spec — raises from the
  # retry instead of looping.
  defp count_hit(bucket, window_end) do
    :ets.update_counter(@table, bucket, {2, 1}, {bucket, 0, window_end})
  rescue
    ArgumentError ->
      ensure_table()
      :ets.update_counter(@table, bucket, {2, 1}, {bucket, 0, window_end})
  end

  defp ensure_table do
    case :ets.whereis(@table) do
      :undefined ->
        try do
          :ets.new(@table, [
            :named_table,
            :public,
            :set,
            read_concurrency: true,
            write_concurrency: true
          ])
        rescue
          # Lost a race with another process creating the table; that is fine.
          ArgumentError -> @table
        end

      _tid ->
        @table
    end
  end

  defp sweep do
    now = System.system_time(:millisecond)
    # Drop every bucket whose window has already ended.
    :ets.select_delete(@table, [{{:_, :_, :"$1"}, [{:<, :"$1", now}], [true]}])
  end

  defp schedule_sweep do
    Process.send_after(self(), :sweep, @sweep_interval)
  end
end
