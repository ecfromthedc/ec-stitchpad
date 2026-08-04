# pro3-F3: Status Confirmation (Read-Only Audit)

**Frozen SHA:** `1fc0ab0` (absorb 483d1a4)  
**Worktree:** `/Users/ecfromthedc/dev/agents/stitchpad-wt/pro3-f3`  
**Date:** 2026-08-04

## Question 1 — Is the `[a-zA-Z0-9_-]` allowlist applied to `join`?

**Yes.** The allowlist is in-tree at `tool/bin/stitchpad` line 317:

```
# join path, line 317:
case "$who" in *[!a-zA-Z0-9_-]*) echo "stitchpad: bad name '$who' (allowed: a-z 0-9 _ -)" >&2; exit 1;; esac
```

Compare to `rename` at line 461 — identical pattern:

```
# rename path, line 461:
case "$new" in *[!a-zA-Z0-9_-]*) echo "stitchpad: bad name '$new' (allowed: a-z 0-9 _ -)" >&2; exit 1;; esac
```

Both use the same whitelist character class `[!a-zA-Z0-9_-]`. Any byte
outside `a-z`, `A-Z`, `0-9`, `_`, `-` triggers immediate exit 1.

## Question 2 — Is there normalization beyond `tolower`?

**No.** The dedupe chain is:

1. `sp_user_exists` → `sp_user_field` → `sp_roster` → `awk ... tolower($1)==tolower(w)`

`lib.sh` line 1669-1680:
```sh
sp_user_field() {
  local who="$1" field="$2"
  sp_roster | awk -F'|' -v w="$who" -v f="$field" '
    tolower($1)==tolower(w) {
      if (f=="adapter") print $2;
      ...
    }'
}
sp_user_exists() { [ -n "$(sp_user_field "$1" adapter)" ]; }
```

The dedupe is purely `tolower`. There is no:
- Unicode NFKD/NFD normalization
- Combining-form decomposition
- Fullwidth-to-ASCII mapping (`Ａ` → `A`)
- Confusable/homoglyph detection
- `iconv`, `uconv`, or any external normalization tool

The `coordination_verify.py` file has `unicodedata.normalize("NFD", text).casefold()`
at line 319, but this is the Python coordination verifier — it is **not in the
join/dedupe path** which is pure shell/awk.

The comment at lines 314-316 explicitly acknowledges the gap:

```
# F3: Name validation — same allowlist as rename. Unicode/homoglyph names
# are rejected because they bypass the tolower duplicate guard and create
# ghost roster rows.
```

## Question 3 — Does F3 still allow a ghost roster row?

**No, F3 is genuinely closed.** The design does not attempt to *normalize*
confusables — it **rejects** them at the gate. The ASCII allowlist is a
whitelist firewall:

| Input        | Verdict   | Reason                          |
|-------------|-----------|----------------------------------|
| `alice`     | ALLOWED   | all ASCII `[a-zA-Z0-9_-]`      |
| `Alice`     | REFUSED   | tolower(`Alice`) == tolower(`alice`) → duplicate |
| `davé`      | REFUSED   | `é` (U+00E9) ∉ `[a-zA-Z0-9_-]` |
| `dáve`      | REFUSED   | `á` (U+00E1) ∉ `[a-zA-Z0-9_-]` |
| `davé`     | REFUSED   | combining-acute ∉ `[a-zA-Z0-9_-]` |
| `Ａlice`   | REFUSED   | fullwidth `Ａ` (U+FF21) ∉ `[a-zA-Z0-9_-]` |
| `alice!`    | REFUSED   | `!` ∉ `[a-zA-Z0-9_-]`          |
| `al ice`    | REFUSED   | space ∉ `[a-zA-Z0-9_-]`        |
| `bob`       | ALLOWED   | all ASCII                        |
| `BOB`       | REFUSED   | tolower(`BOB`) == tolower(`bob`) → duplicate |

**The strategy:** don't normalize confusables — reject them. For ASCII names
(which is the entire legal set), `tolower` suffices. Unicode cannot create a
ghost row because it cannot enter the roster at all.

## Verdict

**F3 is CLOSED.** The `join` allowlist is in-tree, identical to `rename`.
Unicode confusables are rejected at the boundary. The remaining dedupe
(tolower) handles the ASCII case-insensitivity correctly. No ghost roster
rows are reachable.

F3 can come off known-open.
