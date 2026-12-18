# Dependency review, 18 December 2026

The baseline is `main` at `c56db8b`. The table lists every stable Hex release after the locked version
through the new lock, including transitive packages. The existing Mix constraints admit all 17 updates.
The pinned asset tools and vendored libraries were already current (esbuild 0.28.2, Tailwind CSS 4.3.5,
daisyUI 5.8.3, Heroicons 2.2.0 and topbar 3.0.1).

## OpenCode

Conductor starts the executable on `PATH`. The runner merged on 7 December, so the review starts at
[2.4.5](https://github.com/anomalyco/opencode/releases/tag/v2.4.5), the release available then.
The executable used for verification was 2.6.4. The upstream release history skips 2.6.2.

| Release | Impact on Conductor |
| --- | --- |
| [2.4.6](https://github.com/anomalyco/opencode/releases/tag/v2.4.6) | Resume during session cleanup is fixed upstream. Keep the runner's reconnect and descendant discovery. Disable the session interrupt plugin because Conductor owns cancellation. |
| [2.5.0](https://github.com/anomalyco/opencode/releases/tag/v2.5.0) | Identical remote MCP servers can share a connection across worktrees. Use [stateless discovery](https://modelcontextprotocol.io/specification/2026-07-28/server/discover), validate [HTTP metadata](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http) and cache only the fixed catalog. Resolve the calling session on every status update. The new plugin source rules need no external allowlist here. |
| [2.5.1](https://github.com/anomalyco/opencode/releases/tag/v2.5.1) | Provider refusals and quota failures have clearer outcomes. Keep provider errors visible and let OpenCode own its SQLite schema. |
| [2.6.0](https://github.com/anomalyco/opencode/releases/tag/v2.6.0) | Enable two levels of delegation. Give each child access to its run's three agents and reserve human questions for the head. Disable plugins that expose cross-session actions and worktree management. Display the provider's OAuth notice. A foreground shell can continue in the background after ten minutes, so a completed tool call alone cannot establish exit status. |
| [2.6.1](https://github.com/anomalyco/opencode/releases/tag/v2.6.1) | Desktop and Web client fixes require no changes to the headless server integration. |
| [2.6.3](https://github.com/anomalyco/opencode/releases/tag/v2.6.3) | Late MCP responses and Claude scratch space are handled upstream. Keep the server's isolated data directories. |
| [2.6.4](https://github.com/anomalyco/opencode/releases/tag/v2.6.4) | Keep both ends of long shell output and show the catalog's default reasoning variant without saving an override. Req's streamed response handler does not request gzip. Conditional catalog GETs are optional and would require retaining the corresponding response bodies. |

The server API comparison covered 2.4.5, 2.5.1 and 2.6.4. The routes Conductor calls remain available.
The existing Basic username is correct. Keep retrying empty catalogs during startup, as a fresh server
can return its built-in agents before it loads the run's agents and provider models.

## Mix packages

| Package and source | Previous | Releases reviewed | Application impact |
| --- | --- | --- | --- |
| [ash](https://github.com/ash-project/ash/blob/v3.42.1/CHANGELOG.md) | 3.40.1 | 3.41.0, 3.42.0, 3.42.1 | Authorization fixes cover filters, calculations, bulk actions and omitted options. Keep domain interfaces and defaults. No schema change. |
| [ash_phoenix](https://github.com/ash-project/ash_phoenix/blob/v2.3.27/CHANGELOG.md) | 2.3.26 | 2.3.27 | FilterForm field policies and nested row matching are fixed. Settings and project forms need no workaround. |
| [bandit](https://hexdocs.pm/bandit/1.16.0/changelog.html) | 1.15.0 | 1.16.0 | Accept the updated compression and header defaults. Phoenix owns WebSocket shutdown. |
| [decimal](https://github.com/ericmj/decimal/blob/v3.2.1/CHANGELOG.md) | 3.2.0 | 3.2.1 | Bounds costly numeric parsing and fixes rounding and formatting edge cases. No direct calls. |
| [erlexec](https://github.com/saleyn/erlexec/compare/2.6.4...2.7.0) | 2.6.4 | 2.6.7, 2.6.8, 2.7.0 | Reviewed the full diff history including the 2.6.5 tag. Rebuild the native port together with its Erlang module for the new output framing. Workspace setup already handles variable chunks, monitors the process group and retains partial output on timeout. |
| [hpax](https://github.com/elixir-mint/hpax/blob/v1.1.1/CHANGELOG.md) | 1.1.0 | 1.1.1 | Header retention, table size limits and never-indexed fields are handled by the HTTP stack. |
| [lazy_html](https://github.com/dashbitco/lazy_html/blob/v0.1.17/CHANGELOG.md) | 0.1.16 | 0.1.17 | Lexbor 3.0.1 and scheduler improvements leave existing LiveView test selectors intact. |
| [mdex](https://github.com/leandrocp/mdex/blob/v0.15.2/CHANGELOG.md) | 0.15.1 | 0.15.2 | Keep default style filtering and the narrow disabled-checkbox exception. Unicode handling improves upstream. |
| [mdex_native](https://github.com/leandrocp/mdex_native/blob/v0.4.0/CHANGELOG.md) | 0.3.6 | 0.3.7, 0.3.8, 0.4.0 | Includes Comrak and Lumis changes, invalid input handling and breaking native option validation. The transcript uses the public MDEx wrapper and never constructs native options directly. |
| [mint](https://github.com/elixir-mint/mint/blob/v1.12.1/CHANGELOG.md) | 1.11.0 | 1.12.0, 1.12.1 | Keep TLS trust and framing fixes. The new 30-second send timeout leaves the event stream's long receive timeout intact. |
| [phoenix](https://github.com/phoenixframework/phoenix/blob/v1.8.19/CHANGELOG.md) | 1.8.17 | 1.8.18, 1.8.19 | Socket decoding limits, path validation and corrected client files. Run IDs are valid path segments. Rebuild the JavaScript bundle. |
| [phoenix_live_view](https://github.com/phoenixframework/phoenix_live_view/blob/v1.2.18/CHANGELOG.md) | 1.2.16 | 1.2.17, 1.2.18 | Token and upload checks, input focus and component removal fixes. Exercise the settings and sign-in forms with the updated client. |
| [plug](https://github.com/elixir-plug/plug/blob/v1.20.6/CHANGELOG.md) | 1.20.4 | 1.20.5, 1.20.6 | Parser limits and stricter CSRF URL checks apply upstream. No deprecated query decoder or multipart callback use. The MCP plug keeps its own request size limit. |
| [postgrex](https://github.com/elixir-ecto/postgrex/blob/v0.23.1/CHANGELOG.md) | 0.23.0 | 0.23.1 | SCRAM and channel binding checks tightened. Existing Repo settings work with fresh local databases. |
| [sourceror](https://github.com/doorgan/sourceror/blob/v1.13.1/CHANGELOG.md) | 1.13.0 | 1.13.1 | Range, charlist and trailing comment handling affect development tooling. No runtime change. |
| [websock](https://hexdocs.pm/websock/0.5.4/changelog.html) | 0.5.3 | 0.5.4 | The new shutdown callback is optional. Conductor uses Phoenix's socket implementation. |
| [yaml_elixir](https://github.com/KamilLelonek/yaml-elixir/compare/v2.13.0...v2.13.1) | 2.13.0 | 2.13.1 | YAML merge precedence and literal key fixes require no changes to Conductor's configuration. |
