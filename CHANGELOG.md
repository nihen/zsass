# Changelog

All notable changes to this project will be documented in this file.
The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## Unreleased

### Fixed
- Appending to a string in a loop, as `$s: $s + "x"` or `$s: "#{$s}x"`, no
  longer keeps a copy of every step. 40,000 appends of 8 bytes reached the
  memory limit; they now take about 10 MB.

## 0.5.11 (2026-12-31)

### Added
- The deprecations of Dart Sass 1.109.0 are known and reported: `color-opacity`
  and `meta-escape`. `--fatal-deprecation=1.109.0` includes them.
- More deprecated uses are warned about, as the official CLI does: `new-global`,
  `duplicate-var-flags`, `elseif`, `with-private`, `function-name`,
  `call-string` and `color-module-compat`; `color-functions` for
  `color.red()` and the other channel functions; `misplaced-rest` for a
  positional argument after a rest argument; `function-units` for the weight
  of `color.mix()` and `color.invert()`, `$alpha` of `color.change()` and the
  hue of `color.hwb()`; `slash-div` for a division given to a rest parameter
  or in `with (...)`; `bogus-combinators` for the arguments of the
  `sass:selector` functions, for a selector with `@extend`, and for a pseudo
  selector such as `:is(> a)`; `global-builtin` for a function that
  `meta.call()` calls, and for `call()` itself.
- Expressions in the interpolations of selectors and property names and in the
  arguments of `@include`, and global functions in `with (...)`, are warned
  about like others.

### Fixed
- A positional argument written after a rest argument keeps its place among the
  positional ones: `f(1, $list..., 9)` passes `1, 9` and then the list.
- `rgb()` and `rgba()` called with a rest argument or through `meta.call()`
  return a color, not text: `color.red(rgb(1 2 3...))` was an error.
- `1/2` in a list given as a rest argument is a number for the function it is
  given to: `rgb(1/2 3 4...)` was an error.
- `:host(> a)`, `:nth-child(2n of > a)`, `:is(:not(> a))` and other pseudo
  selectors with a misplaced combinator are omitted from the CSS.
- A selector such as `a + ~ b` is omitted also in a stylesheet with `@extend`.
- One selector of a list that misuses combinators does not keep the others of
  the list from extending: `.a, .b + {@extend .c}`. One that ends with a
  combinator extends what a selector follows: `.z >` with `@extend .c` gives
  `.z > .d` for `.c .d`.
- `.a .b` extended by `> .c` gives `.a > .c`, not `> .a .c`.
- `selector.extend()` and `selector.replace()` refuse to extend a selector with
  a combinator, such as `> .a`.
- `selector.replace()` leaves a selector as it is when the replacement does not
  fit there: `.c > .d` with `.z >` for `.c`.
- `selector.simple-selectors()` accepts one compound selector only.
- `color.invert()` with `$space: hsl` or `hwb` gives the color in the space it
  was in.
- `color.invert()` does not accept text such as `var(--c)`, which the global
  `invert()` does.
- `meta.get-function()` takes any value for `$css`, as true unless it is `false`
  or `null`.
- When several files are compiled at once, each is warned of the modules it
  loads (deprecations and `@warn`), not only the first one to load them. The
  CSS cache no longer keeps a result whose warnings were left out this way.
- Errors for `@function` names that are not allowed point at the name, and the
  range of `$alpha` is shown with the unit of the value.
- `round()` and `calc-size()` accept a function with a modulo in its arguments:
  `round(length(7 % 3) + 1.5)` was an error.
- A calculation in a mixin or function is checked as one also when a function
  with its name is declared later: `calc-size(auto, 7 % 3)` gave a value.

### Security
- Stylesheets that made compilation take time or memory out of proportion to
  their size now compile in time that grows with it, or stop at the step limit:
  many functions in one block, many selectors that misuse combinators or are
  equal in one list, many `@forward`s of built-in modules with a prefix, lists
  that hold one list many times, unclosed `url(` in `@supports`, nested
  vendor-prefixed functions, long lines of declarations with commas, an
  `@extend` in a rule with many selectors, and nested calls of a built-in
  function before a function with its name is declared.
- `meta.load-css()` and `@use ... with` in a loop no longer keep a copy of each
  list in the variables of the loaded modules for every round. The embedding
  API and the compilation of several files use the memory they free again, and
  the state kept between those files has a list in many places once.

## 0.5.10 (2026-12-30)

### Fixed
- A mixin or function declared in a rule or at-rule sees the variables that
  block sets after it: `r {@mixin m {p: $a} $a: 24; @include m;}` was an error,
  or used the global `$a` of an earlier value.
- The same holds for the variables that a file sets which the block imports
  after the mixin: `r {@mixin m {p: $a} @import "y"; @include m;}`.
- A mixin or function calls the declaration that ran last, also in a rule and
  through several calls: `r {@function f() {@return g()} @function g()
  {@return 1} p: f()}` wrote `g()`.
- A variable that a content block sets is seen by the mixins and functions of
  the rule it is in: `r {$a: 24; @mixin m {@content; p: $a} @include m {$a:
  25}}` used 24.
- A mixin or function that `@import` brings from a module replaces the one
  declared in the same scope for the calls in earlier mixins and functions
  too, and does not hide one declared outside the block it is imported in.
- The mixins and functions of a file imported in a block or a content block
  see the variables set there after the `@import`.
- A default argument that fails, such as `$p: math.$foo`, has the message of
  what failed instead of "Missing argument".
- `@import` of a file with `@forward` in an `@at-root` in a rule is no longer an
  internal error, and one that writes no CSS does not split the rule it is in.
- `@import` in a rule after about a thousand declarations keeps the selector of
  that rule for a rule in `@media` in a file it forwards.
- `meta.get-function` and `meta.get-mixin` find what such an `@import` brings
  into the block they are in.
- `@import`, `@at-root`, `@extend`, `@mixin` and `@function` in a nested
  property (`p: {...}`) are errors.
- `@mixin` and `@function` in a content block are errors, and so are those in
  an `@if` or `@else` branch that does not run.
- `calc(100% - calc(var(--v) * 1px))` is no longer an error: a nested
  calculation with a product of units counts as a number only if it is one.
- `calc((1px + 3vw) / (4% / 1in))` keeps the parentheses around a number with
  a complex unit.
- `@media not screen and (a) and (b)` no longer drops a nested
  `@media not screen and (a) and (a)`.
- `@forward "a"; @forward "b" with (...)`, where both define a variable of the
  same name, reports the conflict instead of an internal error.

## 0.5.9 (2026-12-29)

### Fixed
- A variable that a mixin, a function, a content block, a loop or another
  module sets is no longer taken for its first value: `@if` chose the wrong
  branch after `$z: 1; @include m;` when `m`, declared before, sets
  `$z: 5 !global`, and after `a.$z: 3`.
- Variables follow the scope rules in flow blocks: an `@if` that is not taken
  is not resolved, the passes of a loop share a scope, a `!default` in a rule,
  mixin or function sees the global, and a rule in an `@if` does not set it.
- `!default` after a plain assignment takes the value a `with` clause gives,
  and `with ($x: null)` leaves the default.
- Two forwarded modules that define the same variable are an error even if the
  forwarding module has its own.
- Nested `@media` queries with `all`, `not (feature)` and lists merge into
  valid queries, and `@media all {@media all {...}}` keeps its rules.
- `@media` nested three deep merges from the outermost in, as in the official
  CLI: `not screen` in `screen` drops whatever it holds.
- An `@media` that holds more than 64 others no longer loses the rest, and a
  rule after a nested `@media` stays after it when both have the same selector
  as the rule before.
- An output of more than about a thousand rules no longer writes its first
  rules before nested `@media` merge and `@at-root` leaves its at-rules.
- Errors of files compiled in parallel are no longer mixed up.
- Compiling many files at once no longer crashes in a build with safety checks:
  a file could free the colors the next one uses.
- `@extend` leaves out the selectors in `:is()`, `:not()`, `:where()` and
  `:nth-child()` that another one covers, `selector.unify()` keeps one ID, and
  `selector.is-superselector()` agrees with the official CLI on nested
  selector pseudo-classes.
- `sign()` of a percentage is left to the browser, and `sign()`, `sqrt()`,
  `pow()`, `log()`, `exp()` and the trigonometric functions take a calculation
  such as `1% - 1px`, which failed.
- Colors keep channels outside the gamut in `color.to-space()`, only a
  conversion makes the hue of a gray missing, and `color.mix()` with a weight
  of 0% or 100% keeps the channels of a transparent color.
- A color that is gray after `color.mix()`, `color.adjust()`,
  `color.change()` or `color.scale()` in another space has a missing hue, and
  a color with a little chroma keeps its hue: `color.is-powerless()` took
  `lch(50% 0.04 30)` for gray.
- A channel that is missing in the result of `color.to-space()` or `color.mix()`
  counts as zero when that color is converted again: `lch(50% 20 none)` in
  `oklch` and then in `rgb` came out slightly off.
- `color.to-gamut()` with `$method: clip` no longer turns a color of 100% or
  0% lightness into white or black.
- `127cm % 50in` is `0cm`, not `127cm`: units convert as in the official CLI.
  Numbers are equal if they round to the same eleventh decimal place, and
  `math.min()` and `math.max()` give the first of equal numbers.
- Compressed output shortens `0.5em` in a calculation inside `calc()`.
- An assignment to another module's variable is what a `with` clause or an
  `@if` after it takes, also when it is made in the module, by a function
  call or by a file that `meta.load-css()` runs. `@use` may follow it, and in
  a `@content` mixin it no longer sets another variable.
- A module that `@import`, `meta.load-css()` or `meta.css()` runs again
  writes the CSS it wrote first, with its configuration, and changes no
  variable. Numbers with units and lists in those variables keep their
  values.
- A `with` clause configures the first `!default` of a name only: a module
  that forwards a variable and then declares it leaves the value to the
  forwarded one. The later of two `@forward` rules gives such a variable.
- A local `!default` sees a variable of `sass:math` used without a namespace.
- A mixin or function that calls a function its module lacks, also as a
  default argument, fails only when it runs.
- Compiling many files in one run no longer crashes or reads freed memory
  after a file that builds lists at its top level.
- Files compiled in a batch no longer see what another one assigned to a
  shared module, and the CSS cache notices a change to a file that
  `meta.load-css()` reads.
- A `with` clause takes any value, such as the result of a function of another
  module, which failed unless it could be worked out while loading. A variable
  that a `@forward` sets without `!default` can no longer be given the same
  value again.
- Configured variables reach a module that `meta.load-css()` loads before its
  `@if` rules are resolved: these saw the default value.
- An `@import` passes its variables to the modules that the imported file
  forwards, with the values they have there, and no longer to those it uses.
  The members it forwards are not visible in the imported file and replace
  those of the importing file once it is done.
- A file with `@use` or `@forward` that is imported in a style rule sets the
  global variables that exist, its CSS is written after the declarations
  before it instead of inside their block, and a module that it forwards after
  another one loaded it is written once.
- An assignment after an `@import` sets the `!default` variable that it
  forwards, and importing the file again still writes the same CSS.
- A module variable that a content block sets has its new value in the rest of
  the mixin.
- An empty `@media` or `@supports`, or a rule with only a placeholder selector,
  separates the declarations around it.
- Compressed output shortens colors as the official CLI does, and
  `color.adjust()`, `color.change()`, `color.grayscale()`,
  `color.complement()` and `color.invert()` treat missing channels as it does.
- A `calc()` that a loop extends term by term compiles faster and reaches the
  execution step limit sooner: its cost was counted at half of what it is.

## 0.5.8 (2026-12-11)

### Changed
- `compileFiles` is about twice as fast on large projects whose entries
  share most of their modules, back to the speed of 0.4.1: entries that
  only `@import` files reuse what other entries left behind, each worker
  keeps its memory between entries without atomic updates or page
  mapping, and compressed output and line tables scan bytes in bulk.

### Fixed
- `meta.load-css()` sees the current variables of a module that was
  already loaded.
- `scripts/install_cli.sh` and `scripts/install_cli.ps1` work with Zig
  0.17: they give Zig the cache directory through `ZIG_GLOBAL_CACHE_DIR`
  instead of the `--global-cache-dir` option `zig build` no longer takes.

## 0.5.7 (2026-12-08)

### Fixed
- A mixin or function declared at the top level exists only once its
  declaration has run. Code that includes or calls it before then, also
  from inside a callable, uses a member imported with `@use ... as *` or a
  built-in of that name; `mixin-exists()` and `function-exists()` are
  false; and an include with nothing else to use fails with `Undefined
  mixin.`, as the official CLI does.
- Top-level code that calls a function or includes a mixin declared further
  on in the same file treats the call as plain CSS (or a built-in) and the
  include as an undefined mixin, as the official CLI does.
- An at-rule written directly in `@at-root` after a rule written there has
  a blank line before it.
- A file `@import`ed in a style rule two levels deep that `@use`s a module
  and includes a mixin at its top level compiles, instead of failing.
- `mixin-exists()` and `function-exists()` in top-level code are false
  for a mixin or function declared further on, as they are when the code
  runs.
- A module's own function or mixin shadows a built-in one of the same name
  it forwards, in `module.name()` calls and in `meta.module-functions()`.
- A style rule's selector reports its first syntax error with the official
  CLI's message and position, also in what an interpolation wrote; a
  selector ends at the first `{`, even inside brackets.
- Where declarations are not allowed (the top level, `@media`,
  `@supports`), `a: {b: c}` is read as a selector, as the official CLI
  reads it; a statement that starts with `{` is an error.
- A selector with leading, trailing or repeated combinators warns of the
  `bogus-combinators` deprecation when something other than a style rule
  is put in its rule first.
