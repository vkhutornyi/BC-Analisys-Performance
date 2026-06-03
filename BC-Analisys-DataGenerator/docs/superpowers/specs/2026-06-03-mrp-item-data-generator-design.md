# MRP Item Data Generator — Design

- **Date:** 2026-06-03
- **Author:** Valentyn Khutornyi (with Claude)
- **Status:** Approved (design); pending implementation plan
- **Source requirement:** Email thread "Check in - Concierge - Using Ciellos AL Optimizer on Microsoft code", message from Thoma Pali, Thursday 2026-05-28 12:24:31 (`docs/Inbox - Valentyn Khutornyi - Outlook.pdf`)

## 1. Background & Goal

The team is trying to reproduce an MRP (Material Requirements Planning) performance issue
reported by a partner. To do that, the test database needs MRP-relevant master data. Thoma
Pali (D365 Functional Consultant) listed the tables most used in the MRP calculation —
Items, SKU, BOMs, Routing, Sales Orders, Production Orders, Demand Forecast, Purchase Orders —
and specified the exact item properties required for the planning engine to consider an item:

> The items must have Reordering Policy as Lot-for-Lot and Maximum Qty.
> Fields Reordering Point and Maximum Inventory need to have a value in order for the
> calculation to consider these items.
> Field Vendor no must have a value for items.
> Stockkeeping Units should be created for each item on Location = Main.

Thoma will **manually** create the demand and supply side afterwards (sales orders, demand
forecast, Production BOMs). This design therefore covers **only the master-data foundation
he asked the tool to produce: MRP-ready Items + per-item SKUs + Vendor assignment.**

### Scope

**In scope**
- Generate N items configured for MRP planning.
- Mix of two reordering policies: **Lot-for-Lot** and **Maximum Qty.** (configurable split).
- Reorder Point + Maximum Inventory populated on the Maximum Qty. items.
- A Vendor No. on every item (round-robin over existing vendors).
- One Stockkeeping Unit per item at Location = MAIN, with planning parameters mirrored onto
  the SKU (see §3, Approach A).
- Resumable / idempotent generation, consistent with the existing generator.

**Out of scope (Thoma does these manually, or deferred)**
- BOMs, Routing, Sales Orders, Production Orders, Demand Forecast, Purchase Orders.
- Calendar entries / capacity calendars (raised by Kim Klausen; Thoma confirmed calendars
  are a prerequisite already calculated in the test DB — not generated here).
- Posting inventory for these items (leaving on-hand at 0 is acceptable and actually helps
  Maximum Qty. items fall below their reorder point so planning produces suggestions).
- Automated test codeunit.

### Success criteria
- Running the generator on a standard Cronus-style DB produces the configured number of
  MRP items, each with a Vendor No., a MAIN-location SKU, and correct per-policy planning fields.
- An MRP regeneration (run manually by Thoma) considers these items — i.e. Maximum Qty.
  items generate replenishment suggestions on their own; Lot-for-Lot items generate
  suggestions once demand is added.
- Re-running the generator does not duplicate items or SKUs.

## 2. Architecture & Object Inventory

A new, self-contained MRP scenario living beside the existing sales scenario. It reuses the
shared setup table/page but owns its codeunit and resumable pipeline, so the two test
scenarios stay decoupled. (The existing codeunit 99052 carries a deliberate sales-side
performance bug; the MRP scenario must not entangle with it.)

| Object | ID | Action |
|---|---|---|
| `BCPT Data Gen. Setup` (table) | 99050 | **Extend** — add MRP config + progress fields |
| `BCPT Data Gen. Setup` (page)  | 99051 | **Extend** — add "MRP Data" group + "Run MRP Data Generator" action |
| `BCPT MRP Data Generator` (codeunit) | **99053** | **New** — the MRP generation pipeline |

All IDs fall within the app's declared range (99000–99999).

### Namespaces
The new codeunit will use, in addition to the namespaces already used by 99052:
- `Microsoft.Inventory.Requisition` — the `Reordering Policy` enum.
- `Microsoft.Inventory.Item` — `Item` and `Stockkeeping Unit`.
- `Microsoft.Purchases.Vendor` — `Vendor`.

### Shared helpers
The posting-group getters (`GetGenProdPostingGroup`, `GetInventoryPostingGroup`,
`GetVATProdPostingGroup`) and a No.-Series ensure helper currently live as `local` procedures
in codeunit 99052. The new codeunit will carry its own small self-contained copies rather
than exposing 99052's internals. Rationale: ~30 lines of duplication is cheaper than a
premature shared-abstraction codeunit, and it keeps the two scenarios independently
modifiable. (Revisit a shared helper codeunit only if a third scenario appears.)

## 3. Key Decision — Where Planning Parameters Live (Approach A)

**The SKU-override rule:** when a Stockkeeping Unit exists for an item+location, the BC
planning engine reads the reordering policy and parameters **from the SKU**, not the item
card, for that location. Thoma asked for both MRP-configured items *and* a per-item SKU at
MAIN. If planning fields were stamped only on the item and the SKU left blank, MRP at MAIN
would read a blank policy from the SKU and skip the item.

**Decision (Approach A — approved):** stamp the planning fields on the Item card **and**
mirror them onto the MAIN SKU. This is robust whether MRP is invoked at item or SKU level and
matches how a consultant sets it up by hand.

## 4. Setup Fields (table 99050 extension)

