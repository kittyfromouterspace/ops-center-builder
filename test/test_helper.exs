# The real-bubblewrap integration tests need `bwrap` on this machine. Without
# it they are excluded (reported by ExUnit as excluded, not passed).
exclude =
  if System.find_executable("bwrap") do
    []
  else
    IO.puts("bwrap not found: excluding :bwrap sandbox integration tests")
    [:bwrap]
  end

ExUnit.start(exclude: exclude)