- The `result` of a CSS `@function` is written as a custom property's
  value, and only `result` is.
- A selector function's error in its argument's text shows that text, and
  a top-level parent selector with a suffix is shown as itself.
- Compound selectors with no whitespace between them, `[a]b`, warn of the
  `adjacent-compounds` deprecation in a style rule, an `@extend` and a
  selector function's argument.
- An `@extend` of a complex or compound selector is reported at that
  selector, and the compound error suggests the simple selectors to extend.
- A keyframe selector that starts with no name or number reports
  `Expected number.`.
- A function only a built-in module defines, such as `div()`, `split()`
  or `channel()`, is a plain CSS function when called without a
  namespace, and a global function is found by a name written with `_`.
- `meta.call()` of `meta.get-function("alpha")` passes Microsoft filter
  syntax through; `meta.variable-exists()` sees a `sass:math` variable
  `@use`d `as *` when the name is computed; setting such a variable with
  `!global` in a flow block is an error; `meta.module-variables()` gives a
  module's own variable in the place of the `sass:math` one it shadows; and
  the members of a built-in module `@use`d `as *` in an imported file stay
  in that file.
- A built-in module has only the members the official CLI lists:
  `list.list-separator()` or `color.rgb()` is undefined, and neither
  `@use ... as *` nor `@forward` makes such a name available.
- `meta.module-functions()` lists the functions of `sass:meta` forwarded
  and every function of a module forwarded with a prefix, and
  `meta.get-function()` names a forwarded function as its member.
- A folded global call such as `function-exists("abs")` warns also under
  `not` and in a CSS `if()` `sass()` condition.
- A compile that writes a warning, a `@debug` message or a deprecation is
  not served from the CSS cache, so running it again writes them again.
- An absolute path in a trace is shown relative to the working directory
  when that is shorter, as the official CLI shows it.
- A built-in function checks its arguments as the official CLI does:
  `rgb()`, `hsl()`, `color()` and the filter functions (`grayscale()`,
  `invert()`, `opacity()`, `alpha()`) pass only CSS they accept through,
  too many positional arguments are counted as Sass counts them, a map is
  no selector, `meta.module-functions(null)` and
  `meta.module-variables(null)` fail, and subtracting a map is an error.
- Errors from `map.merge()`, `map.set()`, `math.clamp()`, `meta.call()`,
  `meta.apply()`, the legacy `if()` and `@for` bounds have the official
  CLI's messages, spans and declarations.
- `function-exists()`, `variable-exists()` and `mixin-exists()` warn of
  the global built-in deprecation when their result is known in advance,
  and `feature-exists()` warns of its `feature-exists` deprecation.
- `meta.module-functions()`, `meta.module-variables()` and
  `meta.module-mixins()` list members in the official CLI's order and
  only the members it lists; `meta.module-variables()` lists the
  variables of `sass:math`.
- `meta.inspect()`, `@debug`, `@error` and error messages write a number
  within Sass's epsilon of an integer as that integer.
- The variables of `sass:math` are available through `@use "sass:math" as
  *`, through `@forward` (with its prefix, `show` and `hide`), and through
  a module `@use`d `as *` or `@import`ed that forwards them; setting one
  in the global scope is an error.
- `meta.get-function(if)` returns the legacy `if()` function, and
  `function-exists(if)` is true.

## 0.5.6 (2026-12-08)

### Fixed
- An error raised while a `@use`d, `@forward`ed or `meta.load-css()`
  module runs is reported where it is in that module, with the module's
  frame in the trace, rather than at the rule that loaded it.
- A namespace taken twice shows the original `@use` beside the new one.
- Diagnostics count columns in UTF-16 code units, as Sass does, so a line
  with non-ASCII text before the error has the right column and caret.
- The error CSS written for a failed compilation holds the error report as
  the official CLI writes it: its message, snippet and trace, in ASCII in
  the comment and escaped in the `content` string.
- `@use` with a query or fragment in its URL takes the namespace of the
  path, for the members it exposes and for a namespace already taken.
- A fatal `fs-importer-cwd` deprecation is reported inside the load, and
  a `/*` in a silent comment of an interpolated selector is no comment.
- A silent comment ends at a carriage return or form feed in an
  `@-moz-document` prelude, an `@at-root` query and an interpolated
  selector; dividing a quoted string keeps its escapes, in the quotes Sass
  chooses; and a calculation and a string with its text are different map
  keys in every map function and in a map literal.
- Standard input that loads a file from the working directory warns of the
  `fs-importer-cwd` deprecation; a module loaded by `@forward` is shown as
  such in traces; both spans of a calculation error share one excerpt, in
  the file an `@import` brought the code from; and an interpolated selector
  reads silent comments, finding its block past braces in comments.
- A calculation built up to a sum of thousands of terms compiles instead
  of failing with "Nesting limit exceeded."
- `meta.type-of()` calls an unquoted string that only reads like a
  calculation a string; `meta.calc-args()` gives nested calculations as
  calculations; argument errors show written divisions as written; an
  unknown keyword name too long for the message still fails the call; and
  an interpolated selector reads comments, reporting one left open.
- A statement in a block that is neither a declaration nor a style rule
  reports the error Sass does: a declaration with no space after its
  colon (`a:b)`), or with no colon at all, reports why it is not a
  style rule; an `@at-root` query left open reports `expected ")".` or
  `Expected expression.` where the block starts; and errors that point
  where reading stopped have an empty span, as colored output shows.
- Source maps match Sass: each value maps to where it is written,
  through variables, arguments, defaults, rest and spread arguments,
  `@content` blocks, `!global` assignments, `@each`, `@for` and
  `@use ... with`, and in the file `@import` brings it from; a
  parenthesized value maps at its parenthesis; lines of a multi-line
  selector or comment are mapped; a statement maps at its first character and a closing
  brace is not mapped; a style rule opened again inside an at-rule, a
  rule under `@at-root`, a CSS `@import` and a comment map where Sass
  maps them; compressed output is mapped; columns count UTF-16 code
  units; the map has Sass's key order and `file`; paths and inline maps
  are URL-encoded as in Sass; and the `sourceMappingURL` comment follows
  a blank line in expanded output and the CSS directly in compressed
  output.
- A carriage return not followed by a line feed ends a line in the
  positions and excerpts of errors, warnings and `@debug`, as in Sass.
- A span over several lines that starts or ends its lines' text is drawn
  with its corner on those lines, as in Sass, and an excerpt of a file with
  CRLF line endings keeps the carriage return Sass shows.
- A `}` in a comment inside an interpolation of an at-rule's prelude no
  longer ends the interpolation.
- An error Sass reports as it parses the file (a rule where it may not be,
  a positional argument after a keyword one) is reported before any that
  comes from running an earlier statement, and before `@debug` and `@warn`
  output.
- A function body holding a style rule, `@include`, `@content`, `@extend`,
  `@at-root` or another at-rule is an error, as in Sass.
- Positional arguments are bound before keyword ones, and keywords a rest
  parameter takes that are never read are an error ("No parameter named").
- A named argument after a rest argument warns with the `misplaced-rest`
  deprecation.
- Errors show no declaration for an argument passed both by position and by
  name, and long lines no longer overflow the caret of a labeled excerpt.
- Standard error is checked for a terminal in a way that also builds for
  Windows.
- `@-moz-document` reads escapes in its function names (`u\72l(x)` is
  `url(x)`) and comments in its interpolations, and a backslash at its end
  is an error rather than a crash.
- `if()` named in any other case than `if` is the CSS `if()`, and a CSS
  `if()` condition that is none is an error, as Sass reports it.
- Taking a division as written out of a bracketed or comma list warns, and
  `@each` over a variable warns where its list was written.
- A selector an interpolation writes that is none is shown in the text it
  wrote, beside the interpolation, as Sass does, and one with a brace or a
  semicolon is an error.
- A value with no CSS form in an `@at-root` query or a `@supports`
  condition is pointed at where it is written, as Sass does.
- A value of a plain CSS function's argument that is not CSS is shown at
  the argument, beside the call, as Sass does.
- A division a list without commas keeps as written warns when `nth()` or
  `@each` takes it out, and one `list.slash()` made stays a list.
- The Sass `if()` is warned about as the file is parsed, before any error
  in what is evaluated, with an `if()` in its arguments warned about first.
  It requires `$if-false`, and an error in its arguments shows its
  declaration and, in a callable, is raised when the callable runs.
- Keyword arguments of built-in functions are bound before the function
  runs, as Sass does: one the function has no parameter for, or a required
  one left out, is reported then, and `abs()` and `round()` with keywords
  are the Sass functions.
- A division before a statement that fails to resolve still warns, as the
  compile reaches it first.
- A `math.div()` recommendation writes an integer of 2^63 or more as Sass
  does.
- A list in parentheses in a calculation, and a variable that is never set,
  are pointed at as Sass does, including in a parameter's default.
- An error of `min()`, `max()` or `clamp()` about values that cannot be a
  calculation is pointed at the argument the value is, and one about two
  values that are incompatible shows both arguments labeled with their
  values, as Sass does.
- A keyframe selector that is not `from`, `to` or a percentage is pointed
  at where it goes wrong, and one with text after its `%` reports
  "expected no more input.", as Sass does.
- A value that is not CSS is pointed at by the declaration's value, with
  no call in its trace, as Sass does; so is a sign written without
  whitespace in a calculation.
- The slash-div recommendation writes a unary minus and the arguments of
  a call as Sass does.
- A function or mixin declared where none may be is pointed at by its
  name and parameters; two values without an operator in a calculation
  by those two values; and an interpolated name before a `.` by that
  name, as in Sass.
- An error in the arguments of a call to a built-in function shows the
  function's declaration beside the call, as Sass does.
- A built-in function whose rest parameter takes no keywords, such as
  `list.zip()`, `map.get()` or `selector.nest()`, reports an argument
  passed by name for no parameter once it has run, instead of ignoring
  it or reading it as a selector.
- A `+` or `-` with whitespace before it and none after, between two
  operands, gives the strict-unary deprecation warning when the file is
  parsed, as Sass does.
- `calc()` accepts a comma after its argument, as Sass does.
- A declaration where none may be is pointed at up to its `;` or the `}`
  after it; a missing `{` at the end of the file where the last line with
  text ends; and an operand missing after an operator where it is
  missing, as in Sass.
- An error in the arguments of a call to a user-defined function or mixin,
  or a content block passed to a mixin that takes none, shows the
  callable's declaration beside the call, as Sass does; a content block
  is reported before the arguments.
- An error that names what is expected has no width, as in Sass, except
  a missing expression after `#{`; a missing name after `.` is pointed
  at past the dot.
- A calculation's operator that cannot be used, or that lacks whitespace,
  is pointed at by itself; a wrong count of arguments at the whole call;
  and a sum of incompatible units at that sum, as in Sass.
- Numbers written with a slash between them warn that `/` divides them
  where it does: beside another operator, and bound to a variable, an
  argument, a parameter's default, a return value, or an `@each` list,
  as in Sass. The recommended replacement nests `math.div()` along a
  chain of divisions and spaces `/` in `calc()`.
- `min()`, `max()`, `round()`, and `abs()` warn that they are the Sass
  function when a sum in them mixes numbers with and without a unit, and
  `round()` does for one number with a unit, as in Sass.
- The suggestion of the legacy `if()` deprecation writes its arguments
  as Sass does, the deprecation comes before an error in its arguments,
  and a branch that is not taken may use an undefined variable.
- An error or warning whose span covers several lines shows each of
  them, with a line from its start to its end, and the line-number
  gutter is as wide as the widest number, as in Sass. Without Unicode
  the excerpt is framed by `,` and `'`.
- Errors and warnings are colored when standard error is a terminal or
  with `--color`, as in Sass; `--no-color` turns color off.
- Errors, warnings and `@debug` output for standard input name it `-`
  and show its excerpt, as Sass does.
- An unknown at-rule bubbled out of a style rule follows it without a
  blank line, as `@media` does.
- `@debug` in an imported file shows that file and its line, and the
  warnings given while an imported file is read, as an error found before
  the compile runs, come after what the code before them writes.
- The error of an `@extend` that extends nothing points at the rule
  without its `;`, in the file it is written in; outside a mixin, the
  error of `@extend` outside a style rule points at its name.
- A comment after a block that holds only a comment stays on its line.
- A quoted `@import` URL with interpolation loads the file its text names,
  as written, unless it is a plain CSS import; the query and fragment of
  an `@import`, `@use` or `@forward` URL name no part of the file.
- A declaration directly in a top-level at-rule reports its missing `{`
  at its `;` or at what follows it.
- An operation in parentheses that is a value of a space-separated list in
  a calculation keeps its parentheses, written with a space around each
  operator also in compressed output.
- Comments that follow a rule, a statement, an empty block or another
  comment on the same source line are written on the same output line,
  and a block that holds one such comment is closed on that line.
- The `import` deprecation of every `@import` of a file is given when the
  file is parsed, in source order with its other parse-time warnings, and
  a Sass `@import` in control flow or a callable fails the parse even
  where it is never run.
- An error of `@use` or `@forward` points at the rule without its `;`, and
  one of `@import` at its URL.
- `@-moz-document` takes a comma-separated list of `url()`, `url-prefix()`,
  `domain()` and `regexp()` (or an interpolation) and reports any other
  prelude as the official CLI does; it gives the `moz-document`
  deprecation when it is parsed, unless it is an empty `url-prefix()`, and
  is written without the whitespace and comments Sass drops.
- A comment in the prelude of an at-rule other than `@media`,
  `@supports` and `@import` stays in compressed output.
- An error is written without color unless `--color` is given, and its
  `Error:` without color in any case.
