defmodule ConductorWeb.ConfigLiveTest do
  use ConductorWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import Conductor.Fixtures
  alias Conductor.Config

  @moduletag :tmp_dir

  test "manages repositories, projects, and settings", %{conn: conn, tmp_dir: dir} do
    stub_github()
    start_workers(dir)
    {:ok, view, _html} = live(conn, ~p"/config")

    view |> element("#new-repo") |> render_click()

    # Choosing one of the token account's repositories fills in where it lives.
    view
    |> form("#repo-form")
    |> render_change(%{"_target" => ["repository", "github"], repository: %{github: "acme/shop"}})

    view |> form("#repo-form", repository: %{test_command: "mix test"}) |> render_submit()

    assert [
             %{
               name: "shop",
               owner: "acme",
               slug: "shop",
               clone_url: "git@github.com:acme/shop.git",
               test_command: "mix test"
             } = repo
           ] = Config.list_repos()

    view |> element("#new-project") |> render_click()

    # Choosing one of the account's projects fills in the project, the runner and a guess at the statuses.
    view
    |> form("#project-form")
    |> render_change(%{"_target" => ["project", "github"], project: %{github: "acme/1"}})

    assert has_element?(view, "select#project_pickup_status option[selected]", "Ready for AI")
    view |> form("#project-form", project: %{repo_id: repo.id}) |> render_submit()

    assert [
             %{
               project_owner: "acme",
               project_number: 1,
               runner_login: "conductor-bot",
               pickup_status: "Ready for AI",
               active_status: "In Progress",
               handoff_status: "Review",
               done_status: "Done"
             }
           ] = Config.list_projects()

    # Model choices come from the runner.
    assert render(view) =~ "Faux 1"

    view
    |> form("#settings-form", settings: %{models: %{head: %{model: "faux/faux-1"}}})
    |> render_change(%{"_target" => ["settings", "models", "head", "model"]})

    view
    |> form("#settings-form",
      settings: %{
        max_concurrent: "2",
        models: %{head: %{model: "faux/faux-1", variant: "high"}}
      }
    )
    |> render_submit()

    settings = Config.get_settings()
    assert settings.max_concurrent == 2

    assert settings.models == %{
             "head" => %{"providerID" => "faux", "id" => "faux-1", "variant" => "high"}
           }

    # Deleting asks first, in a dialog.
    [project] = Config.list_projects()
    assert has_element?(view, "dialog#confirm-delete-project-#{project.id}")
    view |> element("#confirm-delete-project-#{project.id}-confirm") |> render_click()
    assert Config.list_projects() == []

    view |> element("#confirm-delete-repo-#{repo.id}-confirm") |> render_click()
    assert Config.list_repos() == []
  end

  test "repository and project edits are validated before they are saved", %{
    conn: conn,
    tmp_dir: dir
  } do
    stub_github()
    start_workers(dir)
    repo = repo_fixture()
    project = project_fixture(%{repo: repo})
    {:ok, view, _} = live(conn, ~p"/config")

    view |> element("#edit-repo-#{repo.id}") |> render_click()
    view |> form("#repo-form", repository: %{name: "invalid name"}) |> render_change()
    assert has_element?(view, "#repo-form", "letters, digits, dots, dashes and underscores only")
    view |> form("#repo-form", repository: %{name: "invalid name"}) |> render_submit()
    assert Config.get_repo!(repo.id).name == repo.name
    assert has_element?(view, "#repo-form")
    view |> form("#repo-form", repository: %{name: "updated"}) |> render_submit()
    refute has_element?(view, "#repo-form")
    assert Config.get_repo!(repo.id).name == "updated"

    view |> element("#edit-project-#{project.id}") |> render_click()
    assert has_element?(view, "#project_resolve_conflicts:not(:checked)")
    assert has_element?(view, "#project_fix_codex_findings:not(:checked)")
    view |> form("#project-form", project: %{project_number: "0"}) |> render_change()
    assert has_element?(view, "#project-form", "must be greater than 0")
    view |> form("#project-form", project: %{project_number: "0"}) |> render_submit()
    assert Config.get_project!(project.id).project_number == 1

    view
    |> form("#project-form",
      project: %{project_number: "2", resolve_conflicts: true, fix_codex_findings: true}
    )
    |> render_submit()

    refute has_element?(view, "#project-form")
    assert Config.get_project!(project.id).project_number == 2
    assert Config.get_project!(project.id).resolve_conflicts
    view |> element("#edit-project-#{project.id}") |> render_click()
    assert has_element?(view, "#project_resolve_conflicts[checked]")
    assert has_element?(view, "#project_fix_codex_findings[checked]")
    view |> form("#project-form", project: %{resolve_conflicts: false}) |> render_submit()
    refute Config.get_project!(project.id).resolve_conflicts
    assert Config.get_project!(project.id).fix_codex_findings
  end

  test "model settings keep choices on errors and support fallback and saved models", %{
    conn: conn,
    tmp_dir: dir
  } do
    stub_github()
    start_workers(dir)

    settings_fixture(%{
      models: %{
        "head" => %{"providerID" => "saved", "id" => "unlisted", "variant" => "medium"}
      }
    })

    {:ok, view, _} = live(conn, ~p"/config")
    assert has_element?(view, "#model-head option[value='saved/unlisted'][selected]")
    assert has_element?(view, "#variant-head option[value='medium'][selected]")
    assert has_element?(view, "#variant-head option[value='']", "default")

    # Choosing a model offers its own variants, starting at the model default.
    view
    |> form("#settings-form",
      settings: %{
        models: %{head: %{model: "faux/faux-1"}, low: %{model: "faux/faux-1"}}
      }
    )
    |> render_change(%{"_target" => ["settings", "models", "head", "model"]})

    assert has_element?(view, "#variant-head option[value='high']")
    refute has_element?(view, "#variant-head option[value='high'][selected]")
    assert has_element?(view, "#variant-low option[value='low']")
    refute has_element?(view, "#variant-head option[value='medium']")
    assert has_element?(view, "#variant-head option[value='']", "default (low)")
    refute has_element?(view, "#variant-head option[value='low'][selected]")

    # A model without variants has nothing to choose, and a role without a model neither.
    view
    |> form("#settings-form", settings: %{models: %{low: %{model: "faux/faux-2"}}})
    |> render_change(%{"_target" => ["settings", "models", "low", "model"]})

    refute has_element?(view, "#variant-low")
    refute has_element?(view, "#variant-medium")

    view
    |> form("#settings-form", settings: %{models: %{low: %{model: "faux/faux-1"}}})
    |> render_change(%{"_target" => ["settings", "models", "low", "model"]})

    for role <- ~w(medium high) do
      assert view |> element("#model-#{role} option[value='']") |> render() =~ "Same as head"
      refute has_element?(view, "#model-#{role} optgroup[label='saved']")
    end

    params = %{
      max_concurrent: "21",
      prune_days: "0",
      models: %{
        head: %{model: "faux/faux-1", variant: "high"},
        low: %{model: "faux/faux-1", variant: "low"}
      }
    }

    view |> form("#settings-form", settings: params) |> render_submit()
    assert has_element?(view, "#settings-form", "must be less than or equal to 20")
    assert has_element?(view, "#model-head option[value='faux/faux-1'][selected]")
    assert has_element?(view, "#variant-low option[value='low'][selected]")
    assert Config.get_settings().models["head"]["providerID"] == "saved"

    view
    |> form("#settings-form", settings: %{params | max_concurrent: "0", prune_days: "5"})
    |> render_submit()

    settings = Config.get_settings()
    assert settings.max_concurrent == 0
    assert settings.prune_days == 5
    assert settings.models["low"]["variant"] == "low"
    assert Config.run_models(settings)["medium"] == settings.models["head"]

    view
    |> form("#settings-form", settings: %{models: %{low: %{model: ""}}})
    |> render_change(%{"_target" => ["settings", "models", "low", "model"]})

    refute has_element?(view, "#variant-low")

    view
    |> form("#settings-form", settings: %{models: %{low: %{model: ""}}})
    |> render_submit()

    refute Map.has_key?(Config.get_settings().models, "low")
  end

  test "the size suggestions model is one of opencode's decision models, or off", %{
    conn: conn,
    tmp_dir: dir
  } do
    stub_github()
    start_workers(dir)
    settings_fixture()
    {:ok, view, _} = live(conn, ~p"/config")

    # Only decision models are offered for it, and only chat models for the roles.
    assert has_element?(view, "#classifier-model option[value='']", "Off")
    refute has_element?(view, "#classifier-model option[selected]")
    assert has_element?(view, "#classifier-model option[value='faux/decider-1']")
    refute has_element?(view, "#classifier-model option[value='faux/faux-1']")
    refute has_element?(view, "#model-head option[value='faux/decider-1']")

    view
    |> form("#settings-form", settings: %{classifier_model: "faux/decider-1"})
    |> render_submit()

    assert Config.get_settings().classifier_model == %{
             "providerID" => "faux",
             "id" => "decider-1"
           }

    assert has_element?(view, "#classifier-model option[value='faux/decider-1'][selected]")

    # A saved model opencode no longer lists stays chosen.
    settings_fixture(%{classifier_model: %{"providerID" => "gone", "id" => "decider"}})
    {:ok, view, _} = live(conn, ~p"/config")
    assert has_element?(view, "#classifier-model option[value='gone/decider'][selected]")

    view |> form("#settings-form", settings: %{classifier_model: ""}) |> render_submit()
    assert Config.get_settings().classifier_model == nil
  end

  test "delete failures remain visible and preserve records", %{conn: conn, tmp_dir: dir} do
    stub_github()
    start_workers(dir)
    project = project_fixture()
    run_fixture(project, "shop-99")
    {:ok, view, _} = live(conn, ~p"/config")

    view |> element("#confirm-delete-repo-#{project.repo_id}-confirm") |> render_click()
    assert has_element?(view, "#flash-error", "This repository is used by a project")
    assert has_element?(view, "#edit-repo-#{project.repo_id}")
    view |> element("#confirm-delete-project-#{project.id}-confirm") |> render_click()
    assert has_element?(view, "#flash-error", "This project has runs and cannot be deleted")
    assert has_element?(view, "#edit-project-#{project.id}")
  end
end
