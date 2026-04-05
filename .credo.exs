%{
  configs: [
    %{
      name: "default",
      strict: true,
      files: %{included: ["lib/", "test/"], excluded: ["_build/", "deps/"]},
      checks: [
        {Credo.Check.Readability.MaxLineLength, max_length: 120}
      ]
    }
  ]
}