- `math.div()` warns when an argument is no number, divides a color as
  `/` does (an error), writes null as nothing and keeps a quoted string's
  quotes.
- The amount of `lighten()`, `darken()`, `saturate()` and `desaturate()`
  takes any unit, and one outside 0 and 100 is reported as such.
- `hsl()`, `hsla()`, `adjust-hue()`, `color.adjust()` and `color.change()`
  give the `function-units` deprecation for a hue that is no angle and a
  saturation or lightness that is no percentage, as `color.adjust()` does
  for an alpha with a unit; a legacy hue of any unit is taken as degrees,
  and `hsl()` takes a unitless saturation or lightness passed by name.
- A declaration written outside every style rule in an `@media` whose
  query cannot hold with the outer one is `expected "{".` as well
  (`@media m {@media n {x: y}}`), and that error points where the
  declaration ends.
- A calculation keeps the parentheses around a space-separated list
  that is not all numbers (`calc((foo bar))`, `calc(1px (foo bar))`).
- In `min()`, `max()` and `clamp()`, a calculation that an operation
  holds is written in parentheses: `min(1px, calc(2px + 1%) * 2)` is
  `min(1px, (2px + 1%) * 2)`.
- A declaration needs a style rule around it only where the innermost
  at-rules are `@media` and `@supports`: `@media m {@layer l {x: y}}`
  and `@foo {@media n {x: y}}` compile, and `@supports (a: b) {x: y}`
  is `expected "{".`
- An `@media` in another at-rule in an `@media` takes the outer query
  too (`@media screen {@foo {@media (min-width: 1px) {...}}}` writes
  `@media screen and (min-width: 1px)` in `@foo`), and is dropped where
  the two queries cannot both hold.
- A mixin declared in a style rule reads the variables of that rule
  when it passes arguments to its content block
  (`@content($x)`), and setting one of them sets it in the rule.
- In `@font-face` written in a style rule, a style rule nests under the
  selector around it (`a {@font-face {b {c: d}}}` gives `a b`), the
  declarations and comments stay directly in `@font-face`, and an
  `@at-root` that keeps `@font-face` keeps that selector.
- An `@at-root` query that leaves `@keyframes` writes what it holds
  outside it; inside a keyframe block that keeps the style rule, the
  block is written out as it is, with the style rules nested in it.
  `@at-root x` in a keyframe block is `Style rules may not be used
  within keyframe blocks.`
- Compressed output keeps the empty block of an at-rule other than
  `@media` and `@supports` (`@font-face{}`).
- `-` before a number with more than one unit, or one below the line,
  writes `-` before its text and gives a string: `-$a` with
  `$a: math.div(1, 2px)` is `-calc(0.5 / 1px)`, where it was
  `calc(-0.5 / 1px)`.
- A function of `sass:math` called by its namespace refuses a string
  that reads like a number: `math.unit(0.5 + a)` is `$number: 0.5a is
  not a number.`
- A calculation divided gives a string: `meta.type-of(calc(1px + 2%)/2)`
  is `string`, where it was `list`.
- In a calculation, the arguments of `var()`, `env()` and any other
  function that is no calculation keep a `calc()` in them
  (`calc(var(--x, calc(1px + 1%)))`), and an empty last argument keeps
  its space (`calc(var(--x, ))`).
- A message writes a number in full: `@error`, `@debug`,
  `meta.inspect()`, color argument errors and calculation errors show
  `0.3333333333333333` where they showed `0.3333333333`. An integer past
  the 64-bit range and below 1e21 is written with `.0`
  (`10000000000000000000.0`).
- `@error` writes a value that is no string as an argument in an error
  is written: `@error 1 2` is `(1 2)`.
- A variable holds what a division gives, not how it was written:
  `$a: 1/3; @error $a` is `0.3333333333333333`, where it was `1/3`.
  A division written in a list is still `1/3` in `meta.inspect()` and in
  messages, where it was `(1 / 3)` or `1 / 3`.
- A map or an empty list divided, or divided by, is not CSS:
  `1/f()` where `f()` returns a map is `(a: b) isn't a valid CSS
  value.`, where it was written out.
- A number with more than one unit, or one below the line, in a sum a
  calculation keeps, or as an argument of `min()`, `max()`, `clamp()`,
  `mod()`, `rem()`, `hypot()` or `atan2()` kept for the browser, is
  `Number calc(1px * 1px) isn't compatible with CSS calculations.`;
  `round()`, `pow()` and `calc-size()` write it as `1px * 1px`, where it
  was `1px*px` or `calc(1px * 1px)`.
- A calculation is no string, whatever its text reads: the
  `sass:string` functions refuse one (`$string: calc(1px + 1%) is not a
  string.`), a calculation never equals a string with the same text, and
  `meta.calc-name()` and `meta.calc-args()` refuse a string that reads
  like a calculation. A calculation passed to a mixin, and one that
  `sin()`, `mod()`, `pow()` or another calculation function gives, is a
  calculation for `meta.calc-args()`.
- A string in a calculation is written as it is:
  `calc(1px - $s)` with `$s: string.unquote("a - b")` is
  `calc(1px - a - b)` and `calc($s * 2)` is `calc(a - b * 2)`, where
  the text was put in parentheses.
- An operation on a variable that its operands do not support names
  them, `Undefined operation "1px + red".`, where some operations with a
  variable and a constant, and comparisons in `@if` and `@while`, gave
  only `Compilation failed.`
- A negative number on the right of a sum a calculation keeps gives its
  sign to the operator: `min(var(--a) + -1px, 1px)` is
  `min(var(--a) - 1px, 1px)`, and `calc(var(--a) - -1px)` is
  `calc(var(--a) + 1px)`. Negative zero keeps its sign
  (`calc(var(--a) + -0px)`), and `NaN` and `infinity` are written
  without a `calc()` of their own: `min(var(--a) + NaN, 2px)`.
- Text in a calculation keeps the parentheses it is written in:
  `calc(1 + (x))`, `min((var(--a)), 1)`, `calc((foo(1)) * 2)`. Those
  around a number, an operation, or a calculation are dropped as before.
- The arguments of `calc()` are evaluated as those of the other
  calculation functions are, so a variable in them is a value and no
  text: `calc(var(--a) - $n)` with `$n: -1px` is `calc(var(--a) + 1px)`.
- A slash in parentheses stays a slash once a list nested in its item
  ended them: `(3/4 [a b])` is `3/4 [a b]`.
- A Sass function is named in the case it is declared in:
  `Lighten(red, 10%)` and `Str-Length("ab")` are plain CSS functions,
  and `math.Div(1, 2)` is `Undefined function.` The calculation
  functions are still read in any case (`ABS(-1)`).
- `progid` is special only before its colon: `progid(1 + 2)` is
  `progid(3)`, and `Progid(a)` keeps its case.
- `math.clamp()` names the arguments whose units do not go together:
  `math.clamp(1px, 2%, 3px)` is `$number: 2% and $min: 1px have
  incompatible units.`
- Of the calculation functions only `abs()`, `min()`, `max()` and
  `round()` are functions to refer to: `meta.get-function("clamp")` is
  `Function not found: "clamp"`, and `meta.function-exists("sqrt")` is
  false. A reference to a CSS function is shown without its flag
  (`get-function("clamp")`), and a function value in a declaration or
  an argument of a plain function is an error
  (`get-function("abs") isn't a valid CSS value.`).
- A call of a calculation function beside a slash is an operand as a
  written number is: `1/sqrt(4)` is `1/2`, and `sqrt(4)/sqrt(16)` is
  `2/4`.
- Arithmetic in the arguments of `clamp()`, `hypot()`, `min()`,
  `max()` and `round()` is the calculation's when it has a variable, as
  it is with written numbers: `$a: 1px; clamp($a, $a + 1px, 5px)` is
  `2px`, `clamp($a + 1, 2px, 3px)` is an error
  (`1px and 1 are incompatible.`), and `min($a + 1, 2px)` is the Sass
  function's `2px`.
- A default of a mixin or a function declared in a style rule reads the
  variables of that rule: `a {$x: 1; @mixin m($y: $x) {e: $y}
  @include m}`.
- A division that is an element of a comma-separated list written in
  parentheses, or a value of a map, is its quotient: `(1/2, 3/4)` is
  `0.5, 0.75`, also as a declaration's value, an argument, or the list
  of `@each`. A space-separated list keeps its slashes
  (`(1/2, (3/4 1/5))` is `0.5, 3/4 1/5`), and the second item of one
  ends the divisions for the rest of the parentheses: `(a b, 1/2)` is
  `a b, 1/2`, and `(a: 1 2, b: 1/2)` keeps the slash of `b`. A comma in
  brackets ends them for what the brackets hold (`(x, [1/2, 3], 3/4)`
  is `x, [1/2, 3], 0.75`).
- A written division that is compared in a condition is its quotient:
  `@if 1/2 == 0.5` is true.
- A null at the end of a comma-separated list is passed over as any
  other null is: `(a, null)` is `a`, not `a, `.
- A unary `/` starts an expression wherever a sign does: `@return /2px`,
  `@debug /2px`, `@if /2px == /2px`, `@else if /1`, `not /1`,
  `1 + /2`, and `[/2]`.
- A `-` or `+` before text or a list that holds a calculation is written
  before it (`-calc(1px + 2%)/2`, and `-calc(2)` for
  `string.unquote("calc(2)")`); only a calculation itself is
  `Undefined operation`, written without parentheses for `min()` and
  the other calculation functions.
  A map or an empty list after the operator is an error
  (`(a: 1) isn't a valid CSS value.`).
- A written division that is no quotient is its operands around the
  slash, with no spaces: `$a: calc(1px + 2%)/2` is `calc(1px + 2%)/2`,
  and `font: 12px/calc(1px + 2%) a` keeps its slash. A list made by
  `list.slash()` keeps its spaces, under a unary operator too.
- A calculation constant is a number only where a calculation writes
  it: `min(pi, 2)` is `2`, `max(pi, e)` is `3.1415926536`, and
  `min(pi * 1px, 2px)` is `2px`, in any case (`min(PI, 2)`). The text
  `pi` from a variable, a function or an interpolation is not the
  number (`$x: pi; min($x, 2)` is `min(pi, 2)`), and `math.min(pi, 2)`
  is an error (`pi is not a number.`). A constant in parentheses is the
  number (`calc((pi))`), one in the arguments of another function is
  not (`max(1, str-length(e))` is `1`), and `-NaN` is a name
  (`calc(-NaN)`).
- `min()` and `max()` pass over a NaN after their first argument:
  `min(1, NaN)` is `1`.
- A degenerate number with a unit stays in a calculation that is kept:
  `calc(var(--c) + infinity * 1%)`. A negative factor of a product keeps
  its sign: `calc(var(--c) + -1 * var(--d))`.
- An error shows a number with all of its digits:
  `0.3333333333333333px and 1s have incompatible units.`
- `min()` and `max()` given named arguments report them:
  `min(1, $b: 2)` is `No parameter named $b.`, and `min($a: 1)` is
  `At least one argument must be passed.` The numbers are checked
  first (`min("a", $b: 2)` is `"a" is not a number.`), and a name is
  shown with hyphens.
- A calculation with an interpolation in it is a calculation like any
  other: its numbers are added up (`calc(1px + 2px + #{3px})` is
  `calc(3px + 3px)`), what the interpolation gave is text the arithmetic
  takes as it is (`calc(1px + #{-1px})` keeps `+ -1px`,
  `calc(#{"1px + 2px"} * 2)` gets no parentheses), and the value is a
  calculation for `meta.type-of()` and `meta.calc-args()`. Compressed
  output writes the interpolated text as it is.
- A `calc()` of one interpolation is written in a calculation around it
  by what its text holds: in parentheses when the text has whitespace,
  `/` or `*` in it or starts with `var(`, and bare otherwise
  (`calc(calc(#{"c + d"}) * 2)` is `calc((c + d) * 2)`,
  `calc(calc(#{c}) * 2)` is `calc(c * 2)`).
- Values an interpolation is among are left to the browser in every
  calculation function: `calc(1 #{"+ 2"})`, `min(1px #{"+"} 2px, 3px)`,
  `abs(#{-1px})`, `min(#{"1px, 2px"})`; `round(#{"up"}, 3px, 9px)` takes
  the strategy the interpolation gave.
- A function whose name is interpolated and `!important` are refused in
  a calculation (`This expression can't be used in a calculation.`).
- `min()`, `max()`, `round()` and `abs()` are the Sass functions only
  when a value or operation in them is none a calculation takes. Values
  that lack an operator between them or the whitespace around `+` or `-`
  are the errors they are in `calc()`: `min(1px 2px, 3px)` is
  `Missing math operator.`, also when a variable's number is one of them
  (in `clamp()`, `sqrt()` and the others too), and `min(1px, 1px+1px)` is
  the whitespace error.
- Text a calculation was written with by an interpolation is the plain
  text for the string functions, for a quoted string it is interpolated
  into, and for `@debug`, `@warn` and `@error`:
  `string.length(#{calc(1px + 1%)})` is 14.
- A single `=` between two values in a function call's arguments is an
  operator that binds last of all and writes both values with `=`
  between them: `foo($x=3+1)`, `foo(a=b=c)`, `foo(a b=c)`, and
  `f(a=b)` for a function of one's own were syntax errors or lost the
  left value's evaluation. It is no operation a calculation takes
  (`calc(a=b)` is an error, `min(a=b)` is the Sass function's
  `a=b is not a number.`), and outside a function's own arguments (in
  parentheses, brackets, or the arguments of `@include`) it is the
  `expected "=".` error.
- A rest argument of a plain CSS function is one value, written as it
  is: `foo($a...)` for `$a: 1px 2px` is `foo(1px 2px)`, not
  `foo(1px, 2px)`. Only a list with commas is an argument for each
  element. An empty list or a map is no CSS value there, and a second
  rest argument is the keyword-argument error.
