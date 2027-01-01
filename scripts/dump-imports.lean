import Lean

open Lean

/--
Reads a TSV file of `<source path>\t<module name>` lines and prints one line per module:
`<module name>\t<import 1>,<import 2>,...`.
Uses Lean's own import parser so `public import`, `meta import`, comments and string literals are
handled exactly like the compiler handles them.
-/
def main (args : List String) : IO Unit := do
  let input ← match args with
    | input :: _ => pure input
    | [] => throw (IO.userError "usage: dump-imports.lean <module-list.tsv>")
  let lines ← IO.FS.readFile input
  for line in lines.splitOn "\n" do
    if line.isEmpty then continue
    let (path, module) ← match line.splitOn "\t" with
      | [path, module] => pure (path, module)
      | _ => throw (IO.userError s!"invalid module-list line: {line}")
    let content ← IO.FS.readFile path
    let header ← parseImports' content module
    let mut imports : Array String := #[]
    for imp in header.imports do
      let name := imp.module.toString
      unless imports.contains name do
        imports := imports.push name
    IO.println s!"{module}\t{",".intercalate imports.toList}"
