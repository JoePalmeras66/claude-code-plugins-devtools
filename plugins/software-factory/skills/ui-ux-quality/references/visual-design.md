# Visual design

A broken project rule is `design`. Without a rule it is `heuristic` if it hinders the task, else `aesthetic`.

**Hierarchy**
- Is the most important thing on the screen seen first, and is there one primary action?
- Do size, weight and colour rank the content in the same way on all screens?

**Typography and spacing**
- Few text sizes, all from the project's scale; body text at least 16 px on the web.
- Lines of about 45 to 75 characters for running text.
- Related things stand closer together than unrelated ones; spacing comes from the scale.

**Design tokens**
- Are colours, sizes, radii and shadows taken from the tokens, without values of their own in the changed files?
- Do web and mobile use the same token for the same meaning?
- Do states (hover, focus, disabled, error) use the tokens meant for them?

**Cognitive load**
- How many decisions does the screen ask for at once? Could some come later or have a default?
- Are long forms and lists grouped under headings?

**Interaction effort**
- Count the steps and entries of the main task. Which one could be dropped?

**States**
- Do loading, empty, error and success each have a designed look?
- Do long names and large numbers fit?
