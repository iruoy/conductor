defmodule ConductorWeb.ProvidersTest do
  use ConductorWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import Conductor.Fixtures
  alias Conductor.FakeOpenCode, as: Fake

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    start_workers(dir)
    :ok
  end

  defp connect_form(view, params) do
    view |> element("#new-connection") |> render_click()

    view
    |> form("#connect-form")
    |> render_change(%{"_target" => ["connect", "integration"], "connect" => params})
  end

  test "lists the connected providers and removes a login after asking", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/config")

    assert has_element?(view, "#connection-openrouter-cred_or", "OpenRouter")
    assert has_element?(view, "#providers-count", "1")
    refute has_element?(view, "[id^='connection-openai']")

    assert has_element?(view, "dialog#confirm-remove-cred_or")
    view |> element("#confirm-remove-cred_or-confirm") |> render_click()

    refute has_element?(view, "#connection-openrouter-cred_or")
    assert has_element?(view, "#providers-count", "0")
  end

  test "says so when opencode cannot list the providers", %{conn: conn} do
    Fake.update(&Map.put(&1, :integrations_fail, true))
    {:ok, view, _} = live(conn, ~p"/config")

    assert has_element?(view, "#providers-error", "opencode HTTP 503")
    refute has_element?(view, "#connections [id^='connection-']")
  end

  test "connects a provider with an API key, which is neither kept nor shown", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/config")
    connect_form(view, %{"integration" => "openai"})

    # The methods to log in with, without the environment variable, which is named instead.
    assert has_element?(view, "#connect-method option", "API key")
    assert has_element?(view, "#connect-method option", "Sign in with ChatGPT")
    assert has_element?(view, "#connect-form", "OPENAI_API_KEY")
    assert has_element?(view, "#connect-api-key[type=password]")

    view
    |> form("#connect-form", connect: %{method: "0", api_key: "bad"})
    |> render_submit()

    assert has_element?(view, "#flash-error", "The key was refused")
    assert has_element?(view, "#connect-form")

    html =
      view
      |> form("#connect-form", connect: %{method: "0", api_key: "sk-secret-123"})
      |> render_submit()

    refute html =~ "sk-secret-123"
    refute has_element?(view, "#connect-form")
    assert has_element?(view, "[id^='connection-openai-']", "API key")

    assert [%{"key" => "bad"}, %{"key" => "sk-secret-123", "answer" => nil}] =
             Fake.requests("POST", "/api/integration/openai/connect/key")

    refute inspect(:sys.get_state(view.pid).socket.assigns) =~ "sk-secret-123"
  end

  test "asks a key method's fields first and sends their answers", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/config")
    connect_form(view, %{"integration" => "azure"})

    assert has_element?(view, "#connect-field-resourceName")

    view
    |> form("#connect-form",
      connect: %{method: "0", fields: %{resourceName: "my-models"}, api_key: "k"}
    )
    |> render_submit()

    assert [%{"answer" => %{"resourceName" => "my-models"}}] =
             Fake.requests("POST", "/api/integration/azure/connect/key")
  end

  test "connects through another tool's login with one click", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/config")
    connect_form(view, %{"integration" => "claude-agent"})

    refute has_element?(view, "#connect-api-key")
    view |> form("#connect-form", connect: %{method: "0"}) |> render_submit()

    assert [%{"methodID" => "claude-login"}] =
             Fake.requests("POST", "/api/integration/claude-agent/connect/external")

    # The row says what kind of login it is, without repeating the provider's name as its label.
    assert has_element?(view, "[id^='connection-claude-agent-']", "Another tool's login")
    refute has_element?(view, "[id^='connection-detail-claude-agent-']")
  end

  test "names the environment variable of a provider that only reads one", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/config")
    connect_form(view, %{"integration" => "envonly"})

    assert has_element?(view, "#connect-env-only", "ENVONLY_KEY")
    refute has_element?(view, "#connect-submit")
  end

  test "signs in in the browser: shows the link, waits, and keeps the login", %{conn: conn} do
    Fake.update(&%{&1 | sign_in_notice: "Check the terms for <free> usage."})
    {:ok, view, _} = live(conn, ~p"/config")
    connect_form(view, %{"integration" => "openai"})
    view |> form("#connect-form", connect: %{method: "1"}) |> render_submit()

    assert has_element?(view, "#oauth-link[href='https://auth.example.test/device']")
    assert has_element?(view, "#oauth-attempt", "Enter code WXYZ-1234")
    assert has_element?(view, "#oauth-notice", "Check the terms for <free> usage.")
    refute has_element?(view, "#oauth-notice free")
    assert has_element?(view, "#oauth-waiting")

    # Still pending: nothing changes.
    send(view.pid, :poll_sign_in)
    assert has_element?(view, "#oauth-attempt")

    [attempt] = Map.keys(Fake.get(& &1.attempts))
    Fake.finish_sign_in(attempt, :complete)
    send(view.pid, :poll_sign_in)

    refute has_element?(view, "#oauth-attempt")
    assert has_element?(view, "[id^='connection-detail-openai-']", "Signed in")
    assert has_element?(view, "#flash-info", "OpenAI connected")
  end

  test "finishes a sign-in with a pasted address, and reports one that failed", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/config")
    connect_form(view, %{"integration" => "openai"})
    view |> form("#connect-form", connect: %{method: "1"}) |> render_submit()
    refute has_element?(view, "#oauth-notice")

    view |> form("#oauth-code-form", sign_in: %{code: "nope"}) |> render_submit()
    assert has_element?(view, "#flash-error", "That code is not valid")

    view |> form("#oauth-code-form", sign_in: %{code: "good"}) |> render_submit()
    _ = render(view)
    assert has_element?(view, "[id^='connection-openai-']")

    # A second click that comes after the sign-in ended changes nothing.
    render_submit(view, "complete_sign_in", %{"sign_in" => %{"code" => "good"}})
    assert has_element?(view, "[id^='connection-openai-']")

    # A second sign-in that fails: the form is back to try again. Then one cancelled.
    connect_form(view, %{"integration" => "openai"})
    view |> form("#connect-form", connect: %{method: "1"}) |> render_submit()
    [attempt] = for {id, %{status: "pending"}} <- Fake.get(& &1.attempts), do: id
    Fake.finish_sign_in(attempt, {:failed, "access denied"})
    send(view.pid, :poll_sign_in)
    assert has_element?(view, "#flash-error", "access denied")
    refute has_element?(view, "#oauth-attempt")
    assert has_element?(view, "#connect-form")

    view |> form("#connect-form", connect: %{method: "1"}) |> render_submit()
    [attempt] = for {id, %{status: "pending"}} <- Fake.get(& &1.attempts), do: id
    view |> element("#cancel-sign-in") |> render_click()
    refute has_element?(view, "#oauth-attempt")
    assert [_] = Fake.requests("DELETE", "/api/integration/openai/connect/oauth/#{attempt}")
  end

  test "keeps waiting while opencode cannot be asked, until the sign-in expires", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/config")
    connect_form(view, %{"integration" => "openai"})
    view |> form("#connect-form", connect: %{method: "1"}) |> render_submit()
    [attempt] = Map.keys(Fake.get(& &1.attempts))

    Fake.finish_sign_in(attempt, :unavailable)
    send(view.pid, :poll_sign_in)
    assert has_element?(view, "#oauth-waiting")
    refute has_element?(view, "#flash-error")

    # A sign-in whose own time is up is given up.
    view |> element("#cancel-sign-in") |> render_click()
    Fake.update(&%{&1 | sign_in_ttl: -1})
    view |> form("#connect-form", connect: %{method: "1"}) |> render_submit()
    [attempt] = for {id, %{status: "pending"}} <- Fake.get(& &1.attempts), do: id
    Fake.finish_sign_in(attempt, :unavailable)

    send(view.pid, :poll_sign_in)
    refute has_element?(view, "#oauth-attempt")
    assert has_element?(view, "#flash-error", "expired")
  end

  test "a sign-in opencode no longer has has failed", %{conn: conn} do
    {:ok, view, _} = live(conn, ~p"/config")
    connect_form(view, %{"integration" => "openai"})
    view |> form("#connect-form", connect: %{method: "1"}) |> render_submit()

    Fake.update(&%{&1 | attempts: %{}})
    send(view.pid, :poll_sign_in)
    refute has_element?(view, "#oauth-attempt")
    assert has_element?(view, "#flash-error", "no longer has this sign-in")
  end
end
