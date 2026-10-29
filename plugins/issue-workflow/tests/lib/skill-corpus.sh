# Expanded skill corpus for tests that read skill text (issue #110).
# A skill keeps a small core SKILL.md and moves detail into references/<name>.md, each linked by
# exactly one trigger line:
#   Read when <condition>: [references/<name>.md](references/<name>.md) <!-- load: <tag>[,<tag>] -->
# The corpus is SKILL.md with the content of each trigger line's reference inserted directly after
# that trigger line, so section ranges (`## N.` … `## M.`) and sentence greps keep working on the
# text a run can load. Without trigger lines the corpus is byte-identical to SKILL.md.
# Usage: source this file from the tests/lib directory.

# The extended regular expression of one trigger line; group 1 is the condition, group 2 the name,
# group 3 the comma-separated load tags.
SKILL_TRIGGER_ERE='^Read when (.+): \[references/([A-Za-z0-9._-]+)\.md\]\(references/[A-Za-z0-9._-]+\.md\) <!-- load: ([a-z]+(,[a-z]+)*) -->$'

# skill_trigger_lines <skill_md>: print `<name>\t<tags>\t<line>` for every trigger line, in file order.
skill_trigger_lines() {
  local skill_md="$1"

  [[ -f $skill_md ]] || { printf 'skill_trigger_lines: no such file %s\n' "$skill_md" >&2; return 1; }
  tr -d '\r' <"$skill_md" | trigger_ere="$SKILL_TRIGGER_ERE" awk 'BEGIN { ere = ENVIRON["trigger_ere"] }
    $0 ~ ere {
      line = $0
      name = line; sub(/^[^[]*\[references\//, "", name); sub(/\.md\].*$/, "", name)
      tags = line; sub(/^.*<!-- load: /, "", tags); sub(/ -->$/, "", tags)
      printf "%s\t%s\t%d\n", name, tags, NR
    }
  '
}

# skill_corpus <plugin_root> <skill> <tmp>: write <tmp>/corpus/skills/<skill>/SKILL.md (the path
# suffix stays skills/<skill>/SKILL.md) and echo its path. A trigger whose reference is missing
# fails, so a dangling link never yields a silently shorter corpus.
skill_corpus() {
  local plugin_root="$1" skill="$2" tmp="$3" src dir out name

  src="$plugin_root/skills/$skill/SKILL.md"
  dir="$plugin_root/skills/$skill"
  out="$tmp/corpus/skills/$skill/SKILL.md"
  [[ -f $src ]] || { printf 'skill_corpus: no such skill %s\n' "$src" >&2; return 1; }
  while IFS=$'\t' read -r name _ _; do
    [[ -f $dir/references/$name.md ]] \
      || { printf 'skill_corpus: %s links missing references/%s.md\n' "$src" "$name" >&2; return 1; }
  done < <(skill_trigger_lines "$src")
  mkdir -p "$(dirname "$out")"
  trigger_ere="$SKILL_TRIGGER_ERE" awk -v dir="$dir" 'BEGIN { ere = ENVIRON["trigger_ere"] }
    {
      print
      check = $0; sub(/\r$/, "", check)
      if (check ~ ere) {
        name = check; sub(/^[^[]*\[references\//, "", name); sub(/\.md\].*$/, "", name)
        ref = dir "/references/" name ".md"
        while ((getline row < ref) > 0) print row
        close(ref)
      }
    }
  ' "$src" >"$out"
  printf '%s\n' "$out"
}
