defmodule Kepler.Source.ReportTest do
  use Kepler.Case, async: false

  import ExUnit.CaptureLog

  alias Kepler.Event
  alias Kepler.Source.Report

  defmodule Crasher do
    @moduledoc false
    use GenServer

    def start(opts \\ []), do: GenServer.start(__MODULE__, opts)

    @impl GenServer
    def init(opts) do
      Logger.metadata(Keyword.get(opts, :metadata, []))
      {:ok, Keyword.get(opts, :state, %{seeded: true})}
    end

    @impl GenServer
    def handle_cast(:boom, _state), do: raise("kaboom")
    def handle_cast(:quit, _state), do: exit(:deliberate)
  end

  defmodule Watches do
    @moduledoc false
    use Kepler

    watch :process_crash do
      source(crash_report: :any)
      enrich([:pid, :process_state, :last_message, :reason, :stacktrace, :request_context])
      severity(:error)
      fire(immediately)
    end
  end

  defmodule Everything do
    @moduledoc false
    use Kepler

    watch :any_crash do
      source(crash_report: :any)
      fire(immediately)
    end
  end

  # Crashes it, waits for the process to actually be gone, and keeps the crash
  # report out of the test output.
  defp crash!(pid, message \\ :boom) do
    ref = Process.monitor(pid)

    capture_log(fn ->
      GenServer.cast(pid, message)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 2_000
      # The report is logged from the dying process, so give it a moment to
      # travel through :logger, the poller, and the delivery task.
      Process.sleep(100)
    end)
  end

  defp fired(name, timeout \\ 1_000) do
    assert_receive {:kepler_event, %Event{watch: ^name} = event}, timeout
    event
  end

  describe "crash reports" do
    setup do
      start_kepler!(watches: Watches)
      :ok
    end

    test "fire when a GenServer dies" do
      {:ok, pid} = Crasher.start()
      crash!(pid)

      event = fired(:process_crash)

      assert event.severity == :error
      assert event.state == :firing
      assert event.context.tier == 0
      assert event.context.source == %{type: :crash_report, report: :any}
    end

    test "carry the dying process's state and last message" do
      {:ok, pid} = Crasher.start(state: %{orders: [1, 2, 3]})
      crash!(pid)

      enriched = fired(:process_crash).context.enriched

      assert enriched.process_state == %{orders: [1, 2, 3]}
      assert enriched.last_message == {:"$gen_cast", :boom}
      assert enriched.pid == pid
    end

    test "separate the reason from the stacktrace" do
      {:ok, pid} = Crasher.start()
      crash!(pid)

      enriched = fired(:process_crash).context.enriched

      assert %RuntimeError{message: "kaboom"} = enriched.reason
      assert [{Crasher, :handle_cast, 2, _location} | _rest] = enriched.stacktrace
    end

    test "handle an exit that carries no exception" do
      {:ok, pid} = Crasher.start()
      crash!(pid, :quit)

      assert fired(:process_crash).context.enriched.reason == :deliberate
    end

    test "carry request context from the crashing process's Logger metadata" do
      {:ok, pid} = Crasher.start(metadata: [request_id: "req-42", user_id: 7])
      crash!(pid)

      context = fired(:process_crash).context.enriched.request_context

      assert context.request_id == "req-42"
      assert context.user_id == 7
    end

    test "omit a field the report had nothing for, rather than nulling it" do
      {:ok, pid} = Crasher.start()
      crash!(pid)

      # Nothing called Logger.metadata/1, so there is no request context to
      # report — and an absent key says that more honestly than a null.
      refute Map.has_key?(fired(:process_crash).context.enriched, :request_context)
    end

    test "leave Logger's own bookkeeping out of the request context" do
      {:ok, pid} = Crasher.start(metadata: [request_id: "req-1"])
      crash!(pid)

      context = fired(:process_crash).context.enriched.request_context

      assert Map.keys(context) == [:request_id]
      refute Map.has_key?(context, :crash_reason)
      refute Map.has_key?(context, :pid)
    end

    test "fire once per crash, not once per report OTP produced" do
      {:ok, pid} = Crasher.start()
      crash!(pid)

      fired(:process_crash)
      refute_receive {:kepler_event, %Event{watch: :process_crash}}, 200
    end

    test "fire again for a different process" do
      {:ok, first} = Crasher.start()
      {:ok, second} = Crasher.start()

      crash!(first)
      crash!(second)

      assert fired(:process_crash).context.enriched.pid == first
      assert fired(:process_crash).context.enriched.pid == second
    end

    test "carry only the fields the watch asked for" do
      {:ok, pid} = Crasher.start(metadata: [request_id: "req-1"])
      crash!(pid)

      keys = fired(:process_crash).context.enriched |> Map.keys() |> Enum.sort()

      assert keys == [:last_message, :pid, :process_state, :reason, :request_context, :stacktrace]
    end
  end

  describe "without an enrich list" do
    setup do
      start_kepler!(watches: Everything)
      :ok
    end

    test "everything the report carried is included" do
      {:ok, pid} = Crasher.start()
      crash!(pid)

      enriched = fired(:any_crash).context.enriched

      assert Map.has_key?(enriched, :process_state)
      assert Map.has_key?(enriched, :reason)
    end
  end

  describe "install/1" do
    test "does nothing when no watch asked for reports" do
      start_kepler!(watches: [])

      refute Enum.any?(:logger.get_handler_ids(), &(&1 == :kepler_reports))
    end

    test "removes its handler on shutdown" do
      start_kepler!(watches: Watches)
      assert :kepler_reports in :logger.get_handler_ids()

      stop_supervised!(Kepler.Supervisor)

      refute :kepler_reports in :logger.get_handler_ids()
    end
  end

  describe "sasl_reports?/0" do
    test "reports whether supervisor and proc_lib reports reach handlers at all" do
      assert is_boolean(Report.sasl_reports?())
    end
  end

  describe "labels_for_source/1" do
    test "maps a source to the report labels it cares about" do
      assert {:proc_lib, :crash} in Report.labels_for_source({:crash_report, :any})
      assert {:gen_server, :terminate} in Report.labels_for_source({:crash_report, :any})

      assert Report.labels_for_source({:supervisor_report, :child_terminated}) ==
               [{:supervisor, :child_terminated}]

      assert Report.labels_for_source({:vm, :memory}) == []
    end
  end
end
