# jq normalizes duplicate keys and some invalid values during parsing.
def strict_report:
  def hex: "[0-9a-fA-F]";
  def unicode_escape:
    "u(?:[0-9a-cA-Ce-fE-F]\(hex){3}|[dD][0-7]\(hex){2}|[dD][89a-bA-B]\(hex){2}\\\\u[dD][c-fC-F]\(hex){2})";
  def string_token:
    "\"(?:[^\"\\\\\u0000-\u001f]|\\\\(?:[\"\\\\/bfnrt]|\(unicode_escape)))*\"";
  def number_token:
    "-?(?:0|[1-9][0-9]*)(?:\\.[0-9]+)?(?:[eE][+-]?[0-9]+)?";
  def tokens:
    [scan("\(string_token)|\(number_token)|true|false|null|[^ \t\r\n]")];

  def after_value($tokens; $i):
    def after_array($at):
      after_value($tokens; $at) as $next
      | if $tokens[$next] == "," then after_array($next + 1)
        elif $tokens[$next] == "]" then $next + 1
        else error("expected comma or end of array") end;
    def after_object($at; $seen):
      if (($tokens[$at] // "") | test("^\".") | not) or $tokens[$at + 1] != ":" then
        error("expected object member")
      else
        ($tokens[$at] | fromjson) as $key
        | if $seen | has($key) then error("duplicate object key") else . end
        | after_value($tokens; $at + 2) as $next
        | if $tokens[$next] == "," then after_object($next + 1; $seen + {($key): true})
          elif $tokens[$next] == "}" then $next + 1
          else error("expected comma or end of object") end
      end;
    $tokens[$i] as $token
    | if $token == "{" then
        if $tokens[$i + 1] == "}" then $i + 2 else after_object($i + 1; {}) end
      elif $token == "[" then
        if $tokens[$i + 1] == "]" then $i + 2 else after_array($i + 1) end
      elif $token == "null" or $token == "true" or $token == "false" then $i + 1
      elif ($token // "") | test("^\".") then $i + 1
      elif ($token // "") | test("\\A\(number_token)\\z") then
        if ($token | test("^-?[0-9]{309,}$") or (tonumber | isfinite | not)) then
          error("JSON number outside the supported range")
        else $i + 1 end
      else error("invalid JSON value") end;

  tokens as $tokens
  | if $tokens[0] == "{" and after_value($tokens; 0) == ($tokens | length)
    then fromjson else error("expected one JSON object") end
  | if has("design_deltas") and (.design_deltas | type) != "array"
    then error("expected array-valued design_deltas") else . end;
