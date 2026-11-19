# Skill corpus and reference linter (test-only, not shipped).
# Usage: source this file, then:
#   skill_corpus <skill-dir>                    corpus of one skill on stdout
#   skill_corpus_tree <skills-dir> <dest-dir>   <dest-dir>/<name>/SKILL.md per skill
#   skill_reference_lint <skill-dir>            reference rules, see below
#
# A skill keeps its core in SKILL.md and moves detail sections verbatim into
# flat files references/<name>.md. SKILL.md links each reference from exactly
# one trigger line that starts with 'Read when ' and contains exactly one link
# '[references/<name>.md](references/<name>.md)'. The corpus is SKILL.md with
# the content of each triggered reference (minus its '# ' title line) inlined
# directly after its trigger line, CR stripped, so text contracts and section
# ranges written against the old monolithic SKILL.md keep working.
#
# skill_reference_lint prints one 'skill-reference: <rule>: <file>' line per
# violation and returns 1 when there is any, 0 otherwise. Rules:
#   orphan_reference   a reference file without a trigger line
#   missing_reference  a trigger whose link target does not exist, or a
#                      'Read when ' line without exactly one reference link
#   duplicate_trigger  a reference with more than one trigger line, or two
#                      triggers with the same condition text
#   nested_reference   a reference that names another references/ file
#   heading_level      a reference whose first line is not '# <Title>' or that
#                      has another level 1 or 2 heading outside code fences
#   subdirectory       a directory or a file not named [a-z0-9-]+.md below
#                      references/
#   core_lines         SKILL.md has more than 500 lines
#   core_bytes         SKILL.md has more than 20480 bytes (CR stripped)

skill_corpus_max_lines=500
skill_corpus_max_bytes=20480

# Prints the reference name of a trigger line, or nothing when the line is no
# well-formed trigger (exactly one reference link).
_skill_corpus_trigger_target() {
  local line="$1" count
  [[ $line == 'Read when '* ]] || return 0
  count="$(grep -oE '\[references/[^]]*\]\(references/[^)]*\)' <<<"$line" | wc -l | tr -d ' ')"
  [[ $count == 1 ]] || return 0
  grep -oE '\]\(references/[^)]*\)' <<<"$line" | sed -E 's/^\]\(references\/(.*)\)$/\1/'
}

skill_corpus() {
  local dir="${1:?skill_corpus: skill dir required}" line target
  [[ -f $dir/SKILL.md ]] || { printf 'skill_corpus: missing %s/SKILL.md\n' "$dir" >&2; return 1; }
  while IFS= read -r line || [[ -n $line ]]; do
    line="${line%$'\r'}"
    printf '%s\n' "$line"
    target="$(_skill_corpus_trigger_target "$line")"
    if [[ -n $target && -f $dir/references/$target ]]; then
      tr -d '\r' <"$dir/references/$target" | sed '1{/^# /d;}'
    fi
  done <"$dir/SKILL.md"
}

skill_corpus_tree() {
  local src="${1:?skill_corpus_tree: skills dir required}" dest="${2:?skill_corpus_tree: dest dir required}" skill name
  for skill in "$src"/*/; do
    skill="${skill%/}"
    [[ -f $skill/SKILL.md ]] || continue
    name="${skill##*/}"
    mkdir -p "$dest/$name"
    skill_corpus "$skill" >"$dest/$name/SKILL.md" || return 1
  done
}

skill_reference_lint() {
  local dir="${1:?skill_reference_lint: skill dir required}" core="$1/SKILL.md"
  local violations=0 line target cond lines bytes ref name entry n first fence
  local -A trigger_count=() cond_seen=()
  _skill_reference_violation() { printf 'skill-reference: %s: %s\n' "$1" "$2"; violations=1; }

  [[ -f $core ]] || { _skill_reference_violation missing_reference "$core"; return 1; }

  while IFS= read -r line || [[ -n $line ]]; do
    line="${line%$'\r'}"
    [[ $line == 'Read when '* ]] || continue
    target="$(_skill_corpus_trigger_target "$line")"
    if [[ -z $target ]]; then
      _skill_reference_violation missing_reference "$core"
      continue
    fi
    if [[ ! -f $dir/references/$target ]]; then
      _skill_reference_violation missing_reference "$dir/references/$target"
      continue
    fi
    trigger_count[$target]=$(( ${trigger_count[$target]:-0} + 1 ))
    cond="$(sed -E 's/\[references\/[^]]*\]\(references\/[^)]*\)//' <<<"$line")"
    if [[ -n ${cond_seen[$cond]:-} ]]; then
      _skill_reference_violation duplicate_trigger "$dir/references/$target"
    fi
    cond_seen[$cond]=1
  done <"$core"

  if [[ -d $dir/references ]]; then
    while IFS= read -r entry; do
      [[ -n $entry ]] || continue
      name="${entry#"$dir/references/"}"
      if [[ -d $entry || $name == */* ]] || ! LC_ALL=C grep -Eq '^[a-z0-9-]+\.md$' <<<"$name"; then
        _skill_reference_violation subdirectory "$entry"
      fi
    done < <(find "$dir/references" -mindepth 1 | LC_ALL=C sort)

    for ref in "$dir"/references/*.md; do
      [[ -f $ref ]] || continue
      name="${ref##*/}"
      LC_ALL=C grep -Eq '^[a-z0-9-]+\.md$' <<<"$name" || continue
      n="${trigger_count[$name]:-0}"
      if (( n == 0 )); then
        _skill_reference_violation orphan_reference "$ref"
      elif (( n > 1 )); then
        _skill_reference_violation duplicate_trigger "$ref"
      fi
      if tr -d '\r' <"$ref" | grep -E 'references/[A-Za-z0-9_.-]+' >/dev/null; then
        _skill_reference_violation nested_reference "$ref"
      fi
      first="$(head -n 1 "$ref" | tr -d '\r')"
      if [[ ! $first =~ ^#\ [^[:space:]] ]]; then
        _skill_reference_violation heading_level "$ref"
      elif tr -d '\r' <"$ref" | awk 'NR == 1 { next } /^[[:space:]]*(```|~~~)/ { fence = !fence; next } !fence && /^##? / { bad = 1 } END { exit bad ? 0 : 1 }'; then
        _skill_reference_violation heading_level "$ref"
      fi
    done
  fi

  lines="$(tr -d '\r' <"$core" | wc -l | tr -d ' ')"
  bytes="$(tr -d '\r' <"$core" | wc -c | tr -d ' ')"
  (( lines <= skill_corpus_max_lines )) || _skill_reference_violation core_lines "$core"
  (( bytes <= skill_corpus_max_bytes )) || _skill_reference_violation core_bytes "$core"

  unset -f _skill_reference_violation
  (( violations == 0 ))
}
