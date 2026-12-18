defmodule ConductorWeb.OpenCodeMCPTest do
  use ConductorWeb.ConnCase, async: false
  import Conductor.Fixtures
  alias Conductor.FakeOpenCode, as: Fake
  alias Conductor.OpenCode.Runner

  defp rpc(conn, body, opts \\ []) do
    params = Map.get(body, :params, %{})

    meta =
      Map.merge(
        %{
          "io.modelcontextprotocol/protocolVersion" => "2026-07-28",
          "io.modelcontextprotocol/clientCapabilities" => %{}
        },
        params[:_meta] || %{}
      )

    name = Keyword.get(opts, :name, params[:name])
    conn = if name, do: put_req_header(conn, "mcp-name", name), else: conn

    conn
    |> put_req_header("authorization", "Bearer " <> Keyword.get(opts, :token, "test-mcp-token"))
    |> put_req_header("content-type", "application/json")
    |> put_req_header("mcp-protocol-version", meta["io.modelcontextprotocol/protocolVersion"])
    |> put_req_header("mcp-method", body.method)
    |> post("/mcp/opencode", JSON.encode!(Map.put(body, :params, Map.put(params, :_meta, meta))))
  end

  test "refuses a caller without the server's token", %{conn: conn} do
    assert rpc(conn, %{jsonrpc: "2.0", id: 1, method: "ping"}, token: "wrong").status == 401
  end

  test "refuses browser origins even with a token", %{conn: conn} do
    conn = put_req_header(conn, "origin", "https://example.com")
    assert rpc(conn, %{jsonrpc: "2.0", id: 1, method: "ping"}).status == 403
  end

  test "discovers the stateless MCP server and lists tools independently", %{conn: conn} do
    discover = rpc(conn, %{jsonrpc: "2.0", id: 1, method: "server/discover"})

    assert %{
             "result" => %{
               "resultType" => "complete",
               "supportedVersions" => ["2026-07-28"],
               "_meta" => %{"io.modelcontextprotocol/serverInfo" => %{"name" => "conductor"}},
               "capabilities" => %{"tools" => %{}}
             }
           } = json_response(discover, 200)

    list = rpc(build_conn(), %{jsonrpc: "2.0", id: 2, method: "tools/list"})

    assert %{
             "result" => %{
               "cacheScope" => "public",
               "ttlMs" => 3_600_000,
               "tools" => [%{"name" => "set_issue_status"}]
             }
           } =
             json_response(list, 200)
  end

  test "reports supported versions and rejects missing metadata", %{conn: conn} do
    request = %{
      jsonrpc: "2.0",
      id: 1,
      method: "server/discover",
      params: %{
        _meta: %{"io.modelcontextprotocol/protocolVersion" => "2025-11-25"}
      }
    }

    assert %{"error" => %{"code" => -32022, "data" => %{"supported" => ["2026-07-28"]}}} =
             json_response(rpc(conn, request), 400)

    invalid = put_in(request.params._meta["io.modelcontextprotocol/clientCapabilities"], nil)
    assert %{"error" => %{"code" => -32602}} = json_response(rpc(conn, invalid), 400)
  end

  test "checks the tool name in the headers before dispatch", %{conn: conn} do
    body = %{jsonrpc: "2.0", id: 1, method: "tools/call", params: %{name: "set_issue_status"}}

    assert %{"error" => %{"code" => -32020}} =
             json_response(rpc(conn, body, name: "different"), 400)
  end

  test "rejects the old initialize handshake", %{conn: conn} do
    assert %{"error" => %{"code" => -32601}} =
             json_response(rpc(conn, %{jsonrpc: "2.0", id: 1, method: "initialize"}), 404)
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

  test "finds the run of a nested subagent's session the runner does not know yet", %{conn: conn} do
    Fake.start()
    start_supervised!({Runner, forward_to: self()})
    run = run_fixture(project_fixture(), "shop-1", %{status: :running})
    {:ok, _} = Runner.start_run(run.id, "/work", "Work [fake:hang]", %{})

    # The subagent's session exists, but the runner has not handled its session.created event.
    sub = %{"id" => "ses_sub1", "parentID" => Fake.head(run.id)}
    Fake.update(&put_in(&1.sessions["ses_sub1"], sub))
    nested = %{"id" => "ses_nested", "parentID" => "ses_sub1"}
    Fake.update(&put_in(&1.sessions["ses_nested"], nested))
    assert Runner.run_of_session("ses_nested") == nil

    call = %{
      jsonrpc: "2.0",
      id: 6,
      method: "tools/call",
      params: %{
        name: "set_issue_status",
        arguments: %{number: 99, status: "Done"},
        _meta: %{"ai.opencode/sessionID" => "ses_nested"}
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
