defmodule ConductorWeb.OpenCodeMCPTest do
  use ConductorWeb.ConnCase, async: true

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
end
