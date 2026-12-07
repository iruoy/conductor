defmodule Conductor.Text do
  @moduledoc """
  Cutting text to a number of bytes without splitting a character: text that is not valid UTF-8 cannot be sent to
  the page. A cut drops the bytes of a character it would split (at most three at the end, continuation bytes at
  the start).
  """

  @doc "The first `max` bytes of `text`, up to the last whole character."
  def first_bytes(text, max) when byte_size(text) <= max, do: text
  def first_bytes(text, max), do: whole_end(binary_part(text, 0, max), 3)

  @doc "The last `max` bytes of `text`, from the first whole character."
  def last_bytes(text, max) when byte_size(text) <= max, do: text

  def last_bytes(text, max),
    do: whole_start(binary_part(text, byte_size(text) - max, max))

  defp whole_end(text, 0), do: text

  defp whole_end(text, tries) do
    if text == "" or String.valid?(text),
      do: text,
      else: whole_end(binary_part(text, 0, byte_size(text) - 1), tries - 1)
  end

  defp whole_start(<<byte, rest::binary>>) when byte in 0x80..0xBF, do: whole_start(rest)
  defp whole_start(text), do: text
end
