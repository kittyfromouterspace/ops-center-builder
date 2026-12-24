defmodule BuildAgent.CronFileTest do
  @moduledoc """
  B-43: `.opscenter/cron.yml` is validated strictly at build time, so a bad
  file fails the build instead of an apply, and ships normalised.
  """
  use ExUnit.Case, async: true

  alias BuildAgent.CronFile

  @valid """
  timezone: Europe/Rome
  jobs:
    - name: cleanup-pending
      schedule: "*/10 * * * *"
      http: { path: /api/cron/cleanup-pending, method: POST }
      timeout: 60s
      secret_env: CRON_SECRET
    - name: nightly-report
      schedule: "@daily"
      timezone: Etc/UTC
      http: { path: "/api/cron/report?scope=all" }
      timeout: 5m
      overlap: allow
      catch_up: latest
      catch_up_window: 2h
      retry: true
      public: false
      auth_header: x-cron-token
  """

  describe "parse/1" do
    test "normalises a valid file to the fields set_cron takes" do
      assert {:ok, %{"version" => 1, "jobs" => [a, b]}} = CronFile.parse(@valid)

      assert a == %{
               "name" => "cleanup-pending",
               "schedule" => "*/10 * * * *",
               "timezone" => "Europe/Rome",
               "kind" => "http",
               "method" => "post",
               "path" => "/api/cron/cleanup-pending",
               "timeout_s" => 60,
               "secret_env" => "CRON_SECRET"
             }

      assert b == %{
               "name" => "nightly-report",
               "schedule" => "@daily",
               "timezone" => "Etc/UTC",
               "kind" => "http",
               "method" => "post",
               "path" => "/api/cron/report?scope=all",
               "timeout_s" => 300,
               "overlap" => "allow",
               "catch_up" => "latest",
               "catch_up_window_s" => 7200,
               "retry" => true,
               "public" => false,
               "auth_header" => "x-cron-token"
             }
    end

    test "the default time zone is Etc/UTC" do
      yaml = """
      jobs:
        - name: tick
          schedule: "* * * * *"
          http: { path: /tick }
      """

      assert {:ok, %{"jobs" => [%{"timezone" => "Etc/UTC", "method" => "post"}]}} =
               CronFile.parse(yaml)
    end

    test "an empty job list is valid" do
      assert {:ok, %{"version" => 1, "jobs" => []}} = CronFile.parse("jobs: []\n")
    end

    test "durations: integer seconds, s, m and h" do
      for {given, secs} <- [{"90", 90}, {"90s", 90}, {"5m", 300}, {"1h", 3600}] do
        yaml = """
        jobs:
          - name: tick
            schedule: "* * * * *"
            http: { path: /tick }
            timeout: #{given}
        """

        assert {:ok, %{"jobs" => [%{"timeout_s" => ^secs}]}} = CronFile.parse(yaml), given
      end
    end

    test "an unknown top-level key is refused" do
      assert {:error, msg} = CronFile.parse("jobs: []\nschedules: []\n")
      assert msg =~ "schedules"
    end

    test "an unknown job key is refused, naming the job" do
      yaml = """
      jobs:
        - name: tick
          schedule: "* * * * *"
          http: { path: /tick }
          retries: 3
      """

      assert {:error, msg} = CronFile.parse(yaml)
      assert msg =~ "tick"
      assert msg =~ "retries"
    end

    test "an unknown http key is refused" do
      yaml = """
      jobs:
        - name: tick
          schedule: "* * * * *"
          http: { path: /tick, url: "https://example.com" }
      """

      assert {:error, msg} = CronFile.parse(yaml)
      assert msg =~ "url"
    end

    test "bad schedules are refused" do
      for bad <- [
            "61 * * * *",
            "* * *",
            "* * * * * *",
            "*/0 * * * *",
            "5-1 * * * *",
            "@reboot",
            "@often",
            "a b c d e"
          ] do
        yaml = """
        jobs:
          - name: tick
            schedule: "#{bad}"
            http: { path: /tick }
        """

        assert {:error, msg} = CronFile.parse(yaml), bad
        assert msg =~ "schedule", bad
      end
    end

    test "valid schedule shapes are accepted" do
      for ok <- [
            "0 3 * * 1-5",
            "*/15 0-6,22-23 * * *",
            "0 0 1 JAN,JUL *",
            "30 2 * * SUN",
            "5-55/10 * * * *",
            "@hourly",
            "@weekly",
            "@yearly"
          ] do
        yaml = """
        jobs:
          - name: tick
            schedule: "#{ok}"
            http: { path: /tick }
        """

        assert {:ok, _} = CronFile.parse(yaml), ok
      end
    end

    test "duplicate job names are refused" do
      yaml = """
      jobs:
        - name: tick
          schedule: "* * * * *"
          http: { path: /a }
        - name: tick
          schedule: "* * * * *"
          http: { path: /b }
      """

      assert {:error, msg} = CronFile.parse(yaml)
      assert msg =~ "duplicate"
    end

    test "a job needs exactly one kind" do
      no_kind = """
      jobs:
        - name: tick
          schedule: "* * * * *"
      """

      assert {:error, msg} = CronFile.parse(no_kind)
      assert msg =~ "http"
      assert msg =~ "command"
      assert msg =~ "checkin"

      two = """
      jobs:
        - name: tick
          schedule: "* * * * *"
          http: { path: /tick }
          command: [php, artisan, schedule:run]
      """

      assert {:error, msg} = CronFile.parse(two)
      assert msg =~ "exactly one"
    end

    test "bad names, paths, methods, secret env names and headers are refused" do
      cases = [
        {"name: Tick", "name"},
        {"http: { path: tick }", "path"},
        {"http: { path: /tick, method: DELETE }", "method"},
        {"secret_env: cron_secret", "secret_env"},
        {"auth_header: \"x cron\"", "auth_header"},
        {"overlap: queue", "overlap"},
        {"catch_up: all", "catch_up"},
        {"retry: maybe", "retry"},
        {"public: 1", "public"},
        {"timeout: 2h", "timeout"},
        {"timeout: soon", "timeout"},
        {"catch_up_window: 30s", "catch_up_window"},
        {"timezone: \"not a zone\"", "timezone"}
      ]

      for {line, field} <- cases do
        base = %{
          "name" => "name: tick",
          "http" => "http: { path: /tick }"
        }

        key = line |> String.split(":", parts: 2) |> hd()
        lines = base |> Map.put(key, line) |> Map.values()

        yaml =
          "jobs:\n  - schedule: \"* * * * *\"\n" <>
            Enum.map_join(lines, "", &"    #{&1}\n")

        assert {:error, msg} = CronFile.parse(yaml), line
        assert msg =~ field, "#{line}: #{msg}"
      end
    end

    test "paused is operator state, not file state" do
      yaml = """
      jobs:
        - name: tick
          schedule: "* * * * *"
          http: { path: /tick }
          paused: true
      """

      assert {:error, msg} = CronFile.parse(yaml)
      assert msg =~ "paused"
    end

    test "invalid YAML and a non-map document are refused" do
      assert {:error, msg} = CronFile.parse("jobs: [\n")
      assert msg =~ "YAML"
      assert {:error, _} = CronFile.parse("- just\n- a list\n")
      assert {:error, _} = CronFile.parse("jobs: nope\n")
    end
  end

  describe "B-55: command and check-in crons" do
    test "a command cron ships its argv, a default-free timeout and alert_on_skip" do
      yaml = """
      jobs:
        - name: scheduler
          schedule: "* * * * *"
          command: [php, artisan, "schedule:run"]
          timeout: 10m
          overlap: skip
          alert_on_skip: false
      """

      assert {:ok, %{"jobs" => [job]}} = CronFile.parse(yaml)

      assert job == %{
               "name" => "scheduler",
               "schedule" => "* * * * *",
               "timezone" => "Etc/UTC",
               "kind" => "command",
               "command" => ["php", "artisan", "schedule:run"],
               "timeout_s" => 600,
               "overlap" => "skip",
               "alert_on_skip" => false
             }
    end

    test "a check-in cron ships its grace" do
      yaml = """
      jobs:
        - name: nightly-export
          schedule: "0 3 * * *"
          checkin: { grace: 30m }
        - name: hourly-sync
          schedule: "@hourly"
          checkin: {}
      """

      assert {:ok, %{"jobs" => [a, b]}} = CronFile.parse(yaml)
      assert %{"kind" => "checkin", "grace_s" => 1800} = a
      refute Map.has_key?(a, "path")
      refute Map.has_key?(a, "method")

      assert b == %{
               "name" => "hourly-sync",
               "schedule" => "@hourly",
               "timezone" => "Etc/UTC",
               "kind" => "checkin"
             }
    end

    test "an explicit kind must agree with the block" do
      ok = """
      jobs:
        - name: a
          schedule: "@daily"
          kind: http
          http: { path: /a }
      """

      assert {:ok, %{"jobs" => [%{"kind" => "http"}]}} = CronFile.parse(ok)

      bad = """
      jobs:
        - name: a
          schedule: "@daily"
          kind: checkin
          http: { path: /a }
      """

      assert {:error, msg} = CronFile.parse(bad)
      assert msg =~ "kind"
    end

    test "a command is an argv list, never a shell string" do
      for {cmd, why} <- [
            {~s("php artisan schedule:run"), "list"},
            {"[]", "list"},
            {"[php, 5]", "string"},
            {~s([sh, -c, "echo 'x'"]), "single quote"},
            {"[" <> Enum.map_join(1..33, ", ", &"a#{&1}") <> "]", "list"}
          ] do
        yaml = """
        jobs:
          - name: c
            schedule: "@daily"
            command: #{cmd}
        """

        assert {:error, msg} = CronFile.parse(yaml), cmd
        assert msg =~ why, "#{cmd}: #{msg}"
      end
    end

    test "http-only keys are refused on other kinds, and grace/timeout where they mean nothing" do
      for {kind_line, extra} <- [
            {"command: [true]", "secret_env: CRON_SECRET"},
            {"command: [true]", "public: true"},
            {"command: [true]", "auth_header: x-token"},
            {"checkin: {}", "timeout: 60s"},
            {"checkin: {}", "retry: true"},
            {"checkin: {}", "public: true"}
          ] do
        yaml = """
        jobs:
          - name: k
            schedule: "@daily"
            #{kind_line}
            #{extra}
        """

        assert {:error, msg} = CronFile.parse(yaml), "#{kind_line} + #{extra}"
        assert msg =~ "not for", msg
      end

      bad_grace = """
      jobs:
        - name: k
          schedule: "@daily"
          checkin: { grace: 30s }
      """

      assert {:error, msg} = CronFile.parse(bad_grace)
      assert msg =~ "grace"

      unknown = """
      jobs:
        - name: k
          schedule: "@daily"
          checkin: { token: abc }
      """

      assert {:error, msg} = CronFile.parse(unknown)
      assert msg =~ "unknown key"
    end

    test "alert_on_skip must be a boolean, and is allowed on http crons too" do
      ok = """
      jobs:
        - name: k
          schedule: "@daily"
          http: { path: /k }
          alert_on_skip: false
      """

      assert {:ok, %{"jobs" => [%{"alert_on_skip" => false}]}} = CronFile.parse(ok)

      bad = """
      jobs:
        - name: k
          schedule: "@daily"
          http: { path: /k }
          alert_on_skip: "no"
      """

      assert {:error, msg} = CronFile.parse(bad)
      assert msg =~ "alert_on_skip"
    end
  end

  describe "read/1" do
    setup do
      dir = Path.join(System.tmp_dir!(), "cron-file-#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      %{dir: dir}
    end

    test "no .opscenter/cron.yml means no file-managed crons", %{dir: dir} do
      assert {:ok, nil} = CronFile.read(dir)
    end

    test "reads and validates the file", %{dir: dir} do
      File.mkdir_p!(Path.join(dir, ".opscenter"))
      File.write!(Path.join(dir, ".opscenter/cron.yml"), @valid)
      assert {:ok, %{"jobs" => [_, _]}} = CronFile.read(dir)
    end

    test "an invalid file is an error naming the file", %{dir: dir} do
      File.mkdir_p!(Path.join(dir, ".opscenter"))
      File.write!(Path.join(dir, ".opscenter/cron.yml"), "jobs: nope\n")
      assert {:error, msg} = CronFile.read(dir)
      assert msg =~ ".opscenter/cron.yml"
    end

    test "a symlinked cron.yml is refused (it could point outside the checkout)", %{dir: dir} do
      File.mkdir_p!(Path.join(dir, ".opscenter"))
      target = Path.join(dir, "elsewhere.yml")
      File.write!(target, @valid)
      File.ln_s!(target, Path.join(dir, ".opscenter/cron.yml"))
      assert {:error, msg} = CronFile.read(dir)
      assert msg =~ "symlink"
    end
  end
end
