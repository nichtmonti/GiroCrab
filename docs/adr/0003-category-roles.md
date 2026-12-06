# 0003 – Category roles

**Status** · Proposed\
**Date** · 2026-11-24\
**Discussion** · [#931](https://github.com/GiroCrab/GiroCrab/issues/931), [#1662](https://github.com/GiroCrab/GiroCrab/issues/1662), [#1833](https://github.com/GiroCrab/GiroCrab/pull/1833)

## Context

This ADR was written for #1833. That PR was split into seven parts, all merged: #2050, #2071,
#2194, #2207, #2218, #2227 and #2210. Where the ADR describes current behaviour, it means the
code after them.

The core classifies a booking (`FlowKind`) when it reads it, in `classify_by_kind`
([`merchants.rs`](../../girocrab-core/src/merchants.rs)) and `BookingFinisher`
([`vault/bookings.rs`](../../girocrab-core/src/vault/bookings.rs)), from several signals: text
keywords, bundled merchant kinds, account kinds, own IBANs, payment-service pairing, salary
marks, loan links and the category. Before the role model the category contributed the
`builtin_role` of its top-level ancestor (#678), plus whether any ancestor was a transfer
category. That left gaps:

1. **Custom categories have no meaning.** A user cannot mark a category of their own as neutral
   (outlays, deposits, money passed on), investment or loan.
2. **Tree position decides.** A built-in investment or loan category moved under a custom
   folder loses its classification, because only the top-level ancestor counts.
3. **Front ends match names.** [`BookingDetailView.swift`](../../GiroCrabApp/Sources/GiroCrabUI/BookingDetailView.swift)
   and [`InspectorView.qml`](../../GiroCrabLinux/qml/InspectorView.qml) compare the category
   with the string `"Umbuchungen"`.

#931 plans further steps on top of this model (a role editor, transfer pairing between own
accounts, roles that beat other heuristics), and #1662 classifies the parts of split bookings.
They are decided there, not here.

## Decision drivers

1. **Meaning is explicit.** It does not depend on a category's name or its position in the
   tree, and it survives renaming and moving.
2. **Upgrading keeps the numbers.** Existing vaults show the same KPIs and cash flows after the
   migration; every exception is deliberate and listed below.
3. **A user's choice is kept.** Including the choice to inherit again, it survives iCloud sync
   and repeated imports.
4. **One contract.** The core resolves a category's role; macOS/iOS, Linux and Windows read it
   and do not re-implement it.

## Decision

### Every category has a financial role

[`CategoryRole`](../../girocrab-core/src/models.rs):

| Role | Meaning | Effect on `FlowKind` |
| --- | --- | --- |
| `Consumption` (default) | everyday spending | none of its own; money in is a refund (see below) |
| `Income` | income | `Income`, also for money out (see below) |
| `Salary` | salary, pension | as `Income`; money in is salary (see below) |
| `Investment` | saving and investing | `Investment` |
| `Loan` | loans and debt | `Loan` |
| `Neutral` | neither income nor expense | `Transfer` |

The role is a signal in `classify_by_kind` that replaces the category names and `builtin_role`
checks there. How it ranks against merchant, account-kind and text signals stays as it was
(`Neutral` always wins, see below); changing that is a later step of #931.

### Stored per category, inherited down the tree

- `categories.role` holds an explicit role; `NULL` means "inherit". A category's
  `effective_role` is the role of the nearest category on its way to the root that has one,
  else `Consumption`.
- [`Category`](../../girocrab-core/src/models.rs) carries both `role` and `effective_role`.
  Front ends read `effective_role` and never compare category names.

### `Neutral` belongs to the category, transfers to the booking

`Neutral` says that the bookings of a category do not enter the income and expense figures.
Unlike the other roles it does not depend on the ranking of the signals: as the transfer
categories did before, a `Neutral` category makes its bookings transfers even when a merchant
or keyword points to an investment or a perk (`BookingFinisher::finish` in
[`vault/bookings.rs`](../../girocrab-core/src/vault/bookings.rs)). Only a booking linked to a
loan stays a loan payment.

`Neutral` replaces the special case `"Umbuchungen"`: the built-in category, imported transfer
categories (`import:transfers`) and imported categories hidden from charts
(`showInDiagrams = 0`) become `Neutral`. Recognising that two bookings are one transfer
between own accounts stays a property of the bookings, because only a booking has a
counterpart booking.

### Income, salary and refunds

Every total of income and spending reads the classification, so these rules need none of
their own. Views that pick bookings by the direction of the money (the list filter for money in
or out, the print filter on macOS, `direction` in the local API) stay as they are.

1. Money into a `Consumption` category is a refund: spending with a positive amount, which
   lowers spending. Money without a category stays income.
2. Money out of an `Income` or `Salary` category counts as income with a negative amount,
   which lowers income.
3. Money into a `Salary` category is salary (`is_salary`), in addition to the signals on the
   booking. A booking marked as not salary (`salary_flag = false`) stays not salary.
4. Like every category except a `Neutral` one, `Income` and `Salary` beat transfer wording
   in the booking text, an own counterparty IBAN and a transfer pair.

Rule 1 makes the advice of the [refund guide](../ERSTATTUNGEN_UI.md), to give a refund the
category of its purchase, hold for the income and spending figures too; so far only category
totals and budgets followed it. Refund links and their netting
([ADR 0004](0004-refund-links.md)) stay as they are. In a split booking the rules apply to
each part, once #1662 classifies the parts.

On the update, every `Consumption` category that has so far taken in more money than it
paid out, in each currency it has bookings in, gets the role `Income`, unless the user chose
its role. A category that took in more in one currency and paid out more in another, or that
came out even, keeps its role. Both imports, of a database and of exported files, do the same
for the categories they create. Otherwise their income would count as refunds, so the rules
and the update come in the same release.

Sub-categories inherit the role, so a category gets `Income` only if every sub-category that
inherits from it and has bookings also took in more than it paid out, in each currency. A
sub-category with a role of its own (also a chosen `Consumption`), and everything that inherits
from it, does not count and keeps its role. Only the topmost category that qualifies gets the
role; its sub-categories keep inheriting. The parts of a split booking count toward the
category of their part. Example: `Nebeneinkünfte` with `Vermietung` (takes in more) and
`Material` (pays out more) keeps its role; `Vermietung` gets `Income` on its own.

### Who set a role, and which one wins

- `categories.role_ms` stamps the last change of the role, like the other `*_ms` columns.
  `Vault::set_category_role` stamps it; `role = NULL` with `role_ms > 0` is an explicit
  "inherit", `role_ms = 0` a role nobody chose.
- The iCloud merge ([`sync_merge/categories.rs`](../../girocrab-core/src/sync_merge/categories.rs))
  takes `role` and `role_ms` together: the newer change wins.
- When the merge combines duplicate categories, each keeps its own role. Reading counts the
  newest of a category's role and the roles chosen on the duplicates combined into it
  (`role_winners`); a role nobody chose stays with its duplicate. Written into the survivor, a
  role would stay where an earlier merge put it, and the result would depend on the order in
  which devices sync.
- The migration and the importers set a role only where nobody chose one
  (`role IS NULL AND role_ms = 0`), and keep stamp `0`: what the core sets itself is no choice,
  so any user choice wins over it on sync.
- A chosen role, including an explicit "inherit", counts as a change to the starter tree: a
  database import no longer replaces that tree.

### Existing vaults keep their classification

Before, only the `builtin_role` of a booking's top-level category counted, plus whether any
category on its way to the root was a transfer category. The update gives a category
`Investment`, `Loan` or `Neutral` only where its `builtin_role` decided the classification this
way, and `Income` or `Salary` where its `builtin_role` stood for them. These two count only
through the rules on income, salary and refunds above, whose own update adds more `Income`
roles. The starting roles:

- Built-in categories at the top level, or below a deleted category, start with the role
  their `builtin_role` stood for.
- `Umbuchungen` and imported transfer categories start as `Neutral` at any depth.
- `Gehalt` starts as `Salary` wherever it is, except below a category that starts as
  `Investment`, `Loan` or `Neutral`.
- `ETF-Sparpläne` and `Aktien` already moved to the top level start as `Investment`: before,
  a keyword check on the top-level `builtin_role`, meant for imported category paths, matched
  their keys.

Every other category starts without a role and inherits from its parent. A built-in category
moved elsewhere thus keeps the classification its position gave it; `Gehalt` under
`Umbuchungen` stays `Neutral`, under `Sparen & Investieren` `Investment`. These roles are ones nobody chose (stamp `0`), so any user
choice wins over them. From then on roles count instead of names: a moved category keeps its
explicit role, and one without inherits from its new parent. The schema step `category_roles`
in [`schema.rs`](../../girocrab-core/src/schema.rs) implements this.

One name check stays, for imported securities categories: purchases in `Wertpapieranlage` or
`ETF-Sparpläne` directly below `Sparen & Anlegen` or `Sparen & Investieren`, and sales in
`Wertpapierverkäufe`, count as investments. In imported trees they often sit below spending
or income categories. The check applies only while the role a category carries or inherits
was not chosen in GiroCrab (`role_ms = 0`); a chosen role wins over it.

## Not covered

- How a role ranks against merchant, account-kind and text signals (a later step of #931).
- Transfer pairing between own accounts (`transfer_flag`, `transfer_group`; #931).
- Split bookings: one category per part and its role per part (#1662).
- The general rules for sync stamps (`*_ms`), such as whether an import counts as a user
  choice (#1840). This ADR only applies them to `role_ms`.

## Alternatives considered

- **Keep `builtin_role` and name checks.** Custom categories cannot have a meaning, moving
  built-ins breaks their classification, front ends match German names (drivers 1 and 4).
- **A role only on top-level categories.** Close to the state before the role model: a
  sub-category cannot differ from its parent (an outlay category under "Freizeit"), and a moved
  built-in still loses its meaning (driver 1).
- **Copy the role to every category instead of inheriting.** Changing a parent's role would not
  reach its children, and a copied role could not be told apart from a chosen one (driver 3).
- **Every category starts as `Consumption`.** Simpler, but investments, loans and transfers of
  existing vaults would count as spending right after the update (driver 2).
- **Every built-in category starts with its role, wherever it is.** Gives moved built-ins
  their meaning back (driver 1), but changes the numbers of rearranged vaults on the update:
  a moved `Sparen & Investieren` would turn spending into investments, `Gehalt` under
  `Umbuchungen` transfers into income (driver 2).
- **Money in is always income.** Refunds raise income and spending alike, and `Income`
  says nothing (driver 1).
- **Refunds only through refund links ([ADR 0004](0004-refund-links.md)).** Most refunds are
  never linked, and a link nets only as an opt-in; the category already says what they are
  (driver 1).
- **`Salary` replaces salary detection.** Salaries outside a `Salary` category would stop
  counting for the pay cycle (driver 2); overriding `salary_flag` would drop a choice made on
  the booking (driver 3).
- **A per-booking transfer flag instead of `Neutral`.** Cannot exclude whole categories
  (deposits, outlays, imported hidden categories) and keeps `"Umbuchungen"` as a special name
  (#931).

## Consequences

- `Category` gains `role` and `effective_role` across UniFFI and serde JSON
  (`--features serde`).
- Built-in categories moved before the update keep their old, position-dependent
  classification until the user sets a role: `Sparen & Investieren` under a custom folder
  stays `Consumption`. Here driver 2 wins over driver 1.
- Deliberate exceptions to driver 2:
  - The next database import turns categories hidden from charts there into `Neutral`.
  - An import that writes into a built-in top-level category keeps its role. Before, taking
    over the category's name also removed its classification.
  - Moving `ETF-Sparpläne` or `Aktien` to the top level after the update gives `Consumption`
    until the user sets a role; before, the keyword check made them investments.
- Refunds and money out of income categories move between income and spending in the KPI
  tiles and selection sums, the cash flow, the dashboard's monthly flows and the local API
  `summary`; `Salary` categories can start a pay cycle. Category totals, budgets, balances,
  tag totals and refund netting (`stats.net_refunds`) stay as they are.
- Further exceptions to driver 2: a refund in a category that inherits `Consumption` moves from
  income to spending, and a mostly-income category that pays out more in one period shows
  negative income there.
- Re-evaluate this ADR when roles are to beat the other heuristics, when split parts are
  classified per part (#1662), or when a second axis beyond direction and role is needed.

## Confirmation

- `category_roles_backfill_from_builtin_role` in [`schema.rs`](../../girocrab-core/src/schema.rs)
  and the fixture vault of the new step (`cargo test -p girocrab-core --test schema_fixtures`).
- `roles_do_not_depend_on_merge_order_on_random_states` in
  [`sync_merge/categories.rs`](../../girocrab-core/src/sync_merge/categories.rs): three devices
  change one tree on their own and sync in both orders.
- [`role_tests.rs`](../../girocrab-core/src/vault/categories/role_tests.rs):
  inheritance, sync merge (including a role edited on a category another device combined
  into a duplicate), moved built-ins, rearranged trees of the previous schema version, and
  the comparison with an independent copy of the old classification (KPIs and cash flow) on
  a demo vault and on the fixture of the previous schema version.
- `chosen_role_beats_the_securities_category_name` in
  [`vault/bookings.rs`](../../girocrab-core/src/vault/bookings.rs): the name check for
  securities categories applies only without a chosen role.
- The rules on income, salary and refunds, in the `own_transfer_tests` of
  [`vault/bookings.rs`](../../girocrab-core/src/vault/bookings.rs): a refund into a
  `Consumption` category, money out of an `Income` or `Salary` category also against transfer
  wording, salary from a `Salary` category and `salary_flag = false`, a securities sale in a
  `Consumption` category, split parts.
- The `Income` roles of the update and the imports: `income_roles_seed_earning_categories` in
  [`schema.rs`](../../girocrab-core/src/schema.rs) and
  [`income_seed_tests.rs`](../../girocrab-core/src/vault/categories/income_seed_tests.rs)
  (per currency, sub-categories, chosen roles, split parts, the iCloud merge in both orders),
  and `created_earning_categories_start_as_income` for both importers.
- Importer tests: `showInDiagrams = 0` becomes `Neutral`; an explicit "inherit" survives a
  re-import and keeps the starter tree (`role_reset_on_the_starter_tree_keeps_it_on_first_import`).
- [`scripts/lint-serde-feature.sh`](../../scripts/lint-serde-feature.sh) (CI) for the new fields.