| Field | Type | Init | Purpose |
|---|---|---|---|
| `No. of MRP Items` | Integer (MinValue 0) | **100** | How many MRP items to create |
| `% Maximum Qty. Items` | Integer (0–100) | 50 | Share that get Maximum Qty.; remainder get Lot-for-Lot |
| `MRP Reorder Point` | Decimal | 50 | Reorder Point stamped on Maximum Qty. items/SKUs |
| `MRP Maximum Inventory` | Decimal | 200 | Maximum Inventory stamped on Maximum Qty. items/SKUs |
| `MRP SKU Location Code` | Code[10] (`TableRelation = Location`) | `MAIN` | Location for the per-item SKU |
| `MRP Items Generated` | Integer (Editable=false) | — | Progress |
| `MRP SKUs Generated` | Integer (Editable=false) | — | Progress |

`GetOrCreate()` extended to seed the MRP defaults. `ResetProgress()` extended to zero
`MRP Items Generated` and `MRP SKUs Generated`.

Notes:
- `% Maximum Qty.` is a **percentage**, not a count, so the split holds for any item count
  and any resumed/partial run without drift.
- Reorder Point / Maximum Inventory are stamped **only on Maximum Qty. items**. Lot-for-Lot
  ignores them; leaving them at 0 keeps the data honest about what each policy uses.

## 5. Generation Pipeline (codeunit 99053)

`OnRun` mirrors the existing resumable, checkpointed pattern:

```
OnRun()
  Setup := GetOrCreate()
  if Setup."Start from Scratch" then ResetProgress()      // single shared reset flag
  EnsureMRPItemNoSeries()                                  // 'MRP-ITEM' series, e.g. MRP0000001
  LoadVendors(VendorList)                                  // round-robin pool; create TEST-VEND if empty
  LoadItemListFromDB('MRP-ITEM-', MRPItemList)             // reload prior run by Description prefix
  GenerateMRPItems(No. of MRP Items - MRPItemList.Count, MRPItemList)
  GenerateSKUs(MRPItemList)                                // idempotent: skip if SKU already exists
```

### 5.1 GenerateMRPItems
For each item to create:
1. `Item.Init`; `"No."` from the new `MRP-ITEM` No. Series; `Insert(true)`.
2. Item Unit of Measure (Qty per Unit = 1); validate Base UoM; validate the three posting
   groups — same as the existing `GenerateItems`.
3. `Description := 'MRP-ITEM-' + index` — the idempotency anchor for re-runs.
4. `Validate("Vendor No.", NextVendor())` — round-robin over the loaded vendor pool.
5. `Replenishment System` = **Purchase** is set on **all** MRP items — they all carry a
   Vendor No. so MRP generates purchase-order suggestions (Purchase is also the BC item
   default, so this is a no-op on standard BC that removes an environment assumption).
6. Policy decision by running index: the first `round(Count × %MaxQty)` items →
   **Maximum Qty.** (stamp Reorder Point + Maximum Inventory); the remainder → **Lot-for-Lot**
   (no Reorder Point / Maximum Inventory — that policy is demand-driven).
7. `Modify(true)`.
8. Checkpoint every 100 items: `SaveMRPItemProgress(100)` + `Commit()`; save the remainder
   (`Count mod 100`) after the loop.

### 5.2 GenerateSKUs (Approach A)
For each item in `MRPItemList`, at location `MRP SKU Location Code`:
1. If a `Stockkeeping Unit` for (Item No., Location, blank Variant) already exists → skip
   (resumability guard).
2. Else `Init` + `Insert(true)`, then mirror onto the SKU: Reordering Policy, Reorder Point,
   Maximum Inventory, Replenishment System, Vendor No. — matching the item's values.
3. Checkpoint every 100 SKUs: `SaveMRPSKUProgress(100)` + `Commit()`; save remainder after.

### 5.3 Determinism
Policy assignment is by running index (`i <= round(Count × %)`), not random, so the split is
exact and reproducible — important when the objective is to *reproduce* a performance issue.

## 6. Error Handling & Edge Cases
- **Empty vendor pool** → create a single `TEST-VEND` fallback vendor so a clean DB doesn't
  break the run.
- **`MRP SKU Location Code` blank** → default to `MAIN` at runtime; if `MAIN` doesn't exist,
  fall back to the first `Location` record and surface the chosen location in the completion
  message.
- **Interrupted run** → resumes cleanly: items reload by `Description` prefix, SKUs guard on
  existence, both with batched `Commit()` every 100 records.
- **Reset** → the existing `Start from Scratch` flag governs both scenarios (single flag, by
  decision). Toggling it zeros the MRP progress counters on the next run.

## 7. Page (99051 extension)
- New `group(MRPData)` captioned "MRP Data" exposing the five config fields and the two
  progress fields (`Editable = false`, `Style = Favorable`).
- New action **"Run MRP Data Generator"** (Image = Start) that runs codeunit 99053 and shows
  a completion message, mirroring the existing `RunGenerator` action. Both scenarios remain
  independently runnable from the one setup page.

## 8. Verification Points (resolve during implementation)
- Confirm the exact `Stockkeeping Unit` (table 5700) field names for `Replenishment System`
  and `Vendor No.` against the BC symbols before writing the mirror logic.
- Confirm the `Reordering Policy` enum member captions/values (`Maximum Qty.`, `Lot-for-Lot`)
  and that `Item.Validate("Reordering Policy", ...)` is the correct validation entry point.
- Confirm `MAIN` is the intended location code in the target test DB (Thoma said "Main").

## 9. Open Questions
None blocking. BOMs/Routing/demand/supply generation is explicitly deferred to manual work
and can become a follow-up spec if the team later wants the full chain automated.