- `MIN()`, `Max()`, `ROUND()` and `ABS()` whose arguments are no
  calculation are plain CSS functions: the Sass functions are named in
  lower case only. `MIN(5 % 2, 1)` is `MIN(1, 1)`.
- The Sass `min()`, `max()` and `round()` (those of `sass:math`, and the
  global ones whose arguments are no calculation) refuse text that
  reads as a number: `math.min(1, string.unquote("2"))` is
  `2 is not a number.`
- A dot right after a name starts the name of a module's member:
  `spacing.4` and `theme(spacing.4)` are `Expected identifier.`, and a
  name with an interpolation in it before a dot (`#{$a}.5`,
  `a#{$b}.c()`) is `Interpolation isn't allowed in namespaces.` Both
  were written out as text.
- An identifier with a hyphen before a digit is one text in a
  calculation: `calc(pi-1)`, `calc(x-1 + 2px)` and `calc(1 - x-1)` were
  errors.
- A `calc()` of one text is written in another calculation without
  parentheses unless the text has whitespace, `/` or `*` in it or
  starts with `var(`: `calc(calc(x) * 2)` is `calc(x * 2)` and
  `calc(calc(env(x)) * 2)` is `calc(env(x) * 2)`.
- The arguments of a function a calculation does not know are that
  function's own: `calc(foo(4/2))` keeps `foo(4/2)` (it was `foo(2)`),
  and `calc(1 + foo(4/2))` gets no spaces around the slash.
- A sum that cannot be added up is kept only in a calculation:
  `@include m(1px + 1%)` and `@include m(foo(1px + 1%))` are the
  incompatible-units error, where the sum was passed on as text.
- A sum in parentheses that a calculation keeps is not added up again
  with what is beside it: `calc(1px + (2px + 1%))` is
  `calc(1px + 2px + 1%)`.
- A declaration written directly in an `@at-root` needs a style rule
  around it, or an at-rule that the query keeps under one it leaves:
  `@foo {@bar {a {@at-root (with: bar) {x: y}}}}` writes
  `@bar {x: y}`, and a nested query does not allow what the one around
  it refused. Outside every style rule it is the syntax error
  `expected "{".`
- A copy that goes on from an at-rule after `@at-root` put something
  after it is placed where that at-rule is, also when something left
  the at-rule around it in between.
- The query of `@at-root` is evaluated and then read, as the official
  CLI does: `(with: $names)`, `(#{$kind}: rule)`, and `(with: "media")`
  work, the keyword and the names are read in any case, and a query that
  is none is an error with the official message, shown in the text the
  query gave (`Expected "with" or "without".`, `expected ":".`,
  `Expected identifier.`, `expected ")".`). A query was matched as source
  text before, and anything else was written as an unknown at-rule.
- `@at-root` can leave, or stay in, an at-rule of any name:
  `@foo {b {@at-root (without: foo) {x {y: z}}}}` writes `x` outside
  `@foo`. `with` leaves every at-rule it does not name.
- What `@at-root` keeps in an inner at-rule while it leaves an outer one
  goes in a copy of the inner at-rule, and the original stays where it
  is with the rest of its contents:
  `@supports (a: b) {@media x {a {p: q; @at-root (with: media) {b {c: d}}}}}`
  keeps `a {p: q}` in `@supports`. The whole inner at-rule was moved
  before. Declarations and comments written directly in the `@at-root`
  block go with it.
- An at-rule that `@at-root` put something after goes on in a copy of
  itself: `@foo {p {q: r} a {@at-root (without: foo) {b {c: d}}} f {g: h}}`
  writes `@foo {p}`, `a b`, and then `@foo {f}`. A style rule stays where
  it was entered, so its later declarations join its earlier ones. The
  rest of the at-rule was written before what left it.
- No blank line follows a rule that left an at-rule from inside a style
  rule of that at-rule.
- A declaration directly in an `@at-root` block whose query leaves its
  style rule, or with no style rule the at-rule it is written in, is an
  error (`Declarations may only be used within style rules.`).
- An at-rule left empty is written, as `@layer l {}` or
  `@container c {}`; only `@media` and `@supports` go when nothing is
  left in them.
- `@at-root` is followed by a block in SCSS: `@at-root (with: media);` is
  `expected "{".`.
- A syntax error in an expression of an interpolation in text, a media
  feature, or an `@at-root` query has the parser's message and place
  (`a {b: f#{c.d}}` is `expected "(".` where the `.d` ends) instead of
  `Compilation failed.`. An expression missing right after `#{` is
  reported where the `#{` is.
- A `%` with no value before it or after it is a value of its own, not
  part of a name: `%b` is `% b`, `a%` is `a %`, and `foo(%b)` is
  `foo(% b)`. A later value of a comma-separated list that starts with
  `%` is an error (`Expected expression.`), as in `c, %b`.
- The name and the value of a media feature are evaluated as expressions
  whatever they hold: `@media (a: null b)` is `(a: b)`, `(a: 1.0px)` is
  `(a: 1px)`, `(a: (b c))` is `(a: b c)`, and `("a": b)` is `(a: b)`.
  They were evaluated only when they held a variable, an interpolation,
  or an operator. A value that is null is written as nothing, after the
  space (`(a: )`), and a map or an empty list is an error.
- A declaration value that is not an expression is an error instead of
  being kept as text: `a: b ? c`, `a: foo(b:c)`, `a: url(b c:d)`, and
  `a: b = c` are refused as the official CLI refuses them, with its
  message (`expected ";".`, `expected ")".`, `expected "]".`).
- `!important` is a value that operators take: `1 + !important` is
  `1!important`, `-!important` is `-!important`, and
  `!important == !important` is `true`. A `!` that starts no
  `!important` ends the value (`a !b` is `expected ";".`), and where a
  value is wanted it is `Expected "important".`.
- A quoted string in a list keeps its quotes when an operator joins the
  list to something else: `("x y", c) + d` is `"x y", cd`.
- `@return` outside a function is refused before its value is read.
- A bracketed list is interpolated with its brackets: `#{[a b]}` is
  `[a b]`, in a declaration, a string, a selector, and an at-rule.
- A group of media conditions is evaluated as the conditions in it are:
  `@media ((a: null b) and (c: 1.0px))` is `((a: b) and (c: 1px))`, and
  the operands of a range (`(width > 1.0px)`) are expressions.
- A media condition that is no feature is an expression: `("a")` is
  `(a)`, `(a == b)` is `(false)`. An empty one is an error, and so is a
  `not` that no parenthesized condition follows.
- A quote that the value of a media feature writes stays
  (`(a: '"b"')` is `(a: "b")`), and a comment of the source is taken out
  of a query whose values are evaluated.
- What an expression leaves unread is an error where it was accepted or
  reported with another message: in an interpolation (`#{a ? b}`,
  `expected "}".`), in the header of `@if`, `@while`, `@for`, and `@each`
  (`expected "{".`), after the value of `@debug`, `@warn`, `@error`, and
  `@return` (`expected ";".`), and in a media feature (`expected ")".`).
  This holds for `@else if` and for an interpolation in text (`foo#{a ? b}`)
  too, and an error in such an interpolation is reported where the source
  has it, also when it lies inside another interpolation.
- The arguments of a function that is no calculation are ordinary
  expressions inside a calculation too, and so is the body of a function
  called there: `calc(foo(a + b))` is `calc(foo(ab))`, `calc(foo(a=b))`
  keeps its argument, and `1px + 1%` in such a place is an error instead of
  text. Arithmetic written as an argument of a calculation is the
  calculation's whatever its operands are: `min(f() + g(), 2px)` with
  functions that return `1px` and `1%` is `min(1px + 1%, 2px)`, where it
  was an error. `min()`, `max()`, `round()`, and `abs()` whose arguments
  are no calculation are the Sass functions, with ordinary arguments:
  `min(1px + 1%, $list...)` is an error instead of text.
- A variable in `calc()` is to exist: `calc($undefined)` was written as
  text. `CALC()` is evaluated as `calc()` is.
- A calculation function is one in any case of its name, and is checked
  as one: `CALC(5 % 2)` is an error, and `MAX(1px, var(--x) + 1px)` keeps
  its arithmetic. A function of the stylesheet with such a name is that
  function, also inside a calculation: with `@function min` returning
  `42px`, `max(min(1px) + 1px, 3px)` is `43px`, and a value of it that is
  no number is an error there.
- Arithmetic on a calculation inside a calculation resolves its
  arguments: `calc(min($a, 2px) + 1px)` with a `$a` of `1px` is `2px`,
  and an undefined variable there is an error. A sum in `calc()`,
  `clamp()`, and the other calculations that are no Sass function takes
  no unitless number beside one with a unit: `calc(min(2px, 3px) + 2)` is
  "2px and 2 are incompatible."
- `calc()` beside a slash is an operand as a written number is, in any
  case of its name: `CALC(1)/2` stays `1/2`, divides once it is used as
  a number, and divides inside a calculation
  (`min(calc(2px) / 2, 3px)` is `1px`). A written slash before a call
  divides when the call gives a number (`1/2/f()`), and a number over a
  colour is the two with a slash between them (`1/red`).
- `clamp()` with a product left to the browser is kept instead of failing:
  `clamp(1rem, 2vw * var(--s), 3rem)`. Its numbers are still checked.
- A sum of units known not to go together is an error in every
  calculation instead of text: `clamp(1px + 1s, 2px, 3px)` and
  `min(1px + 1s, 2px)` are "1px and 1s are incompatible."
- A calculation passed as an argument or in a module configuration
  keeps the parentheses its operators need (`calc((var(--a) + 1px) * 2)`,
  `calc(1px - (2px + 1%))`), and a sum of a unitless number and one with
  a unit is an error there and in a parameter default.
- A plain CSS function passed as an argument keeps the quotes of its
  arguments: `@include m(foo("x"))`.
- A parameter default is any expression: `@function f($a: 1px, $x: ($a
  + 1px) * 2)`, `$x: calc($a + 1px)` and `$x: min($a + 1px, 2px)` were
  "Missing argument $x." when the argument was left out.
- Defaults see what the ones before them did (a function that assigns
  a global variable), and a list default divides only the slashes its
  form divides: `$b: 1/2 3/4` and `$b: [1/2, 3/4]` keep them, `$b: (1/2,
  3/4)` is `0.5, 0.75`.
- A unary `-` or `+` on a variable holding a division written with a
  slash works on the quotient: `$a: 1/2; x: -$a` is `-0.5`.
- `math.clamp()` takes numbers only: `math.clamp(1px, var(--x), 3px)` is
  "$number: var(--x) is not a number." where it was written as CSS.
- A written slash run keeps a calculation after it (`1/2/sqrt(4)` is
  `1/2/2`) and stays as written before what is no number, a list
  included; a run that is no number is written without spaces around
  its slashes (`calc(var(--x))/2/foo()`).
- An error in a media feature is reported where the source has it.
- The flag of `@extend` follows its `!` at once and is read in any case;
  another flag is an error (`Expected "optional".`), and so is anything
  after it.
- A media query that an unmatched `)` ends is an error
  (`expected no more input.`). Reading it never ended before.
- An error for what a value lacks is reported where the line before ends
  when only whitespace follows it, and errors for a number that ends
  with a dot and for a comment that is never closed carry a position.
- The name and the value of an `@supports` declaration are evaluated as
  expressions whatever they hold: `@supports (a: (1 + 2) b)` is
  `(a: 3 b)`, `(a: (b/**/c))` is `(a: b c)`, `(c: (d, e))` is
  `(c: d, e)`, and `(a: url((1+2)))` is `(a: url(3))`. They were
  evaluated only when they held a variable, an interpolation, or an
  arithmetic operator, and an interpolation was put into the text
  without the rest being evaluated (`(a: (1 + 2) #{$x})` is `(a: 3 y)`
  for a `$x` of `y`). A value that holds a calculation is still written
  as it is (`(a: abs(-1px))`). A string keeps its quotes (`(a: "b" + "c")` is
  `(a: "bc")`), `null` is written as nothing (`(a: null)` is `(a: )`),
  and a map or an empty list is an error (`() isn't a valid CSS value.`).
- An escaped parenthesis in an `@supports` condition is no parenthesis:
  `@supports (d: url(\(x))`, `(d: f\(g)`, `(d: \))`, `(d\(: e)`, and
  `f\((x)` compile. They were errors.
- An escape in an `@supports` condition is written in one way in a
  declaration and left as it is elsewhere: `@supports f\62(x) and
  (a\62: b)` is `f\62(x) and (ab: b)`. The function was reported as
  `Expected @supports condition.`.
- A run of whitespace in the text after the name of an at-rule other
  than `@media` is written as one character, as the official CLI writes
  it: `@a   b   c;` is `@a b c;`, and a line break is kept with the
  indentation that follows it. This applies to `@supports` conditions as
  well (`@supports foo(a  b)` is `foo(a b)`), where a `//` comment no
  longer leaves a space behind. An unquoted `url(  b  )` in such text
  is written `url(b)`.
- `url(` followed by nothing but URL characters is a URL wherever an
  expression is read: `@media (a: url(x!y))` and `#{url(x!y)}` compile.
  They were errors outside a declaration. An escaped space that ends an
  unquoted URL is kept (`url(a\ )` was written `url(a\)`).
- An unquoted `url()` that holds an interpolation is text in which only
  the interpolation is evaluated: `url(#{1 + 2}a//x)` is `url(3a//x)`
  (it lost `//x`) and `url(//x#{1 + 2})` is `url(//x3)` (it was written
  `url(url(//x3))`). A comment after the string of a quoted URL is
  removed, in `@import` as well: `url("a"/*c*/)` is `url("a")`.
