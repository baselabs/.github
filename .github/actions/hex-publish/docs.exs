[work] = System.argv()
project = Mix.Project.config()

docs =
  case project[:docs] do
    read when is_function(read, 0) -> read.()
    nil -> []
    options -> options
  end

source_ref = docs[:source_ref]
File.write!(Path.join(work, "source-ref.json"), JSON.encode!(source_ref))

# Pass the evaluated options to ExDoc so the receipt and the rendered docs use the same value.
Mix.Tasks.Docs.run(
  ["--warnings-as-errors", "--output", Path.join(work, "docs")],
  Keyword.put(project, :docs, docs)
)
