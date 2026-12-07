defmodule Conductor.TextTest do
  use ExUnit.Case, async: true
  alias Conductor.Text

  test "printable drops colours, cursor moves and control characters" do
    assert Text.printable("\e[31merror\e[0m: \e[1mbad\e[22m\a\n\tnext") == "error: bad\n\tnext"

    assert Text.printable("\e]0;title\atext \e]8;;https://x.test\e\\link\e]8;;\e\\") ==
             "text link"

    assert Text.printable("line\r\nnext") == "line\nnext"
    assert Text.printable("10%\r50%\r100%\ndone") == "100%\ndone"
    assert Text.printable(nil) == nil
  end

  test "cuts text to a number of bytes without splitting a character" do
    assert Text.first_bytes("añb", 2) == "a"
    assert Text.last_bytes("añb", 2) == "b"
    assert Text.last_bytes("añb", 3) == "ñb"
  end
end