- The escapes of an unquoted URL are written in one way also where the
  URL holds an interpolation or stands in the text of an at-rule:
  `url(#{1}\62 x)` is `url(1bx)` and `@a url(\62)` is `@a url(b)`.
  A URL that is itself an `@supports` condition stays as written
  (`@supports url( \62 )`).
- A run of whitespace in the text of a special function (`element()`,
  `expression()`, `-webkit-calc()`, ...) and in the conditions of an
  `@import` is one character: `element(a   b)` is `element(a b)`.
- A comment in an `@supports` condition holds no colon and no
  parenthesis: `@supports (a: b /* ) */)` and `(/* : */ a)` compile.
- A backslash before a line break in an unquoted URL is an error
  (`Expected escape sequence.`). It was written as an escape.
- A value that follows only whitespace may start with a unary operator:
  `#{ -c}`, `#{ /c}`, and `@media (a: /b)` compile. They were reported
  as `Expected expression.`.
- `url()` with arguments is a function call: `URL($x)`, `URL("x")`, and
  `url(a b)` keep the name they are written with and have their
  arguments evaluated, so `url(a 1+2)` is `url(a 3)` and a comment
  between the arguments is removed. They were written `url(...)` with
  the text between the parentheses left as it was. In an `@media` query
  an evaluated call that makes up an unquoted URL is still written
  `url(`, as the official CLI writes it.
- A comment in the arguments of a function in an `@supports` condition
  is removed, as it is in a declaration: `@supports (a: foo(a/*c*/b))`
  is `foo(a b)`, and `@media (a: url(a b// c` followed by a line break
  and `))` no longer loses its closing parentheses.
- A function that is an `@supports` condition itself reads `//` as a
  comment, in `url(` too: `@supports url(//x) {...}` and `@supports
  foo(//x) {...}` are errors (`expected ")".`) where the first was
  accepted and the second wrote `@supports foo(;`.
- The escapes of an unquoted URL in an `@supports` condition, an
  `@import`, and plain CSS are written in one way (`url(a\20 b)` is
  `url(a\ b)`, `url(a\62)` is `url(ab)`), as they were in a declaration.
- `@import URL(foo.css)` is a plain CSS import written `url(foo.css)`; it
  was looked up as a Sass file. No whitespace is written inside the
  parentheses of an imported `url( ... )`, and a quoted import URL is
  written as it is: `@import "a#{$x}.css"` keeps its `#{$x}`.
- An unquoted URL in a plain CSS file is written with a lower-case name
  and no whitespace inside its parentheses, in a declaration, an
  `@import`, and an `@media` query.

## 0.5.5 (2026-12-06)

### Fixed
- An unquoted `url()` in an `@supports` or `@media` condition is raw
  text: `@supports (a: url(//x))` failed to compile and `@media (a:
  url(//x))` lost the rest of its line, because the `//` was read as a
  comment, and `@media (a: url(http://y))` gained a space after the
  colon. In an `@supports` condition the URL is written with a lower-case
  name and no space inside its parentheses, as the official CLI writes it.
- `not`, `and`, and `or` in an `@supports` condition, and in the
  `supports()` of an `@import`, are keywords in any case and need no
  space beside a group: `@supports NOT (a: b)`, `(a: b)AND(c: d)`, and
  `(a: b) and(c: d)` were rejected, and `(a) AND (b)` kept its upper case.
  They compile as the official CLI compiles them (`not (a: b)`,
  `(a: b) and (c: d)`).
- A media query's `not` modifier keeps the case it is written in
  (`@media NOT ALL`), as the official CLI keeps it; zsass wrote `not`.
- An at-rule whose name holds an interpolation that is not plain text
  (`@a#{$x} b`, `@a#{1 + 1} b`) was written out with the interpolation
  unevaluated when a prelude followed the name, and an undefined variable
  in the name was no error.
- `progid:name(...)` is read wherever an expression is, as the official
  CLI reads it. Outside a declaration's value zsass kept only `progid`
  (`@each $i in progid:foo(a)`, `"#{progid:foo(a)}"`) or reported an error
  (`@return progid:foo(a)`, `@if progid:foo(a)`, `a#{progid:foo(a)} {}`).
- An interpolation in a selector that holds no expression (`a#{} {}`,
  `"#{)}" {}`) is reported as `Expected expression.`.

## 0.5.4 (2026-11-29)

### Security
- More of the work a stylesheet can cause is bounded by the compilation's
  limits, so hostile input fails with a limit error instead of exhausting
  the stack, memory, or time: recursion in selector and calculation
  diagnostics, `if()` conditions, `@import ... supports()` normalization,
  `color.mix()` diagnostics, and calculation text normalization; repeated
  scans in `min()`/`max()`, value classification, superselector checks,
  and string comment compression; and the selectors `@extend` generates
  across the whole compilation. A selector with more than 65,535 simple
  selectors of one kind no longer overflows its specificity count.

### Changed
- The default `max_syntax_depth` is 1,024 (was 512): sass-spec nests an
  expression 765 deep, which the official CLI reports a syntax error in.

### Fixed
- zsass accepted `@supports ((a) and (b): c)`, `(not (a): b)`,
  `((a) b)`, a `progid:` value whose name is not followed by `(`
  (`progid:foo.bar`, `progid:a.#{b}(c)`), and an at-rule name whose
  interpolation is no expression (`@a#{)}`); the official CLI rejects them.
- `@import ""`, and a `.sass` `@import` with nothing after it on its line,
  load the importing file itself, which the official CLI reports as a
  file already being loaded; zsass imported the next line's text or
  reported a missing stylesheet. The `@import` deprecation warning is
  shown for every `@import` of a Sass file, as the official CLI shows it,
  before the error that the import may end in.
- More errors are reported as the official CLI reports them: inconsistent
  indentation in the indented syntax, an interpolation in a string that
  starts with a closing bracket, a missing mixin argument before an
  undefined variable in the `@include`'s content block, a bare
  declaration in a file `@import`ed into a style rule, and a module
  configured with `with` after `meta.load-css()` loaded it.
- zsass accepted, as raw CSS, values the official CLI rejects: a `!` other
  than `!important` (`c !ie`, `c !`), a map entry with no `:`
  (`(a: 1, b)`), an argument that cannot start an expression (`c(~d)`,
  `c(;)`), `u+` with no hex digit after it, a keyframe selector other
  than `from`, `to`, or a percentage, a line indented beneath an `@import`
  with conditions, and a `.sass` declaration continued past an operator
  onto a line with a `:`. A stray `}` in the indented syntax was ignored.
- zsass rejected `@supports (a b: c)` and `@supports not(a: b)`, and the
  keyframe selector `.5%`; it kept `FROM` and `TO` in upper case. They
  compile as the official CLI compiles them (`not (a: b)`, `from`).
- A syntax error in a file loaded by `@use`, `@forward`, or `@import` is
  shown in that file, under the rule that loaded it, as the official CLI
  shows it; zsass showed its position in the loading file.
- More errors are reported as the official CLI reports them: a stray `}`,
  a statement starting with `!`, an unknown variable flag, an unclosed
  interpolation in a comment, a `@function` result or custom property with
  lines indented beneath it, plain CSS silent comments, rest arguments,
  empty math functions, and trailing combinators, malformed `@supports`,
  `@import ... supports()`, `if()`, keyframe, attribute, and parenthesized
  selectors, a selector ending in a combinator used as a parent, a nested
  property with a style rule in it, `@else` with no block, `@include ...
  using` with no block, and incompatible units in a `with` configuration.
- More errors are reported as the official CLI reports them: `if()` with
  missing arguments, `selector.simple-selectors(null)`, `@extend &`, a
  declaration in a `@function`, `@include` of a `--` name, a `{` block
  in the indented syntax, and two statements on one line of it.
- More errors are reported as the official CLI reports them: an `@extend`
  outside a style rule or of a compound or complex selector, a keyword
  argument map with a key that is no string, a plain CSS function given
  keyword arguments, an unknown at-rule in a function or nested property,
  an `@import` not found or loop, an unterminated string, comment, or
  block, a bare `%`, a malformed unicode range, and a malformed
  `@supports` declaration.
- zsass printed an internal "zsass-emit phase=writeTo err=..." line before
  some errors; it is shown only with verbose errors.
- `round()` of three arguments takes its strategy first only, as the
  official CLI does; zsass took one in any place.
- More errors are reported as the official CLI reports them: a number with
  a compound unit in a calculation, `min()`/`max()` of incompatible
  numbers, `round()`'s strategy and step, two values with no operator in
  `calc()`, a selector with no block (`expected "{".`), an interpolated
  selector that does not parse, an empty `@extend`, an unclosed parameter
  list, a `@supports` with no condition, a nested custom property, and a
  `@mixin` named with `--`.
- `@error` is reported once, as other errors are: its message, the
  `@error` rule, and the trace; one in a function or mixin at the call
  that ran it, as the official CLI reports it. zsass followed the message
  with "Error: Compilation failed.". An `@include`'s span no longer takes
  in its `;` or content block.
- `@for` checks its bounds when the loop runs, as the official CLI does:
  a bound that is no number or no int fails ("1.5 is not an int."), and
  so does a `to` whose unit `from`'s cannot take. zsass looped over
  `1.5` or `"foo"` from a variable, and rejected a literal one in a
  function never called.
- `@use` and `@forward` after an `@import`, a mixin, or a function are
  rejected, as the official CLI rejects them; zsass took them. `@mixin
  a;` and `@mixin a.b()` say they expected `{`.
- `selector.append()` takes a suffix such as `.c` after `*` or `a|*`,
  which zsass rejected.
- More errors are reported as the official CLI reports them: a default
  namespace that is no identifier, a built-in module configured, a
  variable configured twice, a module that loads itself, an indented
  line after `@forward`'s `show` list, a built-in function given an
  argument twice or one it does not take, `map.merge()`, `map.set()`,
  `list.slash()`, `math.percentage()`, `selector.append()`, and a
  selector argument that does not parse.
- `@use "./a"` and `@use "../a"` (and `@import`, `meta.load-css()`) are
  found when the input stylesheet is given by a relative path with no
  directory (`zsass input.scss`); zsass failed with "Can't find stylesheet
  to import.".
- `ns.$a: b !default` assigns another module's variable as `!default`
  does; zsass failed to parse it. `ns.$a: b !global` is rejected as the
  official CLI rejects it.
- A namespace is matched exactly, as the official CLI matches it: `a_b`
  and `a-b` are two namespaces. A module `@use`d twice under one
  namespace fails with "There's already a module with namespace".
- A color space name no longer takes `_` for `-` (`xyz_d50` is unknown),
  and a `$with` key in `meta.load-css()` and `meta.load()` is the name
  without `$`, so `("$a": b)` configures `$$a`.
- The global HSL color functions (`darken()` and the like) take an
  `hsl()` or `hwb()` color with a missing channel, as the official CLI
  does, and say they take legacy colors only when given another.
- A malformed member reference (`.a`, `a.`, `a.b` with no call, `a.-b`)
  is rejected as the official CLI rejects it; zsass wrote some of them as
  they were.
- More errors are reported as the official CLI reports them:
  `color.mix()`'s `$method`, `color.invert()` and `color.mix()` for
  non-legacy colors, an unknown channel name in `color.adjust()` and the
  like, `color.complement()`'s `$space`, `color.to-gamut()`'s `$method`,
  `meta.calc-name()` and `meta.calc-args()`, `meta.call()` and
  `meta.apply()` with no target, `content-exists()` outside a mixin, a
  content block for a mixin that takes none, the `meta.load-css()`
  errors, a member two global modules provide or two forwarded modules
  define, and a built-in function given too many arguments.

## 0.5.3 (2026-11-28)

### Fixed
- More syntax errors say what was expected, as the official CLI does:
  malformed `@use`/`@forward` clauses (which zsass went on to load),
  `@include .member`, a number ending with a dot, a unicode range with
  too many digits, and an attribute modifier that is no single letter.
- A function's or mixin's arguments are reported in the official CLI's
  order: a missing argument before an unknown name, several unknown names
  at once, and an argument passed both by position and by name.
- `color.darken()` and the other global color functions `sass:color`
  lacks say so and recommend the `color.adjust()` call to make. The
  color, math, selector, and meta functions name the argument that has
  the wrong type.
