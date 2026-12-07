defmodule ConductorWeb.OpenCodeMCPTest do
  use ConductorWeb.ConnCase, async: false
  import Conductor.Fixtures
  alias Conductor.FakeOpenCode, as: Fake
  alias Conductor.OpenCode.Runner

  defp rpc(conn, body, token \\ "test-mcp-token") do
    conn
    |> put_req_header("authorization", "Bearer " <> token)
    |> put_req_header("content-type", "application/json")
    |> post("/mcp/opencode", JSON.encode!(body))
  end

  test "refuses a caller without the server's token", %{conn: conn} do
    assert rpc(conn, %{jsonrpc: "2.0", id: 1, method: "ping"}, "wrong").status == 401
  end

  test "speaks MCP: initialize, notifications and the tool list", %{conn: conn} do
    init =
      rpc(conn, %{
        jsonrpc: "2.0",
        id: 1,
        method: "initialize",
        params: %{protocolVersion: "2025-06-18"}
      })

    assert %{
             "result" => %{
               "serverInfo" => %{"name" => "conductor"},
               "capabilities" => %{"tools" => %{}}
             }
           } = json_response(init, 200)

    assert rpc(build_conn(), %{jsonrpc: "2.0", method: "notifications/initialized"}).status == 202

    list = rpc(build_conn(), %{jsonrpc: "2.0", id: 2, method: "tools/list"})

    assert %{"result" => %{"tools" => [%{"name" => "set_issue_status"}]}} =
             json_response(list, 200)
  end

  test "answers a call from a session outside any run with a tool error", %{conn: conn} do
    Fake.start()

    call = %{
      jsonrpc: "2.0",
      id: 3,
      method: "tools/call",
      params: %{
        name: "set_issue_status",
        arguments: %{number: 2, status: "Done"},
        _meta: %{"ai.opencode/sessionID" => "ses_x"}
      }
    }

    assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
             json_response(rpc(conn, call), 200)

    assert text =~ "does not belong to a Conductor run"
  end

  test "refuses an issue that is neither the run's nor one of its sub-issues", %{conn: conn} do
    Fake.start()
    start_supervised!({Runner, forward_to: self()})
    run = run_fixture(project_fixture(), "shop-1", %{status: :running})
    {:ok, _} = Runner.start_run(run.id, "/work", "Work [fake:hang]", %{})

    Req.Test.stub(Conductor.GitHub, fn _conn -> flunk("must not reach GitHub") end)

    call = %{
      jsonrpc: "2.0",
      id: 5,
      method: "tools/call",
      params: %{
        name: "set_issue_status",
        arguments: %{number: 99, status: "Done"},
        _meta: %{"ai.opencode/sessionID" => Fake.head(run.id)}
      }
    }

    assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
             json_response(rpc(conn, call), 200)

    assert text =~ "not the issue of this run"
  end

  test "tells a call without arguments or with a status that is no text what is missing", %{
    conn: conn
  } do
    Fake.start()
    start_supervised!({Runner, forward_to: self()})
    run = run_fixture(project_fixture(), "shop-1", %{status: :running})
    {:ok, _} = Runner.start_run(run.id, "/work", "Work [fake:hang]", %{})
    meta = %{"ai.opencode/sessionID" => Fake.head(run.id)}

    no_arguments = %{
      jsonrpc: "2.0",
      id: 7,
      method: "tools/call",
      params: %{name: "set_issue_status", _meta: meta}
    }

    assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
             json_response(rpc(conn, no_arguments), 200)

    assert text =~ "number must be an issue number"

    bad_status = %{
      jsonrpc: "2.0",
      id: 8,
      method: "tools/call",
      params: %{name: "set_issue_status", arguments: %{number: 1, status: 5}, _meta: meta}
    }

    assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
             json_response(rpc(build_conn(), bad_status), 200)

    assert text =~ "status is required"
  end

  test "finds the run of a subagent's session the runner does not know yet", %{conn: conn} do
    Fake.start()
    start_supervised!({Runner, forward_to: self()})
    run = run_fixture(project_fixture(), "shop-1", %{status: :running})
    {:ok, _} = Runner.start_run(run.id, "/work", "Work [fake:hang]", %{})

    # The subagent's session exists, but the runner has not handled its session.created event.
    sub = %{"id" => "ses_sub1", "parentID" => Fake.head(run.id)}
    Fake.update(&put_in(&1.sessions["ses_sub1"], sub))
    assert Runner.run_of_session("ses_sub1") == nil

    call = %{
      jsonrpc: "2.0",
      id: 6,
      method: "tools/call",
      params: %{
        name: "set_issue_status",
        arguments: %{number: 99, status: "Done"},
        _meta: %{"ai.opencode/sessionID" => "ses_sub1"}
      }
    }

    # The run is found: the call fails on the issue, not on the session.
    assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
             json_response(rpc(conn, call), 200)

    assert text =~ "not the issue of this run"
  end

  test "closes a done sub-issue that is not in the project, without a status", %{conn: conn} do
    Fake.start()
    start_supervised!({Runner, forward_to: self()})

    run =
      run_fixture(project_fixture(), "shop-1", %{
        status: :running,
        issue_snapshot: snapshot("shop-1", "Fix the thing", %{"subtasks" => [snapshot("shop-5")]})
      })

    {:ok, _} = Runner.start_run(run.id, "/work", "Work [fake:hang]", %{})
    stub_outside_project()

    assert %{"result" => %{"content" => [%{"text" => text}]} = result} =
             json_response(rpc(conn, status_call(run, 5, "Done")), 200)

    refute result["isError"]
    assert text == "#5 is not in the project, so it has no status; #5 closed"
    assert_received {:closed, 5}
  end

  test "leaves the run's own issue open when it is moved to done", %{conn: conn} do
    Fake.start()
    start_supervised!({Runner, forward_to: self()})

    run =
      run_fixture(project_fixture(), "shop-1", %{
        status: :running,
        issue_snapshot: snapshot("shop-1", "Fix the thing", %{"subtasks" => [snapshot("shop-5")]})
      })

    {:ok, _} = Runner.start_run(run.id, "/work", "Work [fake:hang]", %{})
    stub_outside_project()

    assert %{"result" => %{"content" => [%{"text" => text}]} = result} =
             json_response(rpc(conn, status_call(run, 1, "Done")), 200)

    refute result["isError"]
    assert text == "#1 is not in the project, so it has no status"
    refute_received {:closed, _}
  end

  test "refuses a status the project does not have, also for a sub-issue outside it", %{
    conn: conn
  } do
    Fake.start()
    start_supervised!({Runner, forward_to: self()})

    run =
      run_fixture(project_fixture(), "shop-1", %{
        status: :running,
        issue_snapshot: snapshot("shop-1", "Fix the thing", %{"subtasks" => [snapshot("shop-5")]})
      })

    {:ok, _} = Runner.start_run(run.id, "/work", "Work [fake:hang]", %{})
    stub_outside_project()

    assert %{"result" => %{"isError" => true, "content" => [%{"text" => text}]}} =
             json_response(rpc(conn, status_call(run, 5, "Finished")), 200)

    assert text =~ "has no status Finished"
    refute_received {:closed, _}
  end

  # GitHub with the project, but no issue in it; a closed issue is reported to the test.
  defp stub_outside_project do
    test = self()

    Req.Test.stub(Conductor.GitHub, fn conn ->
      case {conn.method, conn.request_path} do
        {"POST", "/graphql"} ->
          {:ok, body, conn} = Plug.Conn.read_body(conn)

          data =
            if JSON.decode!(body)["query"] =~ "query Meta",
              do: %{"repositoryOwner" => %{"projectV2" => github_project()}},
              else: %{"repository" => %{"issue" => %{"projectItems" => %{"nodes" => []}}}}

          Req.Test.json(conn, %{"data" => data})

        {"PATCH", "/repos/acme/shop/issues/" <> number} ->
          send(test, {:closed, String.to_integer(number)})
          Req.Test.json(conn, %{})
      end
    end)
  end

  defp status_call(run, number, status) do
    %{
      jsonrpc: "2.0",
      id: 4,
      method: "tools/call",
      params: %{
        name: "set_issue_status",
        arguments: %{number: number, status: status},
        _meta: %{"ai.opencode/sessionID" => Fake.head(run.id)}
      }
    }
  end
end
