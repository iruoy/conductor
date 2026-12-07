defmodule Conductor.OpenCode.Feed do
  @moduledoc """
  What Conductor reads from an opencode session's messages: how its last execution ended, the agent's final answer
  and verdict, and its question forms as text.
  """

  @doc """
  Whether a message may still change: an assistant message or shell command that has not completed, or a running
  compaction. An idle message after it means the execution ended, so the runner stops asking then.
  """
  def open?(%{"type" => type} = message) when type in ~w(assistant shell),
    do: is_nil(get_in(message, ["time", "completed"]))

  def open?(%{"type" => "compaction", "status" => "running"}), do: true
  def open?(_message), do: false

  @doc """
  A message as Conductor stores it: as opencode sent it, without provider-native reasoning data (signatures and
  encrypted reasoning, which only the provider can use).
  """
  def clean(message) when is_map(message) do
    message
    |> Map.delete("native")
    |> Map.new(fn
      {"content", parts} when is_list(parts) ->
        {"content", Enum.map(parts, &Map.delete(&1, "native"))}

      pair ->
        pair
    end)
  end

  @doc """
  The text of the session's last answer since it was last told something, or `nil` when it has none: an answer
  from an earlier turn does not end this one, nor does one from before the execution's start (the `idle` marker
  of the execution before it, as when subagents wake the agent). Its text parts are separate lines.
  """
  def last_answer(messages) do
    messages
    |> Enum.reverse()
    |> Enum.drop_while(&(&1["type"] == "idle"))
    |> Enum.take_while(&(&1["type"] not in ["user", "idle"]))
    |> Enum.find_value(fn
      %{"type" => "assistant", "content" => content} ->
        text = text(content)

        if String.trim(text) != "", do: text

      _ ->
        nil
    end)
  end

  @doc "The text parts of a message's content (or a tool result's), one per line."
  def text(content) when is_list(content) do
    content
    |> Enum.filter(&(&1["type"] == "text" and is_binary(&1["text"])))
    |> Enum.map_join("\n", & &1["text"])
  end

  def text(text) when is_binary(text), do: text
  def text(_content), do: ""

  @doc "The id of the session's last assistant message, or `nil`."
  def last_answer_id(messages) do
    messages |> Enum.reverse() |> Enum.find_value(&(&1["type"] == "assistant" && &1["id"]))
  end

  @doc """
  How the session's last execution ended, from its last `idle` message: `:succeeded`, `{:failed, reason}`,
  `:interrupted`, or `:unknown` when it has not ended since it was last told something.
  """
  def outcome(messages) do
    case List.last(messages) do
      %{"type" => "idle", "outcome" => "succeeded"} ->
        :succeeded

      %{"type" => "idle", "outcome" => "failed"} = idle ->
        {:failed, get_in(idle, ["error", "message"]) || "failed"}

      %{"type" => "idle"} ->
        :interrupted

      _ ->
        :unknown
    end
  end

  @doc "Whether a session stopped in the middle: told something or answering, with no `idle` marker after it."
  def interrupted?(messages) do
    case List.last(messages) do
      nil -> false
      %{"type" => "idle", "outcome" => outcome} -> outcome == "interrupted"
      _ -> true
    end
  end

  @doc "The verdict in the agent's final answer: its last `DONE` or `FAILED: reason` line."
  def parse_verdict(text) do
    text
    |> String.split("\n")
    |> Enum.map(&clean_line/1)
    |> Enum.reverse()
    |> Enum.find_value(fn line ->
      cond do
        line =~ ~r/^DONE\b/ ->
          %{outcome: "completed", error: nil}

        match = Regex.run(~r/^FAILED\b:?\s*(.*)$/, line) ->
          reason = Enum.at(match, 1)

          %{
            outcome: "failed",
            error: if(reason == "", do: "the agent reported a failure", else: reason)
          }

        true ->
          nil
      end
    end)
  end

  defp clean_line(line), do: line |> String.trim() |> String.replace(~r/^[*_`#\s]+|[*_`\s]+$/, "")

  @doc "A question form as plain text: each field's title and description, and its options."
  def form_text(%{"fields" => fields}) do
    Enum.map_join(fields, "\n\n", fn field ->
      options =
        for %{"label" => label} = option <- field["options"] || [],
            do:
              "- #{label}" <>
                if(option["description"], do: ": #{option["description"]}", else: "")

      [field["title"], field["description"] | options]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join("\n")
    end)
  end

  @doc "A form reply as text: one `title: value` line per answered field."
  def reply_text(%{"fields" => fields}, reply) do
    fields
    |> Enum.flat_map(fn field ->
      case reply[field["key"]] do
        nil -> []
        "" -> []
        value -> ["#{field["title"] || field["key"]}: #{value_text(value)}"]
      end
    end)
    |> Enum.join("\n")
  end

  defp value_text(values) when is_list(values), do: Enum.join(values, ", ")
  defp value_text(true), do: "yes"
  defp value_text(false), do: "no"
  defp value_text(value), do: to_string(value)
end