- Syntax errors say what the parser expected, as the official CLI does
  (`expected ")".`, "Expected identifier.", "Expected string.", "Nothing
  may be indented beneath a @use rule.", and the like), where zsass said
  "Invalid CSS syntax.".
- Malformed `@media` and `@supports` conditions, misplaced parent
  selectors (`pre&`), and malformed CSS `if()` conditions are reported as
  the official CLI reports them.
- `@use`, `@forward`, and a Sass `@import` where they are not allowed (in
  a rule, mixin, function, or control directive) fail with "This at-rule
  is not allowed here."; zsass loaded a nested `@use`. Two CSS `if()`
  conditions with no operator between them are rejected.
- `meta.inspect()` and the "Function not found" error escape a control
  character in a quoted string as CSS output does (`"a\a b"`), and
  `meta.load()` of a URL two files match lists them.
- `@use`/`@forward` after other rules, setting a built-in module's
  variable, a content block for a mixin that takes none,
  `meta.get-function()` of a name not found, and a duplicate map key are
  reported as the official CLI reports them.
- The selector functions report `&` they may not take ("$extendee: Parent
  selectors aren't allowed here."), and an ambiguous import lists the
  files it could mean.
- A mixin or function declared where it may not be, `@return` outside a
  function, a reserved function name, a declaration outside a style
  rule, and a required `@extend` that extends nothing are reported as
  the official CLI reports them.
- An amount or weight out of range says so ("$weight: Expected 101% to
  be within 0% and 100%.").
- A plain CSS file that uses Sass says which feature it may not use
  ("Sass variables aren't allowed in plain CSS." and the like), and
  `a (b)` in one is rejected as the official CLI rejects it.
- The color functions name the argument that is no color ("$color: 1 is
  not a color."), and `color.channel()` and `color.to-space()` report
  their channel and space as the official CLI does.
- A namespace no `@use` brought in is reported as "There is no module
  with namespace \"other\".", in references and in the `meta` functions'
  `$module`; a private member's error comes first.
- `@use`/`@forward` `with` and `meta.load-css()` `$with` report a
  variable not declared with `!default` and a module already loaded as
  the official CLI does. A module-level variable more than one
  `@use ... as *` provides is ambiguous when it is assigned, which zsass
  allowed.
- The selector functions report a value that is no selector and text
  that ends too soon as the official CLI does.
- Lists in error messages and `meta.inspect()` are written as the official
  CLI writes them: once in parentheses, and a slash-separated list in a
  comma-separated one without them.
- A variable's or function's value in a calculation is checked as the
  official CLI checks it: "Value true can't be used in a calculation."
  for a boolean, null, quoted string, color, list, map, or function, where
  zsass wrote `calc(1 + true)`. A global `min()`, `max()`, `abs()`,
  `pow()`, `atan2()`, or `sin()` given an identifier writes the CSS call,
  and a `sass:math` function given text fails ("$number: var(--a) is not
  a number.").
- `calc(a b)`, `calc(1 a)`, and `calc(var(--a) -1px)` are written as they
  are, as the official CLI does; a sign after whitespace (`a -1`) is no
  longer written as an operation.
- `min()`, `max()`, `round()`, and `abs()` whose arguments are no
  calculation are the Sass functions: `round(7 % 3)` is 1, and they warn
  "Use math.round instead." as global functions.
- A calculation's arguments are checked as the official CLI checks them,
  when the calculation is evaluated: "This operation can't be used in a
  calculation." for `%`, `==`, `and`, and the like; "This expression
  can't be used in a calculation." for a quoted string, boolean, null,
  color, list, or unary operation; "Missing math operator."; a `+` or `-`
  without whitespace around it; the count of arguments ("2 arguments
  required, but only 1 was passed."); and keyword and rest arguments.
  zsass accepted some of these (`calc($x % 2)`, `calc(-$x)`,
  `sin($number: 1)`) and rejected `pow(var(--a))`, `calc(#{7 % 3})`, and
  `round(7 % 3)`.
- `acos(1px)`, `sqrt(16px)`, `pow(10%, 10)`, and the like report
  "Expected 1px to have no units.", and `sin(1px)` "$number: Expected 1px
  to have an angle unit (deg, grad, rad, turn).", as the official CLI
  does.
- `meta.inspect()` and error messages write a number whose unit has
  several factors as the official CLI does: `calc(2px * 1px)`,
  `calc(0.5 / 1px)`.
- `color.adjust()`, `color.scale()`, `color.complement()`, and
  `color.invert()` report changing a missing or powerless channel as the
  official CLI does ("$hue: Because the CSS working group is still
  deciding on the best behavior, Sass doesn't currently support
  modifying missing channels (color: hsl(none 0% 50.1960784314%)).").
- An error in code that `@import` brought in, and the Sass `if()`
  warning in an imported file, point into that file, and their trace
  lists each `@import` and call that led there, as the official CLI
  does. Traces write such a file's path without a leading "./".
- rgb(), hsl(), and hwb() accept positional and named arguments mixed
  (`hsl(10, $saturation: 20%, $lightness: 30%)`), and report arguments no
  overload takes as the official CLI does. The global hwb() takes only
  `$channels`.
- The color constructors rgb(), hsl(), hwb(), lab(), lch(), oklab(),
  oklch(), and color() say why they reject their arguments, as the
  official CLI does: the list's shape ("Expected a space- or
  slash-separated list, was (1, 2, 3)"), the number of channels ("The
  rgb color space has 3 channels but (1 2) has 2."), a channel that is not
  a number or has the wrong unit, the alpha, and the color space.
- A warning from code that `@import` brought in points into the imported
  file, and its trace lists each `@import` that led there, as the
  official CLI does.
- color.scale(), color.adjust(), and color.change() report argument
  errors as the official CLI does ("$red: Expected 1px to have unit "%"
  or no units.", "$chroma: Color space rgb doesn't have a channel with
  this name.", "$alpha: c is not a number.", and the like) instead of
  "Compilation failed.".
- A built-in call with too few or too many arguments names the missing
  argument ("Missing argument $color.") or the count ("Only 2 arguments
  allowed, but 3 were passed."), from the signatures the official CLI
  reports, generated by `scripts/probe_builtin_signatures.py`.
- An operation its operands do not support reports `Undefined operation
  "2px + red".` (or, for `+`, `-`, and `/` with a map, "(a: b) isn't a
  valid CSS value.") instead of "Compilation failed.".
- A global built-in function with a module equivalent warns as the
  official CLI does (`global-builtin`: "Use math.percentage instead."),
  once its arguments are bound and not for the CSS filter functions
  (`grayscale(50%)`); the table of replacements is generated from the
  official CLI by `scripts/probe_global_builtins.py`.
- The Sass `if()` function warns when parsed (`if-function`), with the CSS
  `if()` that replaces it, `if(sass(c): a; else: b)`.
- lighten(), darken(), saturate(), desaturate(), opacify(), fade-in(),
  transparentize(), fade-out(), and adjust-hue() warn as the official CLI
  does, by the name they were called, with the color.scale() and
  color.adjust() calls that do the same to the color, after their
  arguments are checked.
- Errors for incompatible units name the operands as the official CLI
  does: `1px - 1s`, `1px < 1s`, and `1px % 1s` report "1px and 1s have
  incompatible units.", and calc(), min(), max(), clamp(), round(),
  mod(), rem(), atan2(), and hypot() report "1px and 1s are
  incompatible." (or "Number calc(1px * 1px) isn't compatible with CSS
  calculations.") instead of "Compilation failed.".
- calc() checks a sum the way the official CLI does, folding it left to
  right and comparing only operands that are numbers by then:
  `calc(1px + 1em + 1s)` is kept, `calc(1px + 1in + 1s)` fails on `97px
  and 1s`, and a parenthesized group is checked on its own. Relative
  lengths such as `em` count as lengths, and `x` is an unknown unit.
- clamp() rejects a unitless argument mixed with ones that have units,
  and `clamp(1PX, 1s, 2px)` fails as `1PX and 1s` instead of being kept.
- A calc() with variables, such as `calc($x + 1s)` with `$x: 1px`, fails
  with "1px and 1s are incompatible." instead of being kept; interpolated
  text is still not checked.
- A deprecation raised by a built-in call in a `@use ... with` or
  `@forward ... with` value is reported, located at the call.
- A fatal deprecation is reported as the official CLI does: one error
  with the deprecation's message, "This is only an error because you've
  set the <id> deprecation to be fatal.", and the source frame of the
  call, instead of a separate "Deprecation [<id>]" line and "Fatal
  deprecation.".
- The `@import` deprecation includes "More info and automated migrator:
  https://sass-lang.com/d/import" and is located at the URL.
- A deprecation from a built-in call that zsass would fold ahead of time,
  such as one in a `meta.load-css()` `$with` map, is no longer lost: the
  call is left to run, and warns.
- Errors and warnings in the arguments of `@include` are located there;
  they pointed at the first line of the file.
- Deprecation warnings and `@warn` are written as the official CLI writes
  them: a deprecation shows the source line with a caret under the call,
  both show the trace of calls that led there (`f()`, `m()`, `@use`, ...,
  `root stylesheet`), and each is followed by a blank line.
- Up to five deprecation warnings of each kind are shown, then "WARNING:
  N repetitive deprecation warnings omitted." at the end, as the official
  CLI does; `--verbose` shows them all. Only one of each kind was shown.
- A map or an empty list used as a CSS value fails with "(x: 1) isn't a
  valid CSS value." instead of "Compilation failed.", and so does one
  interpolated into a value, a selector, a property name, or an at-rule
  prelude, which zsass wrote out as text.
- `@debug` writes a value other than a string as `meta.inspect()` does:
  `()` and the quotes of strings inside a map were lost.
- The slash-div deprecation reads as the official CLI's: "Using / for
  division outside of calc() is deprecated ...", with the recommendation
  `math.div(a, b) or calc(a / b)` built from the source (only
  `math.div()` for two numbers that are the whole value of a variable or
  `@return`), instead of a placeholder sentence. A division that zsass
  folded ahead of time no longer loses it.
- A warning in a module that a `@use` or `@forward` loads lists that
  rule, and the ones above it, in its trace.
- `%` between numbers with compatible units converts the right operand:
  `7cm % 1in` is `1.92cm` instead of an error.

## 0.5.2 (2026-11-28)

### Fixed
- A `calc()` with a variable no longer adds units of different kinds as
  if they converted: `calc($x + 2ms)` with `$x: 1px` gave `1.002px`.
- A `calc()` with interpolation, such as `calc(#{2} * 1px + 1s)`, is kept
  as CSS instead of failing.
- Units are case-sensitive, as in the official CLI: `1PX + 1in` and
  `1Px + 1px` fail with incompatible units instead of converting, and the
  known units are spelled `q`, `Hz`, and `kHz`.
- A top-level read of a global that only an unrun `!global` in a flow
  block sets fails with "Undefined variable.", as one in a callable does.
- A function or mixin that reads a global only a `!global` assignment
  inside a callable or flow block sets, which has not run, fails with
  "Undefined variable." instead of reading null.
- Deprecation warnings from built-in functions are located where the
  function was called, instead of at `0:0`.
- `math.random()`, `list.nth()`, and `list.set-nth()` warn
  (`function-units`) about a number with a unit they ignore, and only the
  global `abs()` warns (`abs-percent`) about a percentage, not
  `math.abs()`, as the official CLI does.
- A parameter default that reads a variable nothing has set, such as
  `@mixin m($x: $u)`, fails with "Undefined variable." instead of an
  internal compiler error.
- A new variable assigned in a top-level `@if` or loop stays in that
  block even when a function or mixin names a global of that name, so the
  mixin's read is undefined, as in the official CLI.
- `meta.load-css()` passes a configured number with a unit, such as
  `$with: (u: 2px)`, to the module; it was lost, leaving the default or
  nothing.
- `min()`, `max()`, `math.min()`, and `math.max()` compare numbers with
  compound units, such as `calc(1px * 1px)` or `1px / 1s`, when every
  unit factor converts, instead of failing; incompatible ones report
  `calc(1px * 1px) and 1px have incompatible units.` as the official CLI
  does.
- `meta.get-function("min")` and `"max"` return the Sass functions, which
  refuse incompatible units and `var()`, as the official CLI does; a plain
  `min()` call still stays as CSS.
- `string.unquote("&")` gives the text `&`, not the parent selector,
  as the official CLI does.
- A list built up with `list.append()` in a loop takes memory and time in
  proportion to its length. Each append copied the whole list, so 25000
  appends needed about 2.5 GB and hit the memory limit; they now take
  10 MB.
- Many independent `@extend`s compile in about linear time: 8000 rules
  each extended by its own rule took 0.95 s and 30000 took about 13 s;
  they now take 0.10 s and 0.45 s.
- A function or mixin that reads a variable nothing has set fails with
  "Undefined variable." instead of reading it as null, which dropped the
  declaration and compiled without an error.
- An error raised while a function or mixin runs shows the source line,
  underlines the whole expression, and lists each call down to the root
  stylesheet (`f()`, `m()`), and it is reported once, not twice, as the
  official CLI does.
- `@supports` drops parentheses around a single parenthesized condition
  inside `and`/`or` too, such as `((x)) and ((y))`, and so does the
  `supports()` condition of a plain-CSS `@import`, as the official CLI
  does.
- An error on a very long line is reported quickly: the indentation and
  carets under the line were written one character at a time, which took
  2.3 s for a 7.5 MB line and now takes 0.02 s.
- `list.nth()` and `list.set-nth()` refuse an index that is not an int,
  such as `1.5`, instead of rounding it down, and `math.min()` and
  `math.max()` refuse numbers with incompatible units, such as `1px` and
  `2em`, as the official CLI does. The global CSS `min()` and `max()`
  still keep such a call as CSS.
- `string.split()` accepts a `$limit` with a unit, as the official CLI does.
- Error messages for invalid arguments to `list.nth()`, `list.set-nth()`,
  `list.join()`, `list.append()`, `math.random()`, `math.min()`,
  `math.max()`, `string.slice()`, `string.insert()`, and `string.split()`
  match the official CLI, such as `$n: 1.5 is not an int.`; an unquoted
  string in such a message is written without quotes; and "1 was passed"
  replaces "1 were passed".
- The `sass:selector` functions accept comments in a selector argument,
  such as `selector.parse(".a /* note */ .b")`, as the official CLI does.

### Changed

- `@extend` with many extenders of one selector is about 8% faster: the
  duplicate-extender check looks only at entries with an equal extender.


## 0.5.1 (2026-11-27)

### Changed
- The release workflow uses newer pinned versions of actions/checkout
  (7.0.1), actions/download-artifact (8.0.2), docker/login-action (4.8.0),
  and docker/setup-buildx-action (4.4.1). The compiler and the published
  binaries are unchanged from 0.5.0.

## 0.5.0 (2026-11-27)

### Security
- The installers require the release archive's Sigstore signature: without
  cosign they stop and say how to install it, and `--skip-signature`
  (`-SkipSignature` on Windows) installs with the SHA256 check only. The
  installers are published, signed, with each release, and the README
  installs by downloading and verifying them instead of piping the default
  branch into a shell. The container image and the Homebrew formula are
  built only from archives whose signature verifies.
- `scripts/compat_disposable.py` installs a downloaded project's packages
  with lifecycle scripts disabled and skips bower, unless
  `--allow-lifecycle-scripts` is given.
- Compilation stops with an error instead of crashing, hanging, or running
  out of memory on small hostile inputs: deeply nested syntax, values or
  selectors nested at run time, endless loops, and `@extend`s whose
  combinations multiply. Limits on syntax depth, VM steps, generated rules,
  `@extend` expansion, source size, output size, and memory apply by
  default, so values that double each step stop as well. Each
  has a stable diagnostic code, such as `ZSASS_LIMIT_VM_STEPS`, and fails
  with exit code 65.
- Numbers too large for a 64-bit integer, passed to `list.nth()`,
  `math.random()`, the string functions, and similar, are refused instead
  of being converted out of range, which crashed a safety build and was
  undefined behavior in a release build. 2^63 reads as the largest 64-bit
  integer, as in the official CLI. `math.random()` refuses a limit above
  2^32, as the official CLI does.
- Comparing values counts toward the step limit by the values and text it
  visits, so equality on lists that share structure, map keys that are
  maps or long strings, and large map literals stop at the limit.
- The CLI's Docker image runs as an unprivileged user, is built from the
  release tag it is published for, and pins its base image by digest.

### Added
- `CompileOptions.limits` and `CompileFilesOptions.limits`
  (`CompileLimits`), with `CompileLimits.unlimited()`, and `--no-limits` for
  the CLI.
- `CompileOptions.cancellation_check` stops a compilation from the caller,
  for example at a deadline.
- `CompileOptions.file_import_policy` (`.disabled`, `.unrestricted`, or
  `.roots`) decides which files `@use`, `@forward`, `@import`, and
  `meta.load-css()` may read; `CompileOptions.forUntrustedInput(roots)` sets
  it with the default limits. The default stays `.unrestricted`, as in Sass.

### Fixed
- The CLI's CSS cache is keyed by where the input and load paths lead and
  by the output style, syntax, fatal deprecations, and limits. Compiling
  again with another `--style` returned the cached CSS, and projects
  sharing `ZSASS_CSS_CACHE_DIR` could get each other's CSS. The cache moves
  to a new directory, so older entries are not used.
- `compileFiles` and a CLI batch no longer let an entry that configures a
  module, or uses Sass `@import`, change what another entry gets from that
  module, including when the configuring `@use ... with` or `@import` is in
  a module the entry loads.
- A fatal deprecation (`--fatal-deprecation`) fails the compilation with
  `--quiet` or `--silence-deprecation` too, as in the official CLI; before,
  `--quiet` turned it into a success.
- `compileFiles` compiles one entry at a time until a thread-capable
  `io_facility.io` is installed, since the default one provides no
  concurrency.
- `@extend` applied by many rules to the same selector no longer holds the
  work of every rule at once: 1000 rules extending one placeholder take
  tens of megabytes instead of nearly a gigabyte.
- A selector with `:is()`, `:not()`, or another pseudo-class nested more than
  32 levels deep is no longer an "Invalid CSS syntax" error.
- `@use`, `@forward`, `@import`, and `meta.load-css()` load a stylesheet
  named by an absolute path, as the official CLI does.

## 0.4.4 (2026-11-26)

### Changed
- Building from source needs Zig 0.17.1 or newer (0.16.0 before). The
  released binaries and the container image are built with it; what
  `zsass` writes for a stylesheet is unchanged.
- Large stylesheets compile about 3% faster: three scans over each
  declaration value end early when the value cannot hold what they look
  for.

### Fixed
- `mix()`, `complement()`, `invert()`, `grayscale()` and `ie-hex-str()`,
  and the same functions of `sass:color`, no longer report a
  `color-functions` deprecation. Sass does not deprecate them, so a
  stylesheet that used one failed under
  `--fatal-deprecation=color-functions` and warned otherwise.

## 0.4.3 (2026-11-25)

### Fixed
- Numbers written with a slash between them stay that text when they are
  divided by something that is not a number: `grid-area: 1 / 2 / auto` is
  `1/2/auto`, not `0.5/auto`. In parentheses, on the right of an operator,
  and through a variable the division still happens.
- Compressed output keeps `/*!` comments, and a stylesheet does not end
  with a semicolon.
- Compressed output leaves the prelude of an at-rule as it is, apart from
  a media query list: `@layer a, b`, `@supports (a: b) or (c: d)`, and
  `@container` keep their spaces. `@import` has no space before its URL,
  and `(width >= 64rem)` keeps the spaces around `>=`.
- Compressed output writes a color in the shorter of `rgb()` and `hsl()`
  whichever form it had, as the official CLI does: `hsl(40, 70%, 30%)` is
  `rgb(51%,37%,9%)`, and `rgba(204, 204, 204, 0.5)` is
  `hsla(0,0%,80%,.5)`.
- Compressed output keeps the arguments of a function as they are
  (`linear-gradient(to right, white, transparent 0.5%)`), except in
  `calc()` and the other calculations, where numbers lose their leading
  zero and commas their space. `:nth-child(2n + 1)` keeps its spaces.
- Compressed output leaves a value that is one unquoted string as it is,
  shortens a number beside an interpolation, treats a custom property whose
  name comes from an interpolation (`#{$name}: $value`) as an ordinary
  declaration, and in plain CSS keeps color names and `rgb()` calls.
- Compressed output drops the zero of a number that was rounded to be
  written, after a minus sign as well (`-.075em`), and keeps the zero of
  one with ten decimals as they are (`0.0333333333em`).
- Compressed output leaves an unquoted string in a list as it is, and the
  parts of a value joined by `/` when one of them is not a number
  (`center/0.4rem`). A string made by an interpolation stays when it
  reads as a comment.
- In a calculation kept in a variable or returned by a function, compressed
  output keeps the zero of a number an interpolation put there
  (`calc(0.375rem + var(--w))`) and drops the zero of one written beside it.
- Compressed output picks the shorter of `rgb()` and `hsl()` from the
  channels of a color before they are rounded, so the last digit matches.
- In plain CSS, compressed output shortens the `rgba()` a hex color with an
  alpha channel becomes.
- Compressed output writes a string given to `clamp()`, `min()`, or
  `max()` as it is (`clamp(13px,0.875rem,22px)`), and keeps the zero of a
  number an interpolation put into a calculation that is written in the
  declaration itself.
- `@extend` with the target repeated in a selector leaves out a result
  that another result covers (`.g .f .f:hover` next to `.g .f .f`), as the
  official CLI does after each `@extend` rule for a list of up to 100
  selectors. This is done where the selector is two simple selectors
  (`.a .a`) and its extenders are plain chains of descendants. A single
  extender that has both an ancestor and a sibling combinator is also
  combined with itself (`.x .f + .g .f + .g`).
- `compileSourceToCss` and `compileSourceToCssWithSourceMap` no longer
  leak with an allocator that is not an arena. Lists returned by built-in
  functions (`list.append()`, `map.merge()`, `selector.nest()`, ...) were
  never freed. Each compile now runs in an arena of its own on top of the
  given allocator, as the CLI does, and only the result is allocated with
  the allocator itself.
- `selector.is-superselector()` follows the official CLI on `:not()`
  (`:not(.c.d)` covers `:not(.c)`, `:not(a)` covers `b`, nothing without a
  `:not()` of its own is covered otherwise), on `:is()` and its kin (a list
  is covered only when every selector in it is; two of different names are
  not compared list against list), and on `*` beside other selectors
  (`*.c` covers `a.c`, not `.c`).
- Numbers written with a slash follow the official CLI inside parentheses
  and in the arguments of a call too: `foo(1/2/x)` and `(a 1/2/x)` keep the
  text, `(1/2/x a)` and `(foo(1/2/x))` divide.
- A signed number right after a word is added to it: `x+1` is `x1`, as in
  the official CLI, where it was left as `x+1`.
- `@extend` is not applied a second time to a selector it produced when
  the target left in it is the extender's own: with `.c + .g {@extend .c}`
  and another extension on the same rule, `.a .c + .g + .g` is no longer
  written.
- `@extend` leaves out a result that its original selector covers when the
  extender has the target itself and is no more specific than the original:
  `b.c {@extend .c}` adds nothing to `:focus.c`.
- `@extend` is reimplemented after the Sass specification's model, with the
  parts the specification leaves open taken from the official CLI's output:
  the order `@extend`s are applied in, how an extender is itself extended,
  how the parents of an extender are woven in, and which generated
  selectors are trimmed. On random stylesheets with chained `@extend`s the
  output now agrees with the official CLI about 98% of the time, up from
  70%; selectors the official CLI writes are no longer missing, and
  stylesheets that made the old implementation loop (a target repeated in
  its own extender, such as `.c .c .c {@extend .c}`) now compile.
- `@extend` keeps the selectors that come of an extender extended by
  itself: with `.d {…}`, `.f.c > .k {@extend .d}`, and
  `.d .m.f {@extend .f}`, the rule gains
  `.f.c > .k .c.m.f > .k .c.m.f > .k` as with the official CLI.
- A mandatory `@extend` reports "The target selector was not found" by
  what the extension itself saw. `.x {@extend :is(.a)}` followed by
  `.y {@extend .a}` and `:is(.a) {…}` is now an error, as with the
  official CLI; `.f .g {@extend .f}` alone, whose own selector holds the
  target, now compiles.
- `selector.replace()` and `selector.extend()` take several extendees one
  after the other, each on what the one before left:
  `selector.replace(".a.b.c", ".a.b, .a.c", ".x")` is `.c.x`, and
  `selector.replace(".c", ".c", ".x, .c")` is `.x, .c`.
- A selector written twice in one list is dropped only when it stands
  next to its repeat: `.a.c, .a.c {…}` extended by `.z {@extend .a}` is
  `.a.c, .c.z, .a.c`.
- A rule whose selector has an escaped space is extended like any other:
  `.a.foo\ bar {…}` with `.x {@extend .a}` is `.a.foo\ bar, .foo\ bar.x`.
- `selector.unify()` uses the unification and weaving of `@extend`, and
  the older code for both is removed. With selectors that hold `:host`,
  `:root`, `:scope`, or a pseudo-element it now gives what the official
  CLI gives: `selector.unify(":host(.x):is(.r)", ":is(.q)")` is
  `:host(.x):is(.r):is(.q)`, `selector.unify(":hover", "::after:hover")`
  is `:hover::after:hover`, and
  `selector.unify(":root ~ .x .a", ".y .b")` is
  `:root ~ .x :root ~ .y .a.b, :root ~ .y :root ~ .x .a.b`. The same
  rules apply where `@extend` unifies: `.c:host(.x):is(.r) {…}` with
  `.d:is(.q) {@extend .c}` gains `.d:host(.x):is(.r):is(.q)`.
- `selector.extend()` and `selector.replace()` use the same implementation.
- `selector.is-superselector()` matches front to back as the official CLI
  does: `.a .x` does not cover `.a.e + .a.b .x`, and `::foo` covers
  `::foo.baz`.
- A style rule counts the `@extend`s that ran before its block was entered,
  also when its first declaration comes after an `@extend` of its own.

## 0.4.2 (2026-11-23)

Tracks Dart Sass 1.108.2. The vendored `sass-spec` pin moves to
`acbdcd391`.

### Added
- `--fatal-deprecation` accepts `-<id>` to exclude a deprecation that a
  version would include, in any order and across repeated flags, and the
  `dart-sass-2` group (Dart Sass 1.107.0). Excluding an id that was not
  included is a usage error.
- The three deprecation flags accept every deprecation id of the official
  CLI, including the ones zsass does not report, so
  `--silence-deprecation=global-builtin` no longer fails.

### Changed
- A stylesheet that is not valid UTF-8 is an error ("Invalid UTF-8.")
  instead of being copied into the output.
- Escapes in selectors have one canonical spelling: `.\61` is `.a`, also
  for `@extend`, `&`, and `sass:selector` functions, while `.\31 0` and
  `.sm\:w-1\/2` keep the escapes they need. An attribute value is decoded
  and written back as an identifier or a string, so `[a="\62"]` is `[a=b]`.
- String functions, `==`, and map or list lookups use the text of a string
  as it is. `string.length("\\61")` is 3 and `"\\61" == "a"` is false;
  earlier releases decoded the backslash a second time.
- `--fatal-deprecation=<version>` no longer includes obsolete deprecations
  and accepts versions up to 1.108.2. A deprecation that is both silenced
  and fatal stays fatal.
- CSS escapes for U+0000, surrogates, and values past U+10FFFF become
  U+FFFD in expressions and selectors instead of an error or an escaped
  spelling (Dart Sass 1.106.0). An identifier that is exactly `\0` is still
  written as `\0 `.
- Function, mixin, variable, parameter, and unit names treat every escaped
  spelling of a name as the same name, so `\24` and `\$` name one member,
  `$a\5f b` is `$a-b`, and `1\65 m` equals `1em` (Dart Sass 1.106.0). A
  string passed to `sass:meta` functions or used as a keyword in a map
  splat is matched as written: `"\\$"` finds that member while `"$"` and
  `"\\24"` do not (Dart Sass 1.108.0).
- An unquoted string built at runtime, such as `string.unquote("\\24")`,
  and the prelude of an unknown at-rule are emitted as written rather than
  with their escapes re-normalized (Dart Sass 1.106.0).
- A plain CSS function call prints its name with escapes decoded, and an
  escaped spelling of `url`, `!important`, `!default`, or `!global` is
  recognized as the plain one (Dart Sass 1.106.0).
- Escapes in the arguments of special functions are canonicalized when the
  value is compiled: `url(\41)` is `url(A)`, and `element(\31)` keeps
  `\31 ` (Dart Sass 1.106.0).
- A unit that reads like an exponent is serialized with an escaped `e`, such
  as `1\65 1` for the unit `e1` (Dart Sass 1.106.0).
- `meta.module-functions()` and `meta.module-mixins()` return maps keyed by
  quoted strings, and `meta.inspect()` writes a function or mixin reference
  as `get-function("name")` without a `$module` argument.
- `even`, `odd`, and `n` in `:nth-child()` and `:nth-last-child()` are
  written lowercase, with escaped letters decoded.
- Private-use code points U+FFFFE, U+FFFFF, U+10FFFE, and U+10FFFF are
  written as escapes in expanded output, like the rest of planes 15 and 16.

### Fixed
- `@extend` covers every combination when its target appears more than
  once in a selector. `.a + .a` extended by `.f` is now
  `.a + .a, .f + .a, .a + .f, .f + .f`; `.f + .f` was missing, and
  `.a .a .a` gave four of its eight selectors. `selector.extend()` and
  `selector.replace()` follow, so `selector.replace(".a .a", ".a", ".f")`
  is `.f .f`. A selector whose extensions would make more than 1024
  combinations is extended one compound at a time as before.
- A parameter list that declares the same parameter twice is an error
  ("Duplicate parameter."), including when one of them is a rest parameter
  (Dart Sass 1.106.0).
- In the indented syntax, an indented first statement is an error wherever
  in the file it appears (Dart Sass 1.106.0).
- A surrogate escape such as `\d800` in a declaration value no longer
  crashes the compiler.
- A string literal with escapes is no longer compared or concatenated as
  source text when an expression is folded at compile time, so a top-level
  `@if \61 == a` is true. A module configured with such a literal
  (`@use "m" with ($a: "\61")`) receives its decoded value.
- `-\41` is the identifier `-A` rather than a negated `\41`.
- `meta.load-css()` works inside `@media`, `@supports`, and other at-rule
  blocks; it failed with a compile error. Nested in a style rule or an
  at-rule, the loaded rules are no longer separated by blank lines,
  comments get a rule of their own, and keyframe selectors are left alone.
  A chain of more than 200 modules that load one another is an error
  instead of a crash.
- Compressed output removes an empty rule without the block around it.
  `@media print { a { /* x */ } b { c: d } }` lost its `@media`.
- A module loaded through `@forward ... with ($a: 1 !default)` takes the
  value the using module configured when a top-level `@if` is evaluated,
  and an outer `@forward` default takes precedence over an inner one. A
  prefixed name (`@forward "m" as p-*`) reaches the forwarded module the
  same way.
- `url(a/.5.png)` keeps its path instead of becoming `url(a/0.5.png)`.
- A private-use character in a quoted string is followed by a space when a
  hex digit or a space comes next, so `"\f00c Done"` is no longer printed
  as `"\f00cDone"`. `"#{\f00c}"` and `string.quote(\f00c)` hold the
  character rather than its escape.
- `min(a-b)` and other math functions keep the hyphen of an identifier
  instead of printing a subtraction, and keep space-separated operands such
  as `min(var(--a) var(--b))` instead of adding them.
- An attribute selector value with an escape, such as
  `a[href^="http\3a //"]`, is no longer printed with a doubled backslash.
- A selector name with an escaped comma or bracket, such as
  `.grid-cols-\[1fr\2c 2fr\]`, compiles.
- An escape followed by an interpolation in a function name, such as
  `a\62#{1}(2)`, no longer produces a different character.
- The space that ends a hex escape is kept apart from the whitespace after
  it: `.\31  .b` stays a descendant selector instead of becoming the
  compound `.\31 .b`, and `\31  x` stays two values. The same holds across
  a comment, in custom properties, after `@extend`, and in compressed
  output, which printed `.\31 +.b` as `.\31+.b`. A lone escaped hyphen is
  written `\2d ` and a hyphen before a digit as `-\31 `.
- `selector.nest()` returns a selector list rather than a string.
- Compressed output writes the selectors given to `:is()`, `:not()`, and
  the other selector pseudo-classes without a space after the comma, and
  turns a line break inside a custom property value into a space instead
  of joining the two tokens. A `/* */` inside a string or a custom
  property value is kept; it was removed as if it were a comment. A
  string keeps a space before `{` and a `;` before `}`, and an escaped
  `;` or one inside `url()` is no longer dropped before a closing brace.

## 0.4.1 (2026-10-21)

### Fixed
- A loud comment before `@use` or `@forward` is emitted once, even when a
  later module loads the same dependency again (Dart Sass 1.104.1).
- `%` with a negative divisor returns a result with the divisor's sign in
  release builds, such as `-3` for `1 % -4`. Earlier release binaries
  returned the dividend's remainder instead (`1`).

## 0.4.0 (2026-10-21)

Tracks Dart Sass 1.105.2. The vendored `sass-spec` pin moves to
`530e761ec`.

### Added
- First-class modules (Dart Sass 1.105.0): `meta.load()` and
  `meta.get-module()` return module values, which `meta.css()` and the
  `$module` argument of `sass:meta` functions such as
  `meta.module-variables()` and `meta.function-exists()` accept.

### Changed
- Exact negative zero is serialized as `-0` (Dart Sass 1.104.0).
  `math.sqrt()`, `math.pow()`, `math.log()`, and the trigonometric functions
  keep the sign of a zero result. Zero `%`/`mod()` results are positive, and
  zero `rem()` results are negative when the operand signs differ.
- Legacy `rgb()`/`rgba()` colors with a non-integer channel are serialized
  with percentage channels (Dart Sass 1.101.4).
- rec2020 uses the 2.4 gamma transfer function (Dart Sass 1.102.0).
- Color space conversions preserve analogous sets of missing channels, and
  NaN, negative zero, and infinite polar hues become 0 (Dart Sass 1.103.0,
  1.104.0).
- A type selector written directly after another compound (`[a]b`) starts a
  new compound joined by a descendant combinator (Dart Sass 1.100.0). The
  `adjacent-compounds` deprecation warning is not emitted yet.
- Color conversion matrices and hue normalization match Dart Sass to the
  last bit for far out-of-range channels, and rec2020 converts to OKLab
  directly through LMS.
- Plain-CSS `if()` branch values use their CSS serialization, so quoted
  strings keep their quotes (Dart Sass 1.101.4).

### Fixed
- `@extend` inside `@media` no longer applies to rules in a different media
  query; it fails with "You may not @extend selectors across media
  queries.", and extending the same selector from different media queries
  fails as in Dart Sass 1.105.1.
- A `/` right after a `:` in a variable value parses as a unary slash.
- A variable value starting with an at-rule keyword is rejected.

## 0.3.5 (2026-07-07)

### Added
- `CompileFileResult.err_css` in the batch embedding API (`compileFiles`):
  a CSS payload for failed entries that renders the diagnostic as a comment
  plus a `body::before` rule, so embedders that write compile output to disk
  can mirror the CLI's `--error-css` behavior and surface the error on the
  page instead of silently serving stale CSS. Parse errors in the entry file
  reconstruct the inner-most source frame (file, line, caret) the same way
  the CLI does; resolver/VM errors reuse the rendered diagnostic including
  the `@use`/`@import` trace.

## 0.3.4 (2026-07-04)

### Fixed
- Report errors inside `@import`-inlined files at their actual file and
  position with a dart-sass compatible stack trace (`{inner} l:c @import` /
  `{parent} l:c root stylesheet`). Previously the inner file's span was
  projected onto the parent source, producing a bogus location in the
  importing file.

### Added
- `CompileFileResult.err_rendered` in the batch embedding API
  (`compileFiles`): a dart-style rendered diagnostic (message, inner-most
  source frame, and the `@import`/`@use` chain) for failed entries, so
  embedders such as build watchers can show the full error instead of a
  bare error tag.

## 0.3.3 (2026-06-10)

### Changed
- Improve real-world batch compilation throughput by optimizing resolver, VM,
  driver, emitter, builtins, and selector extend hot paths (#20).
- Add import preamble checkpoint reuse and pure-top module state replay across
  batch entries, with guards for configuration, `meta.load-css`, and stateful
  builtins (#20).
- Reduce hot lookup, selector/declaration scan, map, unit, and VM dispatch
  overhead while preserving Sass semantics (#20).

## 0.3.2 (2026-05-19)

### Added
- Publish multi-arch Linux container images to GitHub Container Registry,
  built from the signed GitHub Release archives with SHA256 verification.
- Add a manual workflow for publishing GHCR images for existing release tags.

### Changed
- Document GHCR usage and package the container image on Debian 13
  `trixie-slim` with the project MIT license included in the image.

## 0.3.1 (2026-05-18)

### Fixed
- Improve Sass output compatibility for selector extension, color conversion
  and formatting, calculations, and module resolution edge cases (#16).
- Prevent configured modules from leaking through persistent resolver reuse
  when batch entries may reach `@use ... with (...)` directly or through
  imported sources (#16).
- Harden sass-spec expected-error matching so generic Sass nouns such as
  `function`, `mixin`, and `variable` no longer mask clear diagnostic
  mismatches (#16).

### Changed
- Make real-world fixture normalized CSS comparison diagnostic-only; raw CSS
  differences remain failures (#16).
- Remove project/fixture-specific compatibility shortcuts and replace them
  with general Sass/CSS semantics backed by sass-spec or clean-room Sass CLI
  observations (#16).
- Harden disposable fixture source checks so GitHub SSH/scp URLs for
  prohibited clean-room sources are normalized before denylist validation
  (#16).

## 0.3.0 (2026-05-11)

### Removed
- Drop non-spec `sass:string` / `sass:math` members
  (`string.string`, `string.contains`, `string.replace`, `math.exp`,
  `math.sign`, `math.mod`, `math.rem`) and the legacy globals
  `str-contains` / `str-replace`. Dart Sass treats every one of these
  as undefined; zsass now matches. CSS Values L4 globals
  (`mod()`, `rem()`, `exp()`, `sign()`) still resolve as bare names
  (#14).

## 0.2.0 (2026-05-10)

### Added
- Native filesystem watcher: inotify / kqueue / ReadDirectoryChangesW
  per OS (#9).
- Batch compile keeps going after a failure and reports every error
  (#6).
- Watch prints `[ts] Compiled X to Y.` per file and rebuilds only the
  entries whose `@import` chain changed (#7, #8).

### Fixed
- Batch compile no longer SEGVs on unresolved `@import` (#5).
- Repeated stdio writes append in order when redirected (#7).
- Path splitter handles Windows drive-letter paths (#10).

### Changed
- Watch banner: `zsass is watching for changes.` (#7).
- Release pipeline self-drives via `auto-tag` + chained homebrew
  job (#12).

## 0.1.1 (2026-05-10)

### Documentation
- Overhaul `--help` output: document `<input_dir>:<output_dir>`
  directory mode, drop silently-noop flags from the visible options,
  regroup flags into Diagnostics / Source maps / Input syntax / Build
  behavior sections, and list `ZSASS_CSS_CACHE_STRICT` in the
  Environment block.
- Regenerate bash/zsh/fish completion scripts to cover the full public
  flag set with value-enum completion (and fix a malformed
  `--dry-run=json` entry in the fish script).
- Add a directory-compilation example to `docs/cli.md`.

### Removed
- Drop the unimplemented `--exec` dispatch (the bytecode runner was
  never wired up and only ever exited 64).

## 0.1.0 (2026-05-10)

Initial public release.

### Features
- SCSS and indented `.sass` compilation (lexer -> parser -> Rule IR ->
  VM-based evaluator) without an external libsass / dart-sass runtime.
- Passes the upstream `sass-spec` suite vendored in this release at the
  pin in `tests/sass-spec`: 13,885 / 13,885 cases pass, 6 skipped.
  Compatibility outside cases the suite covers may diverge from
  dart-sass.
- Module system: `@use`, `@forward`, `@import` (legacy).
- Full builtin coverage: `sass:math`, `sass:string`, `sass:list`,
  `sass:map`, `sass:selector`, `sass:meta`, `sass:color`.
- CSS Color Level 4 spaces: `oklab`, `oklch`, `lab`, `lch`, `hwb`,
  `color()`.
- `@extend` with compound unification and recursive extension into
  `:not()` / `:has()`.
- CLI flags compatible with dart-sass: `--style`, `--color`, `--quiet`,
  `--watch`, `--update`, `--load-path`, `--embed-source-map`,
  `--indented` / `--no-indented` / `--scss` / `--plain-css`,
  `--check` / `--dry-run`, `--compile-only`, `--source-map`,
  `--source-map-file`, `--source-map-url`, `--source-map-urls`,
  `--embed-sources`, etc. POSIX `--` terminator is honoured. `--check`
  runs the full parse / resolve / compile / VM / emit pipeline and
  discards the rendered CSS, so `@error`, runtime evaluation, and
  emission failures still surface. `--update` consults the CSS-cache
  manifest when available so changes to imported partials trigger a
  rebuild even though the entry's mtime did not change.
- Source map v3 emission (detached or embedded), `sourcesContent`
  optional.
- Directory and glob compilation.
- Embeddable Zig API (`@import("zsass")`) with structured diagnostics:
  `CompileOptions.diagnostic_sink` runs alongside the legacy fd sink
  and receives `Diagnostic{ level, message, code, file, line, column,
  end_line, end_column }` payloads.
- Shell completions for bash / zsh / fish.
- Cross-platform release binaries: Linux x86_64 / aarch64, macOS
  x86_64 / aarch64, Windows x86_64. Each archive ships a sibling
  `.sha256`, plus `.sig` / `.pem` for Sigstore (cosign) verification.
