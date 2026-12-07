defmodule ConductorWeb.Router do
  use ConductorWeb, :router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {ConductorWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  # The MCP server of the opencode runner's agents (`Conductor.OpenCode.Server`); bearer-token protected.
  forward "/mcp/opencode", ConductorWeb.OpenCodeMCP

  scope "/", ConductorWeb do
    pipe_through :browser

    live_session :default, on_mount: ConductorWeb.WaitingCount do
      live "/", DashboardLive
      live "/runs/:id", RunLive
      live "/config", ConfigLive
    end
  end
end
