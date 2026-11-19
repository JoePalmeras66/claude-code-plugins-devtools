# Static linter for skill frontmatter (test-only, not shipped).
# Usage: source this file, then: skill_frontmatter_lint <path/to/<skill>/SKILL.md>
# Prints one 'skill-frontmatter: <rule>: <file>' line per violation and returns
# 1 when there is any, 0 otherwise. Rules: frontmatter, unknown_field, name,
# description, invocation_value, invocation_policy.

# Top-level fields of the frontmatter reference table at
# https://code.claude.com/docs/en/skills (checked 2026-10-28).
skill_frontmatter_allowed_fields=(
  name description when_to_use argument-hint arguments
  disable-model-invocation user-invocable allowed-tools disallowed-tools
  model effort context agent background hooks paths shell
  metadata license compatibility
)

# Body patterns that mutate Git, GitHub or settings; such a skill must not be
# model-invocable.
skill_frontmatter_mutation_pattern='git push|git commit|gh pr (create|merge)|gh issue (create|close)|atomic-pr\.sh|close-issue\.sh|settings\.json'

# Strips one pair of matching surrounding quotes and surrounding blanks.
_skill_frontmatter_unquote() {
  local v="$1"
  v="${v#"${v%%[![:space:]]*}"}"
  v="${v%"${v##*[![:space:]]}"}"
  if [[ ${#v} -ge 2 && ( ( $v == \"*\" ) || ( $v == \'*\' ) ) ]]; then
    v="${v:1:${#v}-2}"
  fi
  printf '%s' "$v"
}

skill_frontmatter_lint() {
  local file="$1" rc=0 line n=0 closing=0 key value allowed known
  local -a front=() body=() keys=()
  local -A values=()

  report() { printf 'skill-frontmatter: %s: %s\n' "$1" "$file"; rc=1; }

  if [[ ! -f $file ]]; then
    report frontmatter
    unset -f report
    return 1
  fi

  while IFS= read -r line || [[ -n $line ]]; do
    line="${line%$'\r'}"
    n=$((n + 1))
    if (( n == 1 )); then
      [[ $line == '---' ]] || break
      continue
    fi
    if (( closing == 0 )); then
      if [[ $line == '---' ]]; then
        closing=$n
      else
        front+=("$line")
      fi
    else
      body+=("$line")
    fi
  done < "$file"

  if (( closing == 0 )); then
    report frontmatter
    unset -f report
    return 1
  fi

  for line in "${front[@]}"; do
    [[ $line =~ ^([^[:space:]#][^:]*):(.*)$ ]] || continue
    key="${BASH_REMATCH[1]}"
    value="$(_skill_frontmatter_unquote "${BASH_REMATCH[2]}")"
    keys+=("$key")
    values[$key]="$value"
  done

  for key in "${keys[@]}"; do
    known=false
    for allowed in "${skill_frontmatter_allowed_fields[@]}"; do
      [[ $key == "$allowed" ]] && { known=true; break; }
    done
    if [[ $known == false ]]; then
      report unknown_field
      break
    fi
  done

  # name
  value="${values[name]-}"
  if [[ -z ${values[name]+x} ]] \
    || ! [[ $value =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] \
    || (( ${#value} > 64 )) \
    || [[ $value != "$(basename -- "$(dirname -- "$file")")" ]] \
    || [[ $value == *anthropic* || $value == *claude* ]]; then
    report name
  fi

  # description: single line (no block scalar), 1-1024 chars, no angle
  # brackets, third-person first word, a 'Use when' trigger.
  value="${values[description]-}"
  if [[ -z ${values[description]+x} ]] \
    || [[ -z $value || $value == '|'* || $value == '>'* ]] \
    || (( ${#value} > 1024 )) \
    || [[ $value == *'<'* || $value == *'>'* ]] \
    || ! [[ ${value%%[[:space:]]*} =~ ^[A-Z][a-z]+s$ ]] \
    || [[ $value != *'Use when'* ]]; then
    report description
  fi

  # invocation_value
  for key in disable-model-invocation user-invocable; do
    if [[ -n ${values[$key]+x} && ${values[$key]} != true && ${values[$key]} != false ]]; then
      report invocation_value
      break
    fi
  done

  # invocation_policy
  if (( ${#body[@]} > 0 )) && printf '%s\n' "${body[@]}" | grep -E -- "$skill_frontmatter_mutation_pattern" >/dev/null; then
    if [[ ${values[disable-model-invocation]-} != true || ${values[user-invocable]-} == false ]]; then
      report invocation_policy
    fi
  fi

  unset -f report
  return "$rc"
}
