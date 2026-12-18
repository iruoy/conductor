defmodule ConductorWeb.ProviderComponents do
  @moduledoc """
  The Providers section of `/config`: the model providers Conductor's opencode is connected to, a form to connect
  one (an API key, a sign-in in the browser, or another tool's login), and a sign-in under way.
  """
  use ConductorWeb, :html
  alias Conductor.OpenCode.Integrations

  attr :integrations, :list, required: true
  attr :integrations_error, :string, default: nil
  attr :connect_form, Phoenix.HTML.Form, default: nil
  attr :attempt, :map, default: nil

  def providers_section(assigns) do
    assigns =
      assign(assigns,
        connected: Enum.filter(assigns.integrations, & &1["connected"]),
        choice: assigns.connect_form && chosen(assigns.integrations, assigns.connect_form)
      )

    ~H"""
    <section id="providers-section" class="rounded-lg border border-base-300 bg-base-100">
      <header class="flex h-11 items-center gap-2 px-4">
        <h2 class="text-sm font-semibold">Providers</h2>
        <span
          id="providers-count"
          class="rounded-full bg-muted px-1.5 text-[11px] leading-4 text-fg-secondary"
        >
          {length(@connected)}
        </span>
        <p class="min-w-0 flex-1 truncate text-fg-secondary">
          Where the models come from: logins kept in Conductor's own opencode
        </p>
        <button
          :if={is_nil(@connect_form) and is_nil(@attempt)}
          id="new-connection"
          phx-click="new_connection"
          class="btn btn-sm h-[26px] min-h-0 border-line-strong bg-base-100 text-xs font-medium"
        >
          Connect provider
        </button>
      </header>

      <div
        :if={@integrations_error}
        id="providers-error"
        role="alert"
        class="mx-4 mb-3 flex items-center gap-2 rounded-md bg-chip-warning-bg px-3 py-1.5 text-chip-warning-fg"
      >
        <.icon name="hero-exclamation-triangle" class="size-4 shrink-0" />
        <span>Could not list the providers from opencode (<span class="font-mono">{@integrations_error}</span>).</span>
      </div>

      <div class="overflow-x-auto border-t border-base-300">
        <table id="connections" class="table table-sm">
          <thead>
            <tr class="text-[11px] uppercase tracking-wide text-fg-secondary">
              <th>Provider</th>
              <th>Login</th>
              <th></th>
            </tr>
          </thead>
          <tbody>
            <tr :if={@connected == [] and is_nil(@integrations_error)}>
              <td colspan="3" class="text-center text-fg-secondary">No provider connected yet.</td>
            </tr>
            <%= for integration <- @connected, connection <- integration["connections"] do %>
              <tr id={"connection-#{connection_key(integration, connection)}"}>
                <td class="font-medium">{integration["name"]}</td>
                <td>
                  {connection_kind(connection)}
                  <span
                    :if={detail = connection_detail(integration, connection)}
                    id={"connection-detail-#{connection_key(integration, connection)}"}
                    class={["text-fg-secondary", connection["type"] == "env" && "font-mono"]}
                  >
                    · {detail}
                  </span>
                  <span
                    :if={connection["status"]}
                    class="ml-1.5 rounded-full bg-chip-warning-bg px-1.5 text-[11px] text-chip-warning-fg"
                    title={connection["status"]["message"]}
                  >
                    needs a new login
                  </span>
                </td>
                <td class="text-right">
                  <%= if connection["type"] == "credential" do %>
                    <button
                      id={"remove-connection-#{connection["id"]}"}
                      phx-click={show_modal("confirm-remove-#{connection["id"]}")}
                      class="link link-hover text-chip-error-fg"
                    >
                      Remove
                    </button>
                    <.confirm_modal
                      id={"confirm-remove-#{connection["id"]}"}
                      title={"Remove the #{integration["name"]} login?"}
                      confirm="Remove"
                      on_confirm={JS.push("remove_connection", value: %{id: connection["id"]})}
                    >
                      Conductor's opencode forgets this login, and runs can no longer use {integration[
                        "name"
                      ]}'s models with it. Your account at {integration["name"]} is not touched.
                    </.confirm_modal>
                  <% else %>
                    <span class="text-xs text-fg-secondary">set in the environment</span>
                  <% end %>
                </td>
              </tr>
            <% end %>
          </tbody>
        </table>
      </div>

      <.attempt :if={@attempt} attempt={@attempt} />

      <.form
        :if={@connect_form && is_nil(@attempt)}
        for={@connect_form}
        id="connect-form"
        phx-change="change_connection"
        phx-submit="connect"
        class="space-y-2 border-t border-base-300 p-4"
      >
        <div class="grid gap-x-3 gap-y-2 sm:grid-cols-2">
          <.input
            type="select"
            field={@connect_form[:integration]}
            id="connect-integration"
            label="Provider"
            options={Enum.map(@integrations, &{provider_option(&1), &1["id"]})}
            prompt="Choose a provider"
          />
          <.input
            :if={@choice && @choice.methods != []}
            type="select"
            field={@connect_form[:method]}
            id="connect-method"
            label="Login"
            options={
              @choice.methods
              |> Enum.with_index()
              |> Enum.map(fn {method, index} -> {Integrations.method_label(method), index} end)
            }
          />
        </div>

        <%= if @choice do %>
          <p :if={@choice.methods == []} id="connect-env-only" class="text-fg-secondary">
            {@choice.integration["name"]} takes its key only from the environment: set
            <span class="font-mono">{Enum.join(@choice.env, " or ")}</span>
            where Conductor runs, then restart it.
          </p>

          <div :if={@choice.method} class="grid gap-x-3 gap-y-2 sm:grid-cols-2">
            <%= for field <- @choice.method["form"] || [], shown?(field, @connect_form) do %>
              <.form_field field={field} form={@connect_form} />
            <% end %>
            <%!-- The key is never sent back: the field has no value from the server, so a re-render keeps what was typed. --%>
            <.input
              :if={@choice.method["type"] == "key"}
              type="password"
              id="connect-api-key"
              name="connect[api_key]"
              value=""
              label="API key"
              autocomplete="off"
            />
          </div>

          <p :if={@choice.method && @choice.method["type"] == "oauth"} class="text-fg-secondary">
            Conductor shows a link to sign in with; the login is kept once you have.
          </p>
          <p :if={@choice.method && @choice.method["type"] == "external"} class="text-fg-secondary">
            Uses the login that tool already has on this machine.
          </p>
          <p :if={@choice.env != [] and @choice.methods != []} class="text-xs text-fg-secondary">
            Or set <span class="font-mono">{Enum.join(@choice.env, " or ")}</span>
            where Conductor runs, and restart it.
          </p>
        <% end %>

        <div class="flex justify-end gap-2">
          <button
            type="button"
            id="cancel-connection"
            phx-click="cancel_connection"
            class="btn btn-sm h-7 min-h-0"
          >
            Cancel
          </button>
          <button
            :if={@choice && @choice.method}
            id="connect-submit"
            class="btn btn-sm btn-primary h-7 min-h-0"
            phx-disable-with="Connecting…"
          >
            {if(@choice.method["type"] == "oauth", do: "Sign in", else: "Connect")}
          </button>
        </div>
      </.form>
    </section>
    """
  end

  attr :attempt, :map, required: true

  # A sign-in under way: the link to sign in with, the provider's instructions, and a field for the code or address
  # when opencode needs it typed back.
  defp attempt(assigns) do
    ~H"""
    <div id="oauth-attempt" class="space-y-2 border-t border-base-300 p-4">
      <p class="font-medium">Signing in to {@attempt.name}</p>
      <div
        :if={@attempt.data["notice"] not in [nil, ""]}
        id="oauth-notice"
        role="note"
        class="alert alert-soft alert-info items-start gap-2 px-3 py-2 text-sm"
      >
        <.icon name="hero-information-circle" class="mt-0.5 size-4 shrink-0" />
        <span class="whitespace-pre-wrap wrap-anywhere">{@attempt.data["notice"]}</span>
      </div>
      <%!-- pre-wrap keeps the instructions' line breaks, so no whitespace around the text --%>
      <p
        :if={@attempt.data["instructions"] not in [nil, ""]}
        class="whitespace-pre-wrap text-fg-secondary"
        phx-no-format
      >{@attempt.data["instructions"]}</p>
      <a
        id="oauth-link"
        href={@attempt.data["url"]}
        target="_blank"
        rel="noopener noreferrer"
        class="link link-primary inline-flex items-center gap-1 break-all"
      >
        <.icon name="hero-arrow-top-right-on-square-micro" class="size-4 shrink-0" />
        {@attempt.data["url"]}
      </a>
      <.form
        :if={@attempt.data["mode"] == "code" or @attempt.data["paste"]}
        for={@attempt.form}
        id="oauth-code-form"
        phx-submit="complete_sign_in"
        class="flex items-end gap-2"
      >
        <div class="grow">
          <.input
            field={@attempt.form[:code]}
            id="oauth-code"
            autocomplete="off"
            label={
              if(@attempt.data["mode"] == "code",
                do: "Code from the provider",
                else: "Or paste the address the browser ended on"
              )
            }
          />
        </div>
        <button
          id="oauth-code-submit"
          class="btn btn-sm btn-primary mb-1 h-7 min-h-0"
          phx-disable-with="Checking…"
        >
          Finish
        </button>
      </.form>
      <div class="flex items-center justify-between gap-2">
        <span
          :if={@attempt.data["mode"] != "code"}
          id="oauth-waiting"
          class="inline-flex items-center gap-1.5 text-xs text-fg-secondary"
        >
          <span class="loading loading-spinner loading-xs"></span> Waiting for the sign-in to finish…
        </span>
        <span class="flex-1"></span>
        <button id="cancel-sign-in" phx-click="cancel_sign_in" class="btn btn-sm h-7 min-h-0">
          Cancel
        </button>
      </div>
    </div>
    """
  end

  attr :field, :map, required: true, doc: "a field of an opencode form"
  attr :form, Phoenix.HTML.Form, required: true

  # A field a login method asks for first: hidden with its default, a choice when it offers options (and takes no
  # answer of its own), text otherwise.
  defp form_field(%{field: %{"hidden" => true}} = assigns) do
    ~H"""
    <input
      type="hidden"
      name={"connect[fields][#{@field["key"]}]"}
      value={field_value(@form, @field)}
    />
    """
  end

  defp form_field(%{field: %{"options" => [_ | _]} = field} = assigns)
       when not is_map_key(field, "custom") or :erlang.map_get("custom", field) != true do
    ~H"""
    <.input
      type="select"
      id={"connect-field-#{@field["key"]}"}
      name={"connect[fields][#{@field["key"]}]"}
      value={field_value(@form, @field)}
      label={@field["title"] || @field["key"]}
      options={Enum.map(@field["options"], &{&1["label"] || &1["value"], &1["value"]})}
      prompt={if(@field["required"], do: nil, else: "—")}
    />
    """
  end

  defp form_field(assigns) do
    ~H"""
    <div>
      <.input
        id={"connect-field-#{@field["key"]}"}
        name={"connect[fields][#{@field["key"]}]"}
        value={field_value(@form, @field)}
        label={@field["title"] || @field["key"]}
        placeholder={@field["placeholder"]}
        list={@field["options"] not in [nil, []] && "connect-field-#{@field["key"]}-options"}
      />
      <datalist :if={@field["options"] not in [nil, []]} id={"connect-field-#{@field["key"]}-options"}>
        <option :for={option <- @field["options"]} value={option["value"]}>{option["label"]}</option>
      </datalist>
      <p :if={@field["description"]} class="mt-0.5 text-xs text-fg-secondary">
        {@field["description"]}
      </p>
    </div>
    """
  end

  @doc "The chosen provider and login method of the connect form, with the methods and variables to offer."
  def chosen(integrations, form) do
    case Enum.find(integrations, &(&1["id"] == form.params["integration"])) do
      nil ->
        nil

      integration ->
        methods = Integrations.methods(integration)

        index =
          case Integer.parse(to_string(form.params["method"] || "0")) do
            {index, _} -> index
            :error -> 0
          end

        %{
          integration: integration,
          methods: methods,
          method: Enum.at(methods, index) || List.first(methods),
          env: Integrations.env_names(integration)
        }
    end
  end

  # A field is shown when its conditions hold: `when` lists the other answers it depends on.
  defp shown?(%{"when" => conditions}, form) when is_list(conditions) do
    Enum.all?(conditions, fn condition ->
      answer = (form.params["fields"] || %{})[condition["key"]]

      case condition["op"] do
        "eq" -> answer == condition["value"]
        "neq" -> answer != condition["value"]
        _ -> true
      end
    end)
  end

  defp shown?(_field, _form), do: true

  defp field_value(form, field) do
    case (form.params["fields"] || %{})[field["key"]] do
      nil -> field["default"]
      value -> value
    end
  end

  defp provider_option(%{"connected" => true} = integration),
    do: "#{integration["name"]} (connected)"

  defp provider_option(integration), do: integration["name"]

  defp connection_kind(%{"type" => "env"}), do: "Environment variable"
  defp connection_kind(%{"method" => "key"}), do: "API key"
  defp connection_kind(%{"method" => "oauth"}), do: "Sign-in"
  defp connection_kind(%{"method" => "external"}), do: "Another tool's login"
  defp connection_kind(_connection), do: "Login"

  # What tells a login apart, when it says more than its provider and kind: the variable's name, or a label of
  # its own (opencode labels a login with its provider's name or "API key" by default).
  defp connection_detail(_integration, %{"type" => "env", "name" => name}), do: name

  defp connection_detail(integration, %{"label" => label} = connection) when is_binary(label) do
    if String.downcase(label) in [
         String.downcase(integration["name"] || ""),
         String.downcase(connection_kind(connection))
       ],
       do: nil,
       else: label
  end

  defp connection_detail(_integration, _connection), do: nil

  defp connection_key(integration, %{"type" => "credential", "id" => id}),
    do: "#{integration["id"]}-#{id}"

  defp connection_key(integration, connection),
    do: "#{integration["id"]}-#{connection["name"]}"
end
